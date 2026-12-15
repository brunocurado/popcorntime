//! In-app torrent streaming (libtorrent, librqbit as fallback) plus subtitles.
//!
//! One film plays at a time: `play` drops whatever was streaming before.
//! With libtorrent the files stay on disk when asked (`stop(true)`), each
//! torrent in its own folder under the kept dir, and are found again the
//! next time the same torrent is played; the caller decides what to delete
//! (`kept`, `forget`). The next episode may be fetched ahead (`prefetch`)
//! while the current one plays. The scratch dir (remux segments, the
//! librqbit fallback's files) is wiped on start and on `stop`.
//!
//! Containers the WebView can't open (mkv, avi…) are remuxed on the fly by
//! ffmpeg into HLS (fMP4 segments) under `<cache>/hls`, served on a second
//! local port; video is copied when it is H.264/HEVC, audio becomes AAC.

pub mod lt;
pub mod opensubtitles;
pub mod remux;
pub mod subsync;
pub mod subtitles;
pub mod trailer;
pub mod translate;
pub mod ytssubs;

use anyhow::{Context, Result};
use librqbit::{
  AddTorrent, AddTorrentOptions, AddTorrentResponse, Api, DhtSessionConfig, Session,
  SessionOptions,
  api::TorrentIdOrHash,
  http_api::{HttpApi, HttpApiOptions},
};
use serde::{Deserialize, Serialize};
use std::{path::PathBuf, sync::Arc};
use tokio::sync::Mutex;

/// Hard ceiling for one streamed file (agreed cache budget).
pub const CACHE_CAP_BYTES: u64 = 8 * 1024 * 1024 * 1024;

const VIDEO_EXT: &[&str] = &["mp4", "m4v", "mkv", "webm", "mov", "avi"];
/// Containers WKWebView's <video> can open; the rest go to VLC.
const IN_APP_EXT: &[&str] = &["mp4", "m4v", "mov", "webm"];

#[derive(Debug, Clone, Serialize, Deserialize, specta::Type)]
pub struct StreamInfo {
  pub torrent_id: u32,
  pub file_index: u32,
  pub file_name: String,
  /// Bytes, as f64 so it survives the JS number boundary for big files.
  pub file_size: f64,
  /// Raw file over HTTP (Range-capable) — what VLC and subtitles hashing use.
  pub url: String,
  /// What the in-app <video> should load: the raw file for mp4/mov/webm,
  /// the HLS playlist when the file was remuxed, `None` when neither works.
  pub play_url: Option<String>,
  /// The in-app player can show it (natively or through the remux).
  pub in_app: bool,
  /// True when `play_url` is the ffmpeg HLS remux.
  pub remuxed: bool,
  /// Seconds skipped at the start of the remux (resume); the player adds it
  /// to `currentTime` to get the film position.
  pub time_offset: f64,
  /// Film length in seconds when known (from ffprobe), else 0.
  pub duration: f64,
  /// Why the remux didn't start (dead swarm, missing ffmpeg…), for the UI.
  pub remux_error: Option<String>,
  /// "libtorrent" or "librqbit" (the fallback when libtorrent is missing)
  pub engine: String,
  /// The torrent's info-hash: names its kept files ("" with librqbit, which keeps none).
  pub key: String,
  /// Bytes per piece (0 when unknown). The player needs whole pieces at both
  /// ends of the file before the first frame: big pieces, slow start.
  pub piece_bytes: f64,
}

/// A torrent being fetched ahead of time (the next episode).
#[derive(Debug, Clone, Serialize, Deserialize, specta::Type)]
pub struct Ahead {
  pub key: String,
  pub file_name: String,
  pub file_size: f64,
}

/// Which file to stream inside a multi-file torrent (season packs).
#[derive(Debug, Clone, Default, Serialize, Deserialize, specta::Type)]
pub struct FileHint {
  pub file_idx: Option<u32>,
  pub file_name: Option<String>,
  pub season: Option<u32>,
  pub episode: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize, specta::Type)]
pub struct StreamStatus {
  pub state: String,
  pub progress_bytes: f64,
  pub total_bytes: f64,
  pub download_mbps: f64,
  pub peers: u32,
  /// Only the two ends of the file are wanted yet: the speed says nothing.
  pub starting: bool,
}

/// Which torrent library does the downloading.
enum Backend {
  /// libtorrent through `ltstream.py` (TCP only) — the fast one
  Lt(lt::LtHelper),
  /// librqbit in-process — used when libtorrent isn't installed
  Rq {
    api: Api,
    session: Arc<Session>,
    port: u16,
  },
}

struct Current {
  id: usize,
  idx: u32,
  /// libtorrent info-hash (empty for librqbit)
  key: String,
  /// the file over HTTP (Range-capable)
  url: String,
}

pub struct StreamEngine {
  backend: Backend,
  hls_port: u16,
  dir: PathBuf,
  current: Mutex<Option<Current>>,
  /// info-hash of the torrent fetched ahead (libtorrent only)
  ahead: Mutex<Option<String>>,
  remux: Mutex<Option<remux::Remux>>,
  /// bumped by every play(): only the newest request may own the stream
  generation: std::sync::atomic::AtomicU64,
  /// stream ids for libtorrent (librqbit has its own)
  next_id: std::sync::atomic::AtomicUsize,
}

fn ext_of(name: &str) -> String {
  name.rsplit('.').next().unwrap_or("").to_ascii_lowercase()
}

fn is_video(name: &str) -> bool {
  VIDEO_EXT.contains(&ext_of(name).as_str()) && !name.to_ascii_lowercase().contains("sample")
}

fn basename(name: &str) -> &str {
  name.rsplit(['/', '\\']).next().unwrap_or(name)
}

/// Does `name` look like episode `season`x`episode` (S01E02, 1x02, s01.e02)?
pub fn matches_episode(name: &str, season: u32, episode: u32) -> bool {
  let n = basename(name).to_ascii_lowercase();
  let digit_after = |rest: &str| rest.chars().next().is_some_and(|c| c.is_ascii_digit());
  let candidates = [
    format!("s{season:02}e{episode:02}"),
    format!("s{season}e{episode:02}"),
    format!("s{season:02}.e{episode:02}"),
    format!("{season}x{episode:02}"),
  ];
  candidates.iter().any(|c| {
    n.match_indices(c.as_str()).any(|(i, _)| {
      let before_ok =
        c.starts_with('s') || i == 0 || !n[..i].ends_with(|ch: char| ch.is_ascii_digit());
      before_ok && !digit_after(&n[i + c.len()..])
    })
  })
}

/// Pick the largest video file; `None` when the torrent has no video.
pub fn pick_video(files: &[(String, u64)]) -> Option<usize> {
  pick_file(files, &FileHint::default())
}

/// Choose the file to stream: exact name from the source, then the episode
/// tag, then the source's index, then the largest video.
pub fn pick_file(files: &[(String, u64)], hint: &FileHint) -> Option<usize> {
  let videos = || files.iter().enumerate().filter(|(_, (n, _))| is_video(n));
  if let Some(want) = hint.file_name.as_deref().filter(|n| !n.is_empty()) {
    let want = basename(want).to_ascii_lowercase();
    if let Some((i, _)) = videos().find(|(_, (n, _))| basename(n).to_ascii_lowercase() == want) {
      return Some(i);
    }
  }
  if let (Some(s), Some(e)) = (hint.season, hint.episode) {
    if let Some((i, _)) = videos()
      .filter(|(_, (n, _))| matches_episode(n, s, e))
      .max_by_key(|(_, (_, len))| *len)
    {
      return Some(i);
    }
    // a pack without our episode: refuse rather than play the wrong one
    if videos().count() > 1 {
      return None;
    }
  }
  if let Some(i) = hint.file_idx.map(|i| i as usize)
    && files.get(i).is_some_and(|(n, _)| is_video(n))
  {
    return Some(i);
  }
  videos().max_by_key(|(_, (_, len))| *len).map(|(i, _)| i)
}

pub fn plays_in_app(name: &str) -> bool {
  IN_APP_EXT.contains(&ext_of(name).as_str())
}

async fn wipe(dir: &PathBuf) {
  let _ = tokio::fs::remove_dir_all(dir).await;
  let _ = tokio::fs::create_dir_all(dir).await;
}

/// How the session accepts incoming peer connections.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Listen {
  /// outgoing connections only (the old behaviour)
  Off,
  /// TCP + UPnP port forwarding on the router
  Tcp,
  /// TCP + uTP (what qBittorrent/Transmission peers mostly speak) + UPnP
  TcpAndUtp,
}

impl Listen {
  pub fn options(self) -> Option<librqbit::ListenerOptions> {
    let mode = match self {
      Listen::Off => return None,
      Listen::Tcp => librqbit::ListenerMode::TcpOnly,
      Listen::TcpAndUtp => librqbit::ListenerMode::TcpAndUtp,
    };
    Some(librqbit::ListenerOptions {
      mode,
      // random port each run; announced to DHT and trackers
      listen_addr: (std::net::Ipv6Addr::UNSPECIFIED, 0).into(),
      enable_upnp_port_forwarding: true,
      ..Default::default()
    })
  }
}

impl StreamEngine {
  /// libtorrent when Homebrew's libtorrent is installed, else librqbit.
  pub async fn start(dir: PathBuf) -> Result<Arc<Self>> {
    Self::start_with(dir, Listen::TcpAndUtp).await
  }

  /// Like `start`, with libtorrent's files under `kept`, a folder that
  /// outlives the session (nothing in it is deleted unless asked).
  pub async fn start_keeping(dir: PathBuf, kept: PathBuf) -> Result<Arc<Self>> {
    Self::start_at(dir, Some(kept), Listen::TcpAndUtp).await
  }

  /// `listen` only applies to the librqbit fallback. `PT_ENGINE=librqbit`
  /// forces the fallback (tests, comparisons).
  pub async fn start_with(dir: PathBuf, listen: Listen) -> Result<Arc<Self>> {
    Self::start_at(dir, None, listen).await
  }

  async fn start_at(dir: PathBuf, kept: Option<PathBuf>, listen: Listen) -> Result<Arc<Self>> {
    wipe(&dir).await;
    // without a kept dir libtorrent's files go with the scratch dir
    let kept = kept.unwrap_or_else(|| dir.join("lt"));
    let want_rq = std::env::var("PT_ENGINE").as_deref() == Ok("librqbit");
    let lt = if want_rq {
      None
    } else {
      match lt::LtHelper::spawn(&kept).await {
        Ok(h) => Some(h),
        Err(e) => {
          tracing::warn!("libtorrent unavailable, using librqbit: {e:#}");
          None
        }
      }
    };
    let backend = match lt {
      Some(h) => Backend::Lt(h),
      None => Self::start_rqbit(&dir, listen).await?,
    };
    let hls_port = remux::serve_dir(dir.join("hls")).await?;
    tracing::info!(hls_port, engine = %Self::name_of(&backend), dir = %dir.display(), "stream engine ready");
    Ok(Arc::new(Self {
      backend,
      hls_port,
      dir,
      current: Mutex::new(None),
      ahead: Mutex::new(None),
      remux: Mutex::new(None),
      generation: std::sync::atomic::AtomicU64::new(0),
      next_id: std::sync::atomic::AtomicUsize::new(1),
    }))
  }

  async fn start_rqbit(dir: &std::path::Path, listen: Listen) -> Result<Backend> {
    let session = Session::new_with_opts(
      dir.to_path_buf(),
      SessionOptions {
        fastresume: false,
        persistence: None,
        // random DHT port and no state outside the cache dir
        dht: Some(DhtSessionConfig {
          persistence: None,
          ..Default::default()
        }),
        // Accept incoming peers. Without a listener we were invisible to the
        // swarm: the DHT never announced us and trackers got a port nobody
        // listens on, so only peers with an open port could ever be reached.
        listen: listen.options(),
        ..Default::default()
      },
    )
    .await
    .context("failed to start torrent session")?;
    let api = Api::new(session.clone(), None, None);
    let listener = librqbit_dualstack_sockets::socket::MaybeDualstackSocket::bind_tcp(
      "127.0.0.1:0".parse()?,
      librqbit_dualstack_sockets::BindOpts {
        request_dualstack: false,
        ..Default::default()
      },
    )
    .context("failed to bind stream server")?;
    let port = listener.socket().local_addr()?.port();
    let http = HttpApi::new(
      api.clone(),
      Some(HttpApiOptions {
        read_only: true,
        ..Default::default()
      }),
    );
    tokio::spawn(async move {
      if let Err(e) = http.make_http_api_and_run(listener, None).await {
        tracing::error!("stream server stopped: {e:#}");
      }
    });
    Ok(Backend::Rq { api, session, port })
  }

  fn name_of(b: &Backend) -> &'static str {
    match b {
      Backend::Lt(_) => "libtorrent",
      Backend::Rq { .. } => "librqbit",
    }
  }

  /// "libtorrent" or "librqbit".
  pub fn engine_name(&self) -> &'static str {
    Self::name_of(&self.backend)
  }

  /// Torrents alive in the engine (should be 0 or 1).
  pub async fn torrent_count(&self) -> usize {
    match &self.backend {
      Backend::Lt(h) => h.list().await.map(|v| v.len()).unwrap_or(0),
      Backend::Rq { api, .. } => api.api_torrent_list().torrents.len(),
    }
  }

  /// Drop every torrent except the current one and the one fetched ahead
  /// (a switched-away source may still be running). Their files stay.
  async fn drop_others(&self, keep_id: Option<usize>, keep_key: Option<&str>) {
    match &self.backend {
      Backend::Lt(h) => {
        let ahead = self.ahead.lock().await.clone();
        for other in h.list().await.unwrap_or_default() {
          if Some(other.as_str()) != keep_key && Some(&other) != ahead.as_ref() {
            tracing::info!(other, "dropping a leftover torrent");
            let _ = h.remove(&other, true).await;
          }
        }
      }
      Backend::Rq { api, session, .. } => {
        let others: Vec<usize> = api
          .api_torrent_list()
          .torrents
          .iter()
          .filter_map(|t| t.id)
          .filter(|&o| Some(o) != keep_id)
          .collect();
        for other in others {
          tracing::info!(other, "dropping a leftover torrent");
          let _ = session.delete(TorrentIdOrHash::Id(other), true).await;
        }
      }
    }
  }

  /// Drop the current torrent (`keep`: its files stay on disk). With `only`,
  /// a stop for an older stream (a closed player, a source we switched away
  /// from) drops that one and never the stream playing now.
  pub async fn stop_if(&self, only: Option<u32>, keep: bool) -> Result<()> {
    {
      let cur = self.current.lock().await;
      if let (Some(want), Some(c)) = (only, cur.as_ref())
        && want as usize != c.id
      {
        let (id, key) = (c.id, c.key.clone());
        drop(cur);
        self.drop_others(Some(id), Some(&key)).await;
        return Ok(());
      }
    }
    self.stop(keep).await
  }

  /// Drop the current torrent and the remux. With `keep` (libtorrent only)
  /// the torrent's files stay on disk; the one fetched ahead goes on.
  pub async fn stop(&self, keep: bool) -> Result<()> {
    if let Some(r) = self.remux.lock().await.take() {
      r.kill().await;
    }
    if let Some(c) = self.current.lock().await.take() {
      match &self.backend {
        Backend::Lt(h) => h
          .remove(&c.key, keep)
          .await
          .context("failed to drop torrent")?,
        Backend::Rq { session, .. } => session
          .delete(TorrentIdOrHash::Id(c.id), true)
          .await
          .context("failed to drop torrent")?,
      }
    }
    wipe(&self.dir).await;
    Ok(())
  }

  /// Fetch metadata, keep only the chosen video file and start streaming it;
  /// remux to HLS when the WebView can't open the container.
  pub async fn play(
    &self,
    magnet: &str,
    hint: &FileHint,
    start_at: Option<f64>,
    direct: bool,
  ) -> Result<StreamInfo> {
    use std::sync::atomic::Ordering;
    let mine = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
    // what was playing stays on disk: the caller decides what to delete
    self.stop(true).await?;
    let no_file = || match (hint.season, hint.episode) {
      (Some(s), Some(e)) => format!("this torrent has no file for S{s:02}E{e:02}"),
      _ => "this torrent has no video file".to_string(),
    };
    let too_big = |size: u64| {
      anyhow::anyhow!(
        "file is {:.1} GB, above the {} GB cache cap — pick a lighter version",
        size as f64 / 1e9,
        CACHE_CAP_BYTES / (1024 * 1024 * 1024)
      )
    };
    let mut piece_bytes = 0u64;
    let (cur, name, size) = match &self.backend {
      Backend::Lt(h) => {
        let (key, files, piece) = h.add(magnet).await?;
        piece_bytes = piece;
        {
          // the torrent fetched ahead is the one asked for: it plays now.
          // Any other one fetched ahead stops (it would share the line).
          let mut ahead = self.ahead.lock().await;
          if let Some(old) = ahead.take().filter(|old| *old != key) {
            let _ = h.remove(&old, true).await;
          }
        }
        let picked = pick_file(&files, hint);
        let Some(idx) = picked else {
          let _ = h.remove(&key, true).await;
          anyhow::bail!(no_file());
        };
        let (name, size) = files[idx].clone();
        if size > CACHE_CAP_BYTES {
          let _ = h.remove(&key, true).await;
          return Err(too_big(size));
        }
        // a newer play() started while this one waited for peers: it owns
        // the stream (otherwise two torrents split the bandwidth)
        if self.generation.load(Ordering::SeqCst) != mine {
          let _ = h.remove(&key, true).await;
          anyhow::bail!("superseded by a newer stream");
        }
        h.select(&key, idx as u32).await?;
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let url = h.stream_url(&key, idx as u32, basename(&name));
        (
          Current {
            id,
            idx: idx as u32,
            key,
            url,
          },
          name,
          size,
        )
      }
      Backend::Rq { session, port, .. } => {
        let listed = session
          .add_torrent(
            AddTorrent::from_url(magnet),
            Some(AddTorrentOptions {
              list_only: true,
              ..Default::default()
            }),
          )
          .await
          .context("could not read torrent metadata (no peers?)")?;
        let AddTorrentResponse::ListOnly(list) = listed else {
          anyhow::bail!("unexpected response while listing torrent");
        };
        let files: Vec<(String, u64)> = list
          .info
          .iter_file_details()
          .map(|d| (d.filename.to_string(), d.len))
          .collect();
        let idx = pick_file(&files, hint).with_context(no_file)?;
        let (name, size) = files[idx].clone();
        if size > CACHE_CAP_BYTES {
          return Err(too_big(size));
        }
        let added = session
          .add_torrent(
            AddTorrent::from_url(magnet),
            Some(AddTorrentOptions {
              only_files: Some(vec![idx]),
              overwrite: true,
              ..Default::default()
            }),
          )
          .await
          .context("failed to start torrent")?;
        let id = match added {
          AddTorrentResponse::Added(id, _) | AddTorrentResponse::AlreadyManaged(id, _) => id,
          AddTorrentResponse::ListOnly(_) => anyhow::bail!("torrent was only listed"),
        };
        if self.generation.load(Ordering::SeqCst) != mine {
          let _ = session.delete(TorrentIdOrHash::Id(id), true).await;
          anyhow::bail!("superseded by a newer stream");
        }
        let short = basename(&name).to_string();
        let url = format!(
          "http://127.0.0.1:{port}/torrents/{id}/stream/{idx}/{}",
          url::form_urlencoded::byte_serialize(short.as_bytes()).collect::<String>()
        );
        (
          Current {
            id,
            idx: idx as u32,
            key: String::new(),
            url,
          },
          name,
          size,
        )
      }
    };
    // one stream at a time: drop anything else still running
    self.drop_others(Some(cur.id), Some(&cur.key)).await;
    let (id, idx, url, key) = (cur.id, cur.idx, cur.url.clone(), cur.key.clone());
    *self.current.lock().await = Some(cur);
    let mut info = StreamInfo {
      torrent_id: id as u32,
      file_index: idx,
      play_url: None,
      in_app: false,
      remuxed: false,
      time_offset: 0.0,
      duration: 0.0,
      remux_error: None,
      engine: self.engine_name().to_string(),
      key,
      piece_bytes: piece_bytes as f64,
      url,
      file_name: basename(&name).to_string(),
      file_size: size as f64,
    };
    // `direct`: the native player (mpv) reads anything, no conversion
    if direct || plays_in_app(&info.file_name) {
      info.play_url = Some(info.url.clone());
      info.in_app = true;
      return Ok(info);
    }
    // mkv/avi…: remux; if ffmpeg is missing or fails, the UI offers VLC.
    match remux::Remux::start(
      &info.url,
      &self.dir.join("hls").join(id.to_string()),
      start_at.unwrap_or(0.0),
    )
    .await
    {
      Ok(r) => {
        info.play_url = Some(format!(
          "http://127.0.0.1:{}/{id}/index.m3u8",
          self.hls_port
        ));
        info.in_app = true;
        info.remuxed = true;
        info.time_offset = r.offset();
        info.duration = r.duration();
        *self.remux.lock().await = Some(r);
      }
      Err(e) => {
        tracing::warn!("remux unavailable, VLC fallback: {e:#}");
        info.remux_error = Some(format!("{e:#}"));
      }
    }
    Ok(info)
  }

  pub async fn status(&self) -> Result<Option<StreamStatus>> {
    let (id, key) = match self.current.lock().await.as_ref() {
      Some(c) => (c.id, c.key.clone()),
      None => return Ok(None),
    };
    match &self.backend {
      Backend::Lt(h) => Ok(h.status(&key).await?.map(|s| StreamStatus {
        state: s.state,
        progress_bytes: s.progress_bytes,
        total_bytes: s.total_bytes,
        download_mbps: s.download_rate / (1024.0 * 1024.0),
        peers: s.peers,
        starting: s.starting,
      })),
      Backend::Rq { api, .. } => {
        let s = api.api_stats_v1(TorrentIdOrHash::Id(id))?;
        let (mbps, peers) = s
          .live
          .as_ref()
          .map(|l| (l.download_speed.mbps, l.snapshot.peer_stats.live))
          .unwrap_or((0.0, 0));
        Ok(Some(StreamStatus {
          state: s.state.to_string(),
          progress_bytes: s.progress_bytes as f64,
          total_bytes: s.total_bytes as f64,
          download_mbps: mbps,
          peers,
          starting: false,
        }))
      }
    }
  }

  /// Start downloading another torrent's file while the current one plays
  /// (the next episode, once this one is complete). Only one at a time; it
  /// becomes the stream when `play` is called with the same magnet.
  pub async fn prefetch(&self, magnet: &str, hint: &FileHint) -> Result<Ahead> {
    let Backend::Lt(h) = &self.backend else {
      anyhow::bail!("fetching ahead needs libtorrent");
    };
    let (key, files, _) = h.add(magnet).await?;
    let playing = self.current.lock().await.as_ref().map(|c| c.key.clone());
    // a season pack already playing: choosing another file in it would take
    // the picture away from the episode on screen
    anyhow::ensure!(
      playing.as_deref() != Some(key.as_str()),
      "that torrent is the one playing"
    );
    let idx = match pick_file(&files, hint) {
      Some(i) if files[i].1 <= CACHE_CAP_BYTES => i,
      _ => {
        let _ = h.remove(&key, true).await;
        anyhow::bail!("nothing in that torrent to fetch ahead");
      }
    };
    let before = self.ahead.lock().await.replace(key.clone());
    if let Some(old) = before.filter(|o| *o != key) {
      let _ = h.remove(&old, true).await;
    }
    h.select(&key, idx as u32).await?;
    Ok(Ahead {
      key,
      file_name: basename(&files[idx].0).to_string(),
      file_size: files[idx].1 as f64,
    })
  }

  /// How the torrent fetched ahead is doing (`None`: there is none).
  pub async fn ahead_status(&self) -> Option<StreamStatus> {
    let key = self.ahead.lock().await.clone()?;
    let Backend::Lt(h) = &self.backend else {
      return None;
    };
    let s = h.status(&key).await.ok()??;
    Some(StreamStatus {
      state: s.state,
      progress_bytes: s.progress_bytes,
      total_bytes: s.total_bytes,
      download_mbps: s.download_rate / (1024.0 * 1024.0),
      peers: s.peers,
      starting: s.starting,
    })
  }

  /// Stop fetching ahead (its files stay on disk).
  pub async fn drop_ahead(&self) {
    if let (Some(key), Backend::Lt(h)) = (self.ahead.lock().await.take(), &self.backend) {
      let _ = h.remove(&key, true).await;
    }
  }

  /// What libtorrent has on disk, torrent by torrent (nothing with librqbit).
  pub async fn kept(&self) -> Result<Vec<lt::Kept>> {
    match &self.backend {
      Backend::Lt(h) => h.kept().await,
      Backend::Rq { .. } => Ok(Vec::new()),
    }
  }

  /// Delete kept files (`None`: all). Torrents in use are left alone.
  pub async fn forget(&self, ids: Option<&[String]>) -> Result<()> {
    match &self.backend {
      Backend::Lt(h) => h.forget(ids).await,
      Backend::Rq { .. } => Ok(()),
    }
  }

  /// OpenSubtitles hash of the current file (size + first/last 64 KiB),
  /// read through the stream URL like a player would.
  pub async fn current_osdb_hash(&self) -> Result<(String, u64)> {
    let url = self
      .current
      .lock()
      .await
      .as_ref()
      .map(|c| c.url.clone())
      .context("nothing is streaming")?;
    let client = reqwest::Client::builder().no_proxy().build()?;
    let get = |range: String| {
      let (client, url) = (client.clone(), url.clone());
      async move {
        let r = client
          .get(&url)
          .header("Range", range)
          .timeout(std::time::Duration::from_secs(180))
          .send()
          .await?
          .error_for_status()?;
        let total = r
          .headers()
          .get("content-range")
          .and_then(|v| v.to_str().ok())
          .and_then(|v| v.rsplit('/').next())
          .and_then(|v| v.parse::<u64>().ok());
        anyhow::Ok((total, r.bytes().await?.to_vec()))
      }
    };
    let (total, head) = get("bytes=0-65535".to_string()).await?;
    let len = total.context("no Content-Range from the stream server")?;
    let chunk = 65536u64.min(len);
    let (_, tail) = get(format!("bytes={}-{}", len - chunk, len - 1)).await?;
    anyhow::ensure!(
      head.len() as u64 >= chunk && tail.len() as u64 >= chunk,
      "short read"
    );
    Ok((
      subtitles::osdb_hash(len, &head[..chunk as usize], &tail[..chunk as usize]),
      len,
    ))
  }
}

#[cfg(test)]
mod tests {
  use super::*;

  fn files(names: &[(&str, u64)]) -> Vec<(String, u64)> {
    names.iter().map(|(n, l)| (n.to_string(), *l)).collect()
  }

  #[test]
  fn picks_episode_inside_a_season_pack() {
    let f = files(&[
      ("Show S01/Show.S01E01.1080p.mkv", 900),
      ("Show S01/Show.S01E02.1080p.mkv", 800),
      ("Show S01/Show.S01E12.1080p.mkv", 1000),
      ("Show S01/sample.mkv", 5000),
    ]);
    let ep = |s, e| FileHint {
      season: Some(s),
      episode: Some(e),
      ..Default::default()
    };
    assert_eq!(pick_file(&f, &ep(1, 2)), Some(1));
    assert_eq!(pick_file(&f, &ep(1, 1)), Some(0)); // not S01E12
    assert_eq!(pick_file(&f, &ep(1, 3)), None); // absent: never the wrong one
    // no hint: largest real video (sample excluded)
    assert_eq!(pick_video(&f), Some(2));
  }

  #[test]
  fn exact_name_and_index_hints_win() {
    let f = files(&[("a.mkv", 10), ("b/Show.S02E05.mkv", 5), ("c.nfo", 1)]);
    let by_name = FileHint {
      file_name: Some("Show.S02E05.mkv".into()),
      ..Default::default()
    };
    assert_eq!(pick_file(&f, &by_name), Some(1));
    let by_idx = FileHint {
      file_idx: Some(1),
      ..Default::default()
    };
    assert_eq!(pick_file(&f, &by_idx), Some(1));
    let bad_idx = FileHint {
      file_idx: Some(2),
      ..Default::default()
    };
    assert_eq!(pick_file(&f, &bad_idx), Some(0));
  }

  #[test]
  fn episode_tags() {
    assert!(matches_episode("Breaking.Bad.S01E02.mkv", 1, 2));
    assert!(matches_episode("breaking bad 1x02 cat.mkv", 1, 2));
    assert!(!matches_episode("Breaking.Bad.S01E20.mkv", 1, 2));
    assert!(!matches_episode("Show.11x02.mkv", 1, 2));
  }
}
