//! Live smoke test: `cargo run -p popcorntime-stream --example smoke -- <magnet> <imdb>`
//! Streams the main video, proves Range reads + ffprobe work, then lists
//! subtitles matched by the OpenSubtitles hash and drops everything.
use popcorntime_stream::{FileHint, Listen, StreamEngine, subtitles};
use std::time::{Duration, Instant};

#[tokio::main]
async fn main() -> anyhow::Result<()> {
  let _ = tracing_subscriber::fmt()
    .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
    .try_init();
  let mut args = std::env::args().skip(1);
  let magnet = args.next().expect("magnet");
  let imdb = args.next().expect("imdb");
  let dir = std::env::temp_dir().join("popcorn-smoke");
  // SMOKE_LISTEN=off|tcp|utp (default: the app's setting)
  let listen = match std::env::var("SMOKE_LISTEN").as_deref() {
    Ok("off") => Listen::Off,
    Ok("tcp") => Listen::Tcp,
    _ => Listen::TcpAndUtp,
  };
  let engine = StreamEngine::start_with(dir.clone(), listen).await?;
  let t0 = Instant::now();
  let env_u32 = |k: &str| std::env::var(k).ok().and_then(|v| v.parse().ok());
  let hint = FileHint {
    season: env_u32("SMOKE_SEASON"),
    episode: env_u32("SMOKE_EPISODE"),
    ..Default::default()
  };
  let start_at = std::env::var("SMOKE_START")
    .ok()
    .and_then(|v| v.parse().ok());
  let direct = std::env::var("SMOKE_DIRECT").is_ok();
  let info = engine.play(&magnet, &hint, start_at, direct).await?;
  println!("PLAY {:?} after {:?}", info, t0.elapsed());
  // SMOKE_BENCH=<secs>: only measure download speed and peers, then stop
  if let Some(secs) = env_u32("SMOKE_BENCH") {
    let mut last = 0.0;
    for i in 1..=(secs / 5) {
      tokio::time::sleep(Duration::from_secs(5)).await;
      if let Some(s) = engine.status().await? {
        println!(
          "BENCH {listen:?} t={:>3}s peers={:>3} {:>6.1} MB total  {:>5.2} MB/s (5 s)",
          i * 5,
          s.peers,
          s.progress_bytes / 1e6,
          (s.progress_bytes - last) / 5e6
        );
        last = s.progress_bytes;
      }
    }
    engine.stop(false).await?;
    return Ok(());
  }
  // first bytes + a seek near the end, like a player does
  let c = reqwest::Client::new();
  for range in [
    "bytes=0-65535",
    &format!("bytes={}-", info.file_size as u64 - 65536),
  ] {
    let t = Instant::now();
    let r = c
      .get(&info.url)
      .header("Range", range)
      .timeout(Duration::from_secs(180))
      .send()
      .await?;
    let st = r.status();
    let ct = r.headers().get("content-type").cloned();
    let cr = r.headers().get("content-range").cloned();
    let b = r.bytes().await?;
    println!(
      "RANGE {range} -> {st} {ct:?} {cr:?} {} bytes in {:?}",
      b.len(),
      t.elapsed()
    );
  }
  let (hash, size) = engine.current_osdb_hash().await?;
  println!("OSDB {hash} {size}");
  let subs = subtitles::list(&imdb, Some((hash, size))).await?;
  println!(
    "SUBS {}: {:?}",
    subs.len(),
    subs.iter().take(4).map(|s| &s.label).collect::<Vec<_>>()
  );
  if let Some(s) = subs.first() {
    let vtt = subtitles::fetch_vtt(&s.url).await?;
    if let Ok(path) = std::env::var("SMOKE_VTT") {
      std::fs::write(path, &vtt)?;
    }
    println!(
      "VTT {} chars, head: {:?}",
      vtt.len(),
      vtt.chars().take(80).collect::<String>()
    );
  }
  println!("URL {}", info.url);
  println!("PLAY_URL {}", info.play_url.clone().unwrap_or_default());
  if let Ok(wait) = std::env::var("SMOKE_HOLD") {
    // keep serving so an external player (ffprobe) can hit the URL
    tokio::time::sleep(Duration::from_secs(wait.parse().unwrap_or(30))).await;
  }
  println!("STATUS {:?}", engine.status().await?);
  engine.stop(false).await?;
  let left = std::fs::read_dir(&dir)?.count();
  println!("STOPPED, entries left in cache dir: {left}");
  Ok(())
}
