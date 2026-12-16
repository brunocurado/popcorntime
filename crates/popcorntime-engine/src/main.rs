//! The engine of the native Mac app: catalogue, torrent sources, streaming and
//! subtitles behind a local door, so the interface (SwiftUI) holds no network
//! or torrent code.
//!
//!   popcorntime-engine --cache <dir> [--logs <dir>]
//!
//! prints `READY <port> <token>` and then answers `POST /rpc/<command>` on
//! 127.0.0.1 (JSON in, JSON out, header `x-pt-token`). It leaves with the app:
//! when its parent goes away it drops the torrent. What was downloaded stays
//! under `<cache>/kept` until the app asks for it to be deleted.

use anyhow::{Context, Result};
use axum::{
  Router,
  body::Bytes,
  extract::{Path, State},
  http::{HeaderMap, StatusCode},
  response::{IntoResponse, Response},
  routing::post,
};
use popcorntime_stream::{
  FileHint, StreamEngine,
  opensubtitles::{
    Credentials, KeychainStore, MemoryStore, OpenSubtitles, Query, SecretStore, TRACK_SCHEME,
  },
  subtitles::{PREFERRED_LANGS, SubtitleTrack},
  translate::TranslationJob,
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use std::{
  path::PathBuf,
  sync::{Arc, Mutex},
  time::{Duration, Instant},
};
use tokio::sync::OnceCell;

/// The file's fingerprint needs its first and last 64 KiB from the swarm;
/// past this the subtitles are listed without it.
const HASH_WAIT: Duration = Duration::from_secs(8);

struct App {
  token: String,
  dir: PathBuf,
  kept: PathBuf,
  tools_dir: PathBuf,
  engine: OnceCell<Arc<StreamEngine>>,
  trailer_port: OnceCell<u16>,
  opensubs: OpenSubtitles,
  translation: Mutex<Option<(u64, Arc<TranslationJob>)>>,
  translation_ids: std::sync::atomic::AtomicU64,
}

impl App {
  async fn engine(&self) -> Result<Arc<StreamEngine>> {
    self
      .engine
      .get_or_try_init(|| StreamEngine::start_keeping(self.dir.clone(), self.kept.clone()))
      .await
      .cloned()
  }
}

fn arg<T: DeserializeOwned>(v: Value) -> Result<T> {
  serde_json::from_value(v).context("bad arguments")
}

fn out<T: Serialize>(v: T) -> Result<Value> {
  serde_json::to_value(v).context("could not encode the answer")
}

#[derive(Deserialize)]
struct MagnetArgs {
  hash: String,
  name: String,
}

#[derive(Deserialize)]
struct MovieSourcesArgs {
  imdb_code: String,
  title: Option<String>,
  year: Option<u32>,
  /// wait for the slow sources too (the first answer was thin)
  #[serde(default)]
  patient: bool,
}

#[derive(Deserialize)]
struct EpisodeArgs {
  imdb_code: String,
  #[serde(default)]
  show: String,
  season: u32,
  episode: u32,
  /// wait for the slow sources too (the first answer was thin)
  #[serde(default)]
  patient: bool,
}

#[derive(Deserialize)]
struct HashesArgs {
  hashes: Vec<String>,
}

#[derive(Deserialize)]
struct CatalogArgs {
  genre: Option<String>,
  search: Option<String>,
  #[serde(default)]
  skip: u32,
}

#[derive(Deserialize)]
struct ImdbArgs {
  imdb_code: String,
}

#[derive(Deserialize)]
struct PlayArgs {
  magnet: String,
  hint: Option<FileHint>,
  start_at: Option<f64>,
}

#[derive(Deserialize)]
struct StopArgs {
  torrent_id: Option<u32>,
  /// leave the files on disk for next time
  #[serde(default)]
  keep: bool,
}

#[derive(Deserialize)]
struct AheadArgs {
  magnet: String,
  hint: Option<FileHint>,
}

#[derive(Deserialize)]
struct ForgetArgs {
  ids: Vec<String>,
}

#[derive(Deserialize)]
struct SubtitlesArgs {
  imdb_code: String,
  season: Option<u32>,
  episode: Option<u32>,
}

#[derive(Deserialize)]
struct UrlArgs {
  url: String,
}

#[derive(Deserialize)]
struct CueSpan {
  start: f64,
  end: f64,
}

#[derive(Deserialize)]
struct SyncArgs {
  url: String,
  cues: Vec<CueSpan>,
  starts: Vec<f64>,
}

#[derive(Deserialize)]
struct TranslateArgs {
  url: String,
  start_at: Option<f64>,
}

#[derive(Deserialize)]
struct JobArgs {
  job_id: u64,
}

#[derive(Deserialize)]
struct TrailerArgs {
  youtube_id: String,
}

async fn fetch_any_vtt(app: &App, url: &str) -> Result<String> {
  if url.starts_with(TRACK_SCHEME) {
    return app.opensubs.fetch_vtt(url).await;
  }
  if url.starts_with(popcorntime_stream::ytssubs::TRACK_SCHEME) {
    return popcorntime_stream::ytssubs::fetch_vtt(url).await;
  }
  popcorntime_stream::subtitles::fetch_vtt(url).await
}

/// Group tracks by preferred language (PT-PT, PT-BR, EN…), keeping each
/// list's own order inside a language: `first` before `second`.
fn merge_by_language(first: Vec<SubtitleTrack>, second: Vec<SubtitleTrack>) -> Vec<SubtitleTrack> {
  let rank = |l: &str| PREFERRED_LANGS.iter().position(|p| *p == l).unwrap_or(99);
  let mut all: Vec<(usize, usize, SubtitleTrack)> = first
    .into_iter()
    .chain(second)
    .enumerate()
    .map(|(i, t)| (rank(&t.lang), i, t))
    .collect();
  all.sort_by_key(|(r, i, _)| (*r, *i));
  all.into_iter().map(|(_, _, t)| t).collect()
}

/// Subtitles for a title. Called once the stream exists, so the fingerprint
/// of the very file being played goes along and subtitles made for that
/// release come first. `hashed` tells the interface whether it did.
async fn subtitles_list(app: &App, a: SubtitlesArgs) -> Result<Value> {
  let video = match app.engine.get() {
    Some(engine) => tokio::time::timeout(HASH_WAIT, engine.current_osdb_hash())
      .await
      .ok()
      .and_then(|r| r.ok()),
    None => None,
  };
  let hashed = video.is_some();
  let ep = a.season.zip(a.episode);
  let addon_fut = popcorntime_stream::subtitles::list_for(&a.imdb_code, ep, video.clone());
  let ytssubs_fut = async {
    if ep.is_some() {
      return Ok(Vec::new()); // yts-subs has no series
    }
    popcorntime_stream::ytssubs::list(&a.imdb_code, PREFERRED_LANGS).await
  };
  let (addon, ytssubs) = tokio::join!(addon_fut, ytssubs_fut);
  let addon = addon.unwrap_or_else(|e| {
    tracing::warn!("subtitle addon failed: {e:#}");
    Vec::new()
  });
  let ytssubs = ytssubs.unwrap_or_else(|e| {
    tracing::warn!("yts-subs failed: {e:#}");
    Vec::new()
  });
  let mut tracks = merge_by_language(addon, ytssubs);
  if !tracks.iter().any(|t| t.lang == "por" || t.lang == "pob") {
    // no Portuguese from the free sources: OpenSubtitles.com, if configured
    let mut languages = vec!["pt-pt".to_string(), "pt-br".to_string()];
    if !tracks.iter().any(|t| t.lang == "eng") {
      languages.push("en".to_string());
    }
    let query = Query {
      imdb: a.imdb_code.clone(),
      episode: ep,
      moviehash: video.map(|(h, _)| h),
      languages,
    };
    match app.opensubs.search(&query, PREFERRED_LANGS).await {
      Ok(Some(official)) => tracks = merge_by_language(official, tracks),
      Ok(None) => {}
      Err(e) => tracing::warn!("opensubtitles.com fallback failed: {e:#}"),
    }
  }
  Ok(json!({ "tracks": tracks, "hashed": hashed }))
}

async fn dispatch(app: &App, cmd: &str, a: Value) -> Result<Value> {
  match cmd {
    "ping" => Ok(json!({
      "ok": true,
      "version": env!("CARGO_PKG_VERSION"),
      "translation": popcorntime_stream::translate::available(),
      "engine": app.engine.get().map(|e| e.engine_name()),
    })),

    // ---- catalogue
    "yts_list_movies" => out(popcorntime_yts_client::list_movies(&arg(a)?).await?),
    "yts_movie_details" => out(popcorntime_yts_client::movie_details(&arg(a)?).await?),
    "magnet_url" => {
      let a: MagnetArgs = arg(a)?;
      out(popcorntime_yts_client::magnet_url(&a.hash, &a.name, &[])?)
    }
    "series_catalog" => {
      let a: CatalogArgs = arg(a)?;
      out(
        popcorntime_yts_client::cinemeta::series_catalog(
          a.genre.as_deref(),
          a.search.as_deref(),
          a.skip,
        )
        .await?,
      )
    }
    "series_meta" => {
      let a: ImdbArgs = arg(a)?;
      out(popcorntime_yts_client::cinemeta::series_meta(&a.imdb_code).await?)
    }

    // ---- torrent sources
    "movie_sources" => {
      let a: MovieSourcesArgs = arg(a)?;
      out(
        popcorntime_yts_client::extra_sources(&a.imdb_code, a.title.as_deref(), a.year, a.patient)
          .await?,
      )
    }
    "episode_sources" => {
      let a: EpisodeArgs = arg(a)?;
      out(
        popcorntime_yts_client::sources::episode_sources(
          &a.imdb_code,
          &a.show,
          a.season,
          a.episode,
          a.patient,
        )
        .await?,
      )
    }
    "torrent_health" => {
      let a: HashesArgs = arg(a)?;
      out(popcorntime_yts_client::health::scrape_health(&a.hashes).await)
    }

    // ---- streaming
    "stream_warm" => {
      let engine = app.engine().await?;
      Ok(json!({ "engine": engine.engine_name() }))
    }
    "stream_play" => {
      let a: PlayArgs = arg(a)?;
      anyhow::ensure!(a.magnet.starts_with("magnet:?"), "not a magnet link");
      // the native player (mpv) reads any container: always the raw file
      out(
        app
          .engine()
          .await?
          .play(&a.magnet, &a.hint.unwrap_or_default(), a.start_at, true)
          .await?,
      )
    }
    "stream_stop" => {
      let a: StopArgs = arg(a)?;
      if let Some(engine) = app.engine.get() {
        engine.stop_if(a.torrent_id, a.keep).await?;
      }
      Ok(Value::Null)
    }
    "stream_prefetch" => {
      let a: AheadArgs = arg(a)?;
      anyhow::ensure!(a.magnet.starts_with("magnet:?"), "not a magnet link");
      out(
        app
          .engine()
          .await?
          .prefetch(&a.magnet, &a.hint.unwrap_or_default())
          .await?,
      )
    }
    "stream_prefetch_status" => match app.engine.get() {
      Some(engine) => out(engine.ahead_status().await),
      None => Ok(Value::Null),
    },
    "stream_prefetch_stop" => {
      if let Some(engine) = app.engine.get() {
        engine.drop_ahead().await;
      }
      Ok(Value::Null)
    }

    // ---- what stays on disk between sessions
    "cache_list" => out(app.engine().await?.kept().await?),
    "cache_remove" => {
      let a: ForgetArgs = arg(a)?;
      app.engine().await?.forget(Some(&a.ids)).await?;
      Ok(Value::Null)
    }
    "cache_clear" => {
      app.engine().await?.forget(None).await?;
      Ok(Value::Null)
    }
    "stream_status" => match app.engine.get() {
      Some(engine) => out(engine.status().await?),
      None => Ok(Value::Null),
    },

    // ---- subtitles
    "subtitles_list" => subtitles_list(app, arg(a)?).await,
    "subtitle_vtt" => {
      let a: UrlArgs = arg(a)?;
      out(fetch_any_vtt(app, &a.url).await?)
    }
    "subtitle_sync" => {
      use popcorntime_stream::subsync::{Span, sync};
      let a: SyncArgs = arg(a)?;
      let spans: Vec<Span> = a
        .cues
        .iter()
        .map(|c| Span {
          start: c.start,
          end: c.end,
        })
        .collect();
      let fit = sync(&a.url, &spans, &a.starts).await?;
      let shift = fit.shift();
      tracing::info!(offset = fit.offset, confidence = fit.confidence, applied = ?shift, "subtitle sync");
      Ok(json!({ "offset": fit.offset, "confidence": fit.confidence, "shift": shift }))
    }
    "subtitle_translate_start" => {
      let a: TranslateArgs = arg(a)?;
      let exe = popcorntime_stream::translate::install_helper(&app.tools_dir)?;
      let vtt = fetch_any_vtt(app, &a.url).await?;
      let job = TranslationJob::start(exe, &vtt, a.start_at.unwrap_or(0.0).max(0.0));
      let id = app
        .translation_ids
        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
      if let Some((_, old)) = app.translation.lock().unwrap().replace((id, job)) {
        old.cancel();
      }
      Ok(json!(id))
    }
    "subtitle_translate_progress" => {
      let a: JobArgs = arg(a)?;
      let guard = app.translation.lock().unwrap();
      match &*guard {
        Some((id, job)) if *id == a.job_id => out(job.progress()),
        _ => Ok(Value::Null),
      }
    }
    "subtitle_translate_cancel" => {
      if let Some((_, job)) = app.translation.lock().unwrap().take() {
        job.cancel();
      }
      Ok(Value::Null)
    }
    "opensubtitles_status" => out(app.opensubs.status().await),
    "opensubtitles_save" => {
      let c: Credentials = arg(a)?;
      out(app.opensubs.save(c).await?)
    }
    "opensubtitles_clear" => {
      app.opensubs.clear().await?;
      Ok(Value::Null)
    }

    // ---- trailer
    "trailer_url" => {
      let a: TrailerArgs = arg(a)?;
      anyhow::ensure!(
        popcorntime_stream::trailer::valid_youtube_id(&a.youtube_id),
        "invalid YouTube id"
      );
      let port = app
        .trailer_port
        .get_or_try_init(popcorntime_stream::trailer::serve)
        .await?;
      out(format!("http://127.0.0.1:{port}/trailer/{}", a.youtube_id))
    }

    other => anyhow::bail!("unknown command: {other}"),
  }
}

/// Commands whose arguments may carry a secret: never logged.
fn quiet(cmd: &str) -> bool {
  matches!(
    cmd,
    "stream_status" | "stream_prefetch_status" | "subtitle_translate_progress" | "ping"
  )
}

async fn rpc(
  State(app): State<Arc<App>>,
  Path(cmd): Path<String>,
  headers: HeaderMap,
  body: Bytes,
) -> Response {
  if headers.get("x-pt-token").and_then(|v| v.to_str().ok()) != Some(app.token.as_str()) {
    return (StatusCode::FORBIDDEN, "forbidden").into_response();
  }
  let args: Value = if body.is_empty() {
    json!({})
  } else {
    match serde_json::from_slice(&body) {
      Ok(v) => v,
      Err(e) => {
        return (
          StatusCode::BAD_REQUEST,
          axum::Json(json!({ "error": format!("bad json: {e}") })),
        )
          .into_response();
      }
    }
  };
  let t0 = Instant::now();
  let res = dispatch(&app, &cmd, args).await;
  let ms = t0.elapsed().as_millis() as u64;
  match res {
    Ok(v) => {
      if !quiet(&cmd) {
        tracing::info!(cmd, ms, "rpc ok");
      }
      axum::Json(v).into_response()
    }
    Err(e) => {
      tracing::error!(cmd, ms, "rpc failed: {e:#}");
      (
        StatusCode::INTERNAL_SERVER_ERROR,
        axum::Json(json!({ "error": format!("{e:#}") })),
      )
        .into_response()
    }
  }
}

fn random_token() -> String {
  use std::hash::{BuildHasher, Hasher};
  let mut s = String::new();
  for i in 0..2u8 {
    let mut h = std::collections::hash_map::RandomState::new().build_hasher();
    h.write_u8(i);
    h.write_u128(
      std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or_default(),
    );
    s.push_str(&format!("{:016x}", h.finish()));
  }
  s
}

fn init_logs(dir: Option<&PathBuf>) -> Option<tracing_appender::non_blocking::WorkerGuard> {
  use tracing_subscriber::{EnvFilter, fmt, layer::SubscriberExt, util::SubscriberInitExt};
  let filter = || EnvFilter::try_from_env("LOG_LEVEL").unwrap_or_else(|_| EnvFilter::new("info"));
  match dir {
    Some(dir) => {
      let _ = std::fs::create_dir_all(dir);
      let appender = tracing_appender::rolling::RollingFileAppender::builder()
        .rotation(tracing_appender::rolling::Rotation::DAILY)
        .max_log_files(14)
        .filename_prefix("motor")
        .filename_suffix("log")
        .build(dir)
        .ok()?;
      let (writer, guard) = tracing_appender::non_blocking(appender);
      tracing_subscriber::registry()
        .with(filter())
        .with(
          fmt::layer()
            .with_ansi(false)
            .with_target(false)
            .with_writer(writer),
        )
        .init();
      Some(guard)
    }
    None => {
      tracing_subscriber::registry()
        .with(filter())
        .with(fmt::layer().with_target(false).with_writer(std::io::stderr))
        .init();
      None
    }
  }
}

async fn shutdown(app: &App) {
  if let Some(engine) = app.engine.get() {
    // the files stay: the app decides what to delete, the next time it runs
    let _ = tokio::time::timeout(Duration::from_secs(5), async {
      engine.drop_ahead().await;
      engine.stop(true).await
    })
    .await;
  }
  let _ = std::fs::remove_dir_all(&app.dir);
}

fn flag(name: &str) -> Option<PathBuf> {
  let mut args = std::env::args().skip(1);
  while let Some(a) = args.next() {
    if a == name {
      return args.next().map(PathBuf::from);
    }
  }
  None
}

#[tokio::main]
async fn main() -> Result<()> {
  let cache = flag("--cache").context("usage: popcorntime-engine --cache <dir> [--logs <dir>]")?;
  let _log_guard = init_logs(flag("--logs").as_ref());
  let dir = cache.join("stream");
  let _ = std::fs::remove_dir_all(&dir);
  // PT_NO_KEYCHAIN=1 (tests): credentials stay in memory, no Keychain prompt
  let store: Box<dyn SecretStore> = if std::env::var_os("PT_NO_KEYCHAIN").is_some() {
    Box::<MemoryStore>::default()
  } else {
    match KeychainStore::new() {
      Ok(k) => Box::new(k),
      Err(e) => {
        tracing::warn!("keychain unavailable, OpenSubtitles credentials kept in memory: {e:#}");
        Box::<MemoryStore>::default()
      }
    }
  };
  let app = Arc::new(App {
    token: random_token(),
    dir,
    kept: cache.join("kept"),
    tools_dir: cache.join("bin"),
    engine: OnceCell::new(),
    trailer_port: OnceCell::new(),
    opensubs: OpenSubtitles::new(store),
    translation: Mutex::new(None),
    translation_ids: std::sync::atomic::AtomicU64::new(1),
  });
  let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
    .await
    .context("could not open the local door")?;
  let port = listener.local_addr()?.port();
  let router = Router::new()
    .route("/rpc/{cmd}", post(rpc))
    .with_state(app.clone());
  tracing::info!(port, "engine ready");
  println!("READY {port} {}", app.token);

  // leave with the app: a parent that went away means nobody is watching
  let parent = std::os::unix::process::parent_id();
  let orphaned = async move {
    loop {
      tokio::time::sleep(Duration::from_secs(2)).await;
      if std::os::unix::process::parent_id() != parent {
        break;
      }
    }
  };
  let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
  let stop = async move {
    tokio::select! {
      _ = orphaned => tracing::info!("the app is gone: leaving"),
      _ = term.recv() => tracing::info!("asked to stop"),
      _ = tokio::signal::ctrl_c() => tracing::info!("interrupted"),
    }
  };
  // no graceful wait: a call still looking for peers must not hold the exit
  tokio::select! {
    r = axum::serve(listener, router) => {
      if let Err(e) = r {
        tracing::error!("the local door closed: {e:#}");
      }
    }
    _ = stop => {}
  }
  shutdown(&app).await;
  std::process::exit(0);
}

#[cfg(test)]
mod tests {
  use super::*;

  fn t(id: &str, lang: &str) -> SubtitleTrack {
    SubtitleTrack {
      id: id.into(),
      lang: lang.into(),
      label: id.into(),
      url: format!("https://x/{id}"),
    }
  }

  #[test]
  fn merges_sources_by_language_keeping_order() {
    let addon = vec![t("a-pob", "pob"), t("a-eng", "eng")];
    let ys = vec![t("y-por", "por"), t("y-pob", "pob"), t("y-eng", "eng")];
    let ids: Vec<_> = merge_by_language(addon, ys)
      .into_iter()
      .map(|t| t.id)
      .collect();
    assert_eq!(ids, ["y-por", "a-pob", "y-pob", "a-eng", "y-eng"]);
  }

  #[test]
  fn tokens_differ_between_runs() {
    assert_ne!(random_token(), random_token());
    assert_eq!(random_token().len(), 32);
  }
}
