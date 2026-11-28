//! On-the-fly remux of containers WKWebView can't open (mkv, avi…) into HLS
//! with fMP4 segments, which Safari/WebKit plays natively.
//!
//! - video: copied when H.264 or HEVC (tagged `hvc1` for Apple decoders),
//!   otherwise re-encoded with the hardware `h264_videotoolbox` encoder;
//! - audio: copied when AAC, otherwise AAC stereo 192 kb/s (AC3/DTS/EAC3…);
//!   original-language track preferred over a Portuguese dub;
//! - subtitles dropped (the player overlays OpenSubtitles instead).
//!
//! The playlist is an EVENT playlist: it grows while the torrent downloads.

use anyhow::{Context, Result};
use serde::Deserialize;
use std::{
  path::{Path, PathBuf},
  process::Stdio,
  time::{Duration, Instant},
};
use tokio::process::{Child, Command};

/// How long to wait for the stream header / first segment before giving up
/// (slow swarms need a minute or two to ramp up).
const PROBE_TIMEOUT: Duration = Duration::from_secs(240);
const FIRST_SEGMENT_TIMEOUT: Duration = Duration::from_secs(240);
const SEGMENT_SECONDS: u32 = 4;
/// Converted segments kept behind the newest one the player asked for
/// (75 × 4 s ≈ 5 min to rewind). Older ones are deleted: without this the
/// converted copy grew as big as the film itself.
pub const KEEP_SEGMENTS: u32 = 75;

/// Newest segment index requested per stream id (fed by the HLS server).
fn last_requested() -> &'static std::sync::Mutex<std::collections::HashMap<String, u32>> {
  static LAST: std::sync::OnceLock<std::sync::Mutex<std::collections::HashMap<String, u32>>> =
    std::sync::OnceLock::new();
  LAST.get_or_init(Default::default)
}

/// `/7/seg00123.m4s` → ("7", 123)
pub fn segment_of(path: &str) -> Option<(String, u32)> {
  let mut parts = path.trim_start_matches('/').split('/');
  let id = parts.next()?;
  let file = parts.next()?;
  if parts.next().is_some() || id.is_empty() || !id.chars().all(|c| c.is_ascii_digit()) {
    return None;
  }
  let n = file
    .strip_prefix("seg")?
    .strip_suffix(".m4s")?
    .parse()
    .ok()?;
  Some((id.to_string(), n))
}

fn note_request(path: &str) {
  if let Some((id, n)) = segment_of(path) {
    let mut map = last_requested().lock().unwrap();
    let e = map.entry(id).or_insert(n);
    *e = (*e).max(n);
  }
}

/// Delete `seg{from..}.m4s` up to `newest - keep` (exclusive); returns the
/// next index to start from.
pub fn prune_behind(dir: &Path, from: u32, newest: u32, keep: u32) -> u32 {
  let upto = newest.saturating_sub(keep);
  for n in from..upto {
    let _ = std::fs::remove_file(dir.join(format!("seg{n:05}.m4s")));
  }
  upto.max(from)
}

/// ffmpeg/ffprobe from Homebrew (apps launched from Finder get a bare PATH).
pub fn find_tool(name: &str) -> Option<PathBuf> {
  let mut dirs = vec![
    PathBuf::from("/opt/homebrew/bin"),
    PathBuf::from("/usr/local/bin"),
  ];
  if let Some(path) = std::env::var_os("PATH") {
    dirs.extend(std::env::split_paths(&path));
  }
  dirs.into_iter().map(|d| d.join(name)).find(|p| p.is_file())
}

#[derive(Debug, Deserialize, Default)]
struct Probe {
  #[serde(default)]
  streams: Vec<ProbeStream>,
  #[serde(default)]
  format: ProbeFormat,
}

#[derive(Debug, Deserialize, Default)]
struct ProbeFormat {
  #[serde(default)]
  duration: Option<String>,
}

#[derive(Debug, Deserialize, Default, Clone)]
struct ProbeStream {
  index: u32,
  #[serde(default)]
  codec_type: String,
  #[serde(default)]
  codec_name: String,
  #[serde(default)]
  tags: ProbeTags,
}

#[derive(Debug, Deserialize, Default, Clone)]
struct ProbeTags {
  #[serde(default)]
  language: Option<String>,
}

/// The ffmpeg plan derived from a probe.
#[derive(Debug, Clone, PartialEq)]
pub struct Plan {
  pub video_index: u32,
  pub copy_video: bool,
  pub hevc: bool,
  pub audio_index: Option<u32>,
  pub copy_audio: bool,
  pub duration: f64,
}

fn plan(p: &Probe) -> Result<Plan> {
  let video = p
    .streams
    .iter()
    .find(|s| s.codec_type == "video" && s.codec_name != "mjpeg" && s.codec_name != "png")
    .context("no video stream")?;
  let audios: Vec<&ProbeStream> = p
    .streams
    .iter()
    .filter(|s| s.codec_type == "audio")
    .collect();
  let is_pt = |s: &&ProbeStream| {
    matches!(
      s.tags
        .language
        .as_deref()
        .map(str::to_ascii_lowercase)
        .as_deref(),
      Some("por" | "pt" | "pob" | "pt-br")
    )
  };
  // Original audio first: skip a leading Portuguese dub when there's another.
  let audio = audios
    .iter()
    .find(|s| !is_pt(s))
    .or_else(|| audios.first())
    .copied();
  let vc = video.codec_name.as_str();
  Ok(Plan {
    video_index: video.index,
    copy_video: matches!(vc, "h264" | "hevc"),
    hevc: vc == "hevc",
    audio_index: audio.map(|a| a.index),
    copy_audio: audio.is_some_and(|a| a.codec_name == "aac"),
    duration: p
      .format
      .duration
      .as_deref()
      .and_then(|d| d.parse().ok())
      .unwrap_or(0.0),
  })
}

/// ffmpeg arguments for a plan (pure, unit-tested).
pub fn ffmpeg_args(input: &str, out_dir: &Path, plan: &Plan, start_at: f64) -> Vec<String> {
  let mut a: Vec<String> = ["-hide_banner", "-loglevel", "error", "-nostdin"]
    .iter()
    .map(|s| s.to_string())
    .collect();
  if start_at > 0.0 {
    a.extend(["-ss".into(), format!("{start_at:.3}")]);
  } else {
    // reading from the start needs no index from the end of the file
    a.extend(["-seekable".into(), "0".into()]);
  }
  a.extend([
    "-fflags".into(),
    "+genpts".into(),
    "-i".into(),
    input.to_string(),
    "-map".into(),
    format!("0:{}", plan.video_index),
  ]);
  if let Some(ai) = plan.audio_index {
    a.extend(["-map".into(), format!("0:{ai}")]);
  }
  if plan.copy_video {
    a.extend(["-c:v".into(), "copy".into()]);
    if plan.hevc {
      a.extend(["-tag:v".into(), "hvc1".into()]);
    }
  } else {
    a.extend([
      "-c:v".into(),
      "h264_videotoolbox".into(),
      "-b:v".into(),
      "6M".into(),
      "-pix_fmt".into(),
      "yuv420p".into(),
    ]);
  }
  if plan.audio_index.is_some() {
    if plan.copy_audio {
      a.extend(["-c:a".into(), "copy".into()]);
    } else {
      a.extend([
        "-c:a".into(),
        "aac".into(),
        "-ac".into(),
        "2".into(),
        "-b:a".into(),
        "192k".into(),
      ]);
    }
  }
  a.extend([
    "-sn".into(),
    "-dn".into(),
    "-f".into(),
    "hls".into(),
    "-hls_time".into(),
    SEGMENT_SECONDS.to_string(),
    "-hls_playlist_type".into(),
    "event".into(),
    "-hls_segment_type".into(),
    "fmp4".into(),
    "-hls_flags".into(),
    "independent_segments".into(),
    "-hls_segment_filename".into(),
    out_dir.join("seg%05d.m4s").display().to_string(),
    out_dir.join("index.m3u8").display().to_string(),
  ]);
  a
}

/// Latest keyframe at or before `t` from `ffprobe -show_entries
/// packet=pts_time,flags -of csv=p=0` output ("12.345,K__" per packet).
pub fn keyframe_before(csv: &str, t: f64) -> Option<f64> {
  csv
    .lines()
    .filter_map(|l| {
      let mut p = l.split(',');
      let pts: f64 = p.next()?.trim().parse().ok()?;
      p.next()?.starts_with('K').then_some(pts)
    })
    .filter(|&pts| pts <= t + 0.001)
    .fold(None, |best: Option<f64>, pts| {
      Some(best.map_or(pts, |b| b.max(pts)))
    })
}

/// Copied video can only start on a keyframe. If ffmpeg is told to start
/// anywhere else, the video begins at the keyframe *before* while the audio
/// begins exactly at the asked second — the sound ends up ahead of the lips
/// (2.3 s on MobLand). Starting exactly on a keyframe keeps them together.
async fn video_keyframe_before(
  ffprobe: &Path,
  input: &str,
  video_index: u32,
  t: f64,
) -> Option<f64> {
  let out = tokio::time::timeout(
    PROBE_TIMEOUT,
    Command::new(ffprobe)
      .args([
        "-v",
        "error",
        "-read_intervals",
        &format!("{:.3}%{:.3}", (t - 15.0).max(0.0), t + 0.5),
        "-select_streams",
        &video_index.to_string(),
        "-show_entries",
        "packet=pts_time,flags",
        "-of",
        "csv=p=0",
        input,
      ])
      .kill_on_drop(true)
      .output(),
  )
  .await
  .ok()?
  .ok()?;
  keyframe_before(&String::from_utf8_lossy(&out.stdout), t)
}

pub struct Remux {
  child: Child,
  offset: f64,
  duration: f64,
  stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

impl Remux {
  /// Probe the stream, start ffmpeg and wait for the first segment.
  pub async fn start(input: &str, out_dir: &Path, start_at: f64) -> Result<Self> {
    let ffmpeg = find_tool("ffmpeg").context("ffmpeg not found (brew install ffmpeg)")?;
    let ffprobe = find_tool("ffprobe").context("ffprobe not found")?;
    // `-seekable 0`: don't jump to the end of the file for the index — on a
    // torrent that just started, the last piece can take minutes to arrive.
    let probe_out = tokio::time::timeout(
      PROBE_TIMEOUT,
      Command::new(&ffprobe)
        .args([
          "-v",
          "error",
          "-seekable",
          "0",
          "-show_entries",
          "stream=index,codec_type,codec_name:stream_tags=language:format=duration",
          "-of",
          "json",
          input,
        ])
        .kill_on_drop(true)
        .output(),
    )
    .await
    .context("the peers sent too little data in 4 minutes — this source looks dead")?
    .context("ffprobe failed to run")?;
    anyhow::ensure!(
      probe_out.status.success(),
      "ffprobe: {}",
      String::from_utf8_lossy(&probe_out.stderr).trim()
    );
    let probe: Probe = serde_json::from_slice(&probe_out.stdout).context("ffprobe json")?;
    let plan = plan(&probe)?;
    let start_at = if plan.duration > 0.0 && start_at >= plan.duration - 5.0 {
      0.0
    } else {
      start_at.max(0.0)
    };
    let start_at = if plan.copy_video && start_at > 0.0 {
      match video_keyframe_before(&ffprobe, input, plan.video_index, start_at).await {
        Some(k) => k,
        None => {
          tracing::warn!(start_at, "no keyframe found before the resume point");
          start_at
        }
      }
    } else {
      start_at
    };
    tokio::fs::create_dir_all(out_dir).await?;
    let mut child = Command::new(&ffmpeg)
      .args(ffmpeg_args(input, out_dir, &plan, start_at))
      .stdin(Stdio::null())
      .stdout(Stdio::null())
      .stderr(Stdio::piped())
      .kill_on_drop(true)
      .spawn()
      .context("failed to start ffmpeg")?;
    tracing::info!(?plan, start_at, "remux started");

    let playlist = out_dir.join("index.m3u8");
    let t0 = Instant::now();
    loop {
      if let Ok(text) = tokio::fs::read_to_string(&playlist).await
        && text.contains("#EXTINF")
      {
        break;
      }
      if let Some(status) = child.try_wait()? {
        let mut err = String::new();
        if let Some(mut e) = child.stderr.take() {
          use tokio::io::AsyncReadExt;
          let _ = e.read_to_string(&mut err).await;
        }
        anyhow::bail!("ffmpeg exited ({status}): {}", err.trim());
      }
      anyhow::ensure!(
        t0.elapsed() < FIRST_SEGMENT_TIMEOUT,
        "remux produced nothing in {}s",
        FIRST_SEGMENT_TIMEOUT.as_secs()
      );
      tokio::time::sleep(Duration::from_millis(300)).await;
    }
    // keep only the last few minutes of converted segments on disk
    let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let id = out_dir
      .file_name()
      .map(|n| n.to_string_lossy().to_string())
      .unwrap_or_default();
    last_requested().lock().unwrap().remove(&id);
    let (dir, flag) = (out_dir.to_path_buf(), stop.clone());
    tokio::spawn(async move {
      let mut from = 0;
      while !flag.load(std::sync::atomic::Ordering::Relaxed) {
        tokio::time::sleep(Duration::from_secs(5)).await;
        let newest = last_requested().lock().unwrap().get(&id).copied();
        if let Some(newest) = newest {
          from = prune_behind(&dir, from, newest, KEEP_SEGMENTS);
        }
      }
    });
    Ok(Self {
      child,
      offset: start_at,
      duration: plan.duration,
      stop,
    })
  }

  pub fn offset(&self) -> f64 {
    self.offset
  }

  pub fn duration(&self) -> f64 {
    self.duration
  }

  pub async fn kill(mut self) {
    self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
    let _ = self.child.kill().await;
  }
}

/// An EVENT playlist without `#EXT-X-ENDLIST` looks live to WebKit, which
/// then starts at the live edge (minutes into the film). Pin the start to 0.
pub fn with_start_at_zero(playlist: &str) -> String {
  if playlist.contains("#EXT-X-START") {
    return playlist.to_string();
  }
  match playlist.split_once('\n') {
    Some((first, rest)) if first.trim() == "#EXTM3U" => {
      format!("{first}\n#EXT-X-START:TIME-OFFSET=0,PRECISE=YES\n{rest}")
    }
    _ => playlist.to_string(),
  }
}

async fn playlist_response(dir: &Path, id: &str) -> axum::response::Response {
  use axum::response::IntoResponse;
  if id.is_empty() || !id.chars().all(|c| c.is_ascii_digit()) {
    return axum::http::StatusCode::NOT_FOUND.into_response();
  }
  match tokio::fs::read_to_string(dir.join(id).join("index.m3u8")).await {
    Ok(text) => (
      [(
        axum::http::header::CONTENT_TYPE,
        "application/vnd.apple.mpegurl",
      )],
      with_start_at_zero(&text),
    )
      .into_response(),
    Err(_) => axum::http::StatusCode::NOT_FOUND.into_response(),
  }
}

/// Serve `dir` over HTTP on 127.0.0.1 (random port) for the HLS playlists.
pub async fn serve_dir(dir: PathBuf) -> Result<u16> {
  tokio::fs::create_dir_all(&dir).await.ok();
  let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
    .await
    .context("failed to bind HLS server")?;
  let port = listener.local_addr()?.port();
  let playlists = dir.clone();
  let app = axum::Router::new()
    .route(
      "/{id}/index.m3u8",
      axum::routing::get(
        move |axum::extract::Path(id): axum::extract::Path<String>| {
          let dir = playlists.clone();
          async move { playlist_response(&dir, &id).await }
        },
      ),
    )
    .fallback_service(tower_http::services::ServeDir::new(dir))
    .layer(axum::middleware::map_request(
      |req: axum::extract::Request| async move {
        note_request(req.uri().path());
        req
      },
    ))
    .layer(tower_http::cors::CorsLayer::permissive())
    .layer(axum::middleware::map_response(
      |mut res: axum::response::Response| async move {
        // playlists grow: never let the WebView cache them
        res.headers_mut().insert(
          axum::http::header::CACHE_CONTROL,
          axum::http::HeaderValue::from_static("no-cache"),
        );
        res
      },
    ));
  tokio::spawn(async move {
    if let Err(e) = axum::serve(listener, app).await {
      tracing::error!("HLS server stopped: {e:#}");
    }
  });
  Ok(port)
}

#[cfg(test)]
mod tests {
  use super::*;

  fn probe(json: &str) -> Probe {
    serde_json::from_str(json).unwrap()
  }

  #[test]
  fn copies_hevc_and_converts_dts() {
    let p = probe(
      r#"{"streams":[
        {"index":0,"codec_type":"video","codec_name":"hevc"},
        {"index":1,"codec_type":"audio","codec_name":"dts","tags":{"language":"eng"}},
        {"index":2,"codec_type":"subtitle","codec_name":"subrip"}],
        "format":{"duration":"6012.5"}}"#,
    );
    let plan = plan(&p).unwrap();
    assert_eq!(
      plan,
      Plan {
        video_index: 0,
        copy_video: true,
        hevc: true,
        audio_index: Some(1),
        copy_audio: false,
        duration: 6012.5
      }
    );
    let args = ffmpeg_args("http://x/f.mkv", Path::new("/tmp/h"), &plan, 0.0).join(" ");
    assert!(args.contains("-c:v copy -tag:v hvc1"));
    assert!(args.contains("-c:a aac -ac 2 -b:a 192k"));
    assert!(args.contains("-hls_segment_type fmp4"));
    assert!(!args.contains("-ss"));
    assert!(args.contains("-seekable 0 -fflags"));
  }

  #[test]
  fn prefers_original_audio_over_portuguese_dub() {
    let p = probe(
      r#"{"streams":[
        {"index":0,"codec_type":"video","codec_name":"h264"},
        {"index":1,"codec_type":"audio","codec_name":"ac3","tags":{"language":"por"}},
        {"index":2,"codec_type":"audio","codec_name":"aac","tags":{"language":"eng"}}]}"#,
    );
    let plan = plan(&p).unwrap();
    assert_eq!(
      (plan.audio_index, plan.copy_audio, plan.hevc),
      (Some(2), true, false)
    );
  }

  #[test]
  fn reencodes_xvid_and_seeks_on_resume() {
    let p = probe(r#"{"streams":[{"index":0,"codec_type":"video","codec_name":"mpeg4"}]}"#);
    let plan = plan(&p).unwrap();
    let args = ffmpeg_args("http://x/f.avi", Path::new("/tmp/h"), &plan, 125.5).join(" ");
    assert!(args.starts_with("-hide_banner -loglevel error -nostdin -ss 125.500 -fflags"));
    assert!(args.contains("-c:v h264_videotoolbox"));
    assert!(!args.contains("-c:a"));
  }

  #[test]
  fn pins_event_playlists_to_the_start() {
    let p = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-PLAYLIST-TYPE:EVENT\n";
    let out = with_start_at_zero(p);
    assert!(out.starts_with("#EXTM3U\n#EXT-X-START:TIME-OFFSET=0,PRECISE=YES\n#EXT-X-VERSION:7"));
    assert_eq!(with_start_at_zero(&out), out);
  }

  #[tokio::test]
  async fn serves_playlists_with_start_tag_and_segments() {
    let dir = std::env::temp_dir().join(format!("pt-hls-test-{}", std::process::id()));
    tokio::fs::create_dir_all(dir.join("7")).await.unwrap();
    tokio::fs::write(
      dir.join("7/index.m3u8"),
      "#EXTM3U\n#EXTINF:4,\nseg00000.m4s\n",
    )
    .await
    .unwrap();
    tokio::fs::write(dir.join("7/seg00000.m4s"), b"abc")
      .await
      .unwrap();
    let port = serve_dir(dir.clone()).await.unwrap();
    let base = format!("http://127.0.0.1:{port}/7");
    let pl = reqwest::get(format!("{base}/index.m3u8")).await.unwrap();
    assert_eq!(pl.headers()["cache-control"], "no-cache");
    assert!(
      pl.text()
        .await
        .unwrap()
        .contains("#EXT-X-START:TIME-OFFSET=0")
    );
    let seg = reqwest::get(format!("{base}/seg00000.m4s")).await.unwrap();
    assert_eq!(seg.bytes().await.unwrap().as_ref(), b"abc");
    assert_eq!(last_requested().lock().unwrap().get("7"), Some(&0));
    assert_eq!(
      reqwest::get(format!("http://127.0.0.1:{port}/x/index.m3u8"))
        .await
        .unwrap()
        .status(),
      404
    );
    let _ = tokio::fs::remove_dir_all(dir).await;
  }

  #[test]
  fn finds_the_keyframe_before_the_resume_point() {
    let csv = "1548.215,K__\n1549.000,___\n1556.723,K__\n1560.100,___\n1562.300,K__\n";
    assert_eq!(keyframe_before(csv, 1561.3), Some(1556.723));
    assert_eq!(keyframe_before(csv, 1556.723), Some(1556.723));
    assert_eq!(keyframe_before(csv, 1500.0), None);
    assert_eq!(keyframe_before("", 10.0), None);
  }

  /// Real ffmpeg: resume mid-GOP and check sound and picture start together.
  #[tokio::test]
  async fn resume_keeps_audio_and_video_in_sync() {
    let (Some(ffmpeg), Some(ffprobe)) = (find_tool("ffmpeg"), find_tool("ffprobe")) else {
      eprintln!("ffmpeg not installed, skipping");
      return;
    };
    let dir = std::env::temp_dir().join(format!("pt-sync-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let src = dir.join("src.mkv");
    // keyframe every 5 s, AC-3 audio (gets converted to AAC like E-AC-3 would)
    let ok = std::process::Command::new(&ffmpeg)
      .args([
        "-v",
        "error",
        "-f",
        "lavfi",
        "-i",
        "testsrc2=size=320x180:rate=24",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=440:sample_rate=48000",
        "-t",
        "40",
        "-c:v",
        "libx264",
        "-g",
        "120",
        "-keyint_min",
        "120",
        "-sc_threshold",
        "0",
        "-c:a",
        "ac3",
        "-y",
      ])
      .arg(&src)
      .status()
      .unwrap();
    assert!(ok.success());
    let out = dir.join("hls");
    let remux = Remux::start(src.to_str().unwrap(), &out, 13.0)
      .await
      .unwrap();
    assert!(
      (remux.offset() - 10.0).abs() < 0.05,
      "offset {}",
      remux.offset()
    );
    tokio::time::sleep(Duration::from_secs(2)).await;
    let first = dir.join("first.mp4");
    let mut bytes = std::fs::read(out.join("init.mp4")).unwrap();
    bytes.extend(std::fs::read(out.join("seg00000.m4s")).unwrap());
    std::fs::write(&first, bytes).unwrap();
    let probe = std::process::Command::new(&ffprobe)
      .args([
        "-v",
        "error",
        "-show_entries",
        "stream=codec_type,start_time",
        "-of",
        "csv=p=0",
      ])
      .arg(&first)
      .output()
      .unwrap();
    let text = String::from_utf8_lossy(&probe.stdout).to_string();
    let starts: Vec<f64> = text
      .lines()
      .filter_map(|l| l.split(',').nth(1)?.trim().parse().ok())
      .collect();
    assert_eq!(starts.len(), 2, "{text}");
    assert!(
      (starts[0] - starts[1]).abs() < 0.1,
      "audio/video start apart: {text}"
    );
    remux.kill().await;
    let _ = std::fs::remove_dir_all(dir);
  }

  #[test]
  fn parses_segment_paths() {
    assert_eq!(segment_of("/7/seg00123.m4s"), Some(("7".into(), 123)));
    assert_eq!(segment_of("/7/index.m3u8"), None);
    assert_eq!(segment_of("/x/seg00001.m4s"), None);
    assert_eq!(segment_of("/7/a/seg00001.m4s"), None);
  }

  #[test]
  fn prunes_only_far_behind_the_player() {
    let dir = std::env::temp_dir().join(format!("pt-prune-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    for n in 0..200u32 {
      std::fs::write(dir.join(format!("seg{n:05}.m4s")), b"x").unwrap();
    }
    let next = prune_behind(&dir, 0, 150, KEEP_SEGMENTS);
    assert_eq!(next, 75);
    assert!(!dir.join("seg00074.m4s").exists());
    assert!(dir.join("seg00075.m4s").exists());
    assert!(dir.join("seg00199.m4s").exists());
    // early on nothing is old enough
    assert_eq!(prune_behind(&dir, 75, 100, KEEP_SEGMENTS), 75);
    let left = std::fs::read_dir(&dir).unwrap().count();
    assert_eq!(left, 125);
    let _ = std::fs::remove_dir_all(dir);
  }

  #[test]
  fn ignores_cover_art_as_video() {
    let p = probe(
      r#"{"streams":[{"index":0,"codec_type":"video","codec_name":"mjpeg"},
      {"index":1,"codec_type":"video","codec_name":"h264"}]}"#,
    );
    assert_eq!(plan(&p).unwrap().video_index, 1);
  }
}
