//! libtorrent backend: runs `ltstream.py` (embedded) with Homebrew's Python
//! and drives it over HTTP on 127.0.0.1. Chosen over librqbit when available:
//! on Bruno's line it measured a 6.65 MB/s median against ~1 MB/s.
use anyhow::{Context, Result};
use serde::Deserialize;
use std::{path::Path, process::Stdio, time::Duration};
use tokio::{
  io::{AsyncBufReadExt, BufReader},
  process::{Child, Command},
  sync::Mutex,
};

const SCRIPT: &str = include_str!("ltstream.py");
const PYTHONS: &[&str] = &["/opt/homebrew/bin/python3", "/usr/local/bin/python3"];
/// The helper waits up to 4 min for metadata; a little more here.
const ADD_TIMEOUT: Duration = Duration::from_secs(250);

pub struct LtHelper {
  _child: Mutex<Child>,
  port: u16,
  http: reqwest::Client,
}

#[derive(Debug, Deserialize)]
struct Added {
  id: String,
  files: Vec<(String, u64)>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct LtStatus {
  pub state: String,
  pub download_rate: f64,
  pub peers: u32,
  pub progress_bytes: f64,
  pub total_bytes: f64,
}

#[derive(Debug, Deserialize)]
struct ErrorBody {
  error: String,
}

/// `READY 51234` → 51234
pub fn parse_ready(line: &str) -> Option<u16> {
  line.trim().strip_prefix("READY ")?.trim().parse().ok()
}

impl LtHelper {
  /// Start the helper; fails when Python or the libtorrent module is missing.
  pub async fn spawn(save: &Path) -> Result<Self> {
    let python = PYTHONS
      .iter()
      .find(|p| Path::new(p).exists())
      .context("Homebrew Python not found (brew install libtorrent-rasterbar)")?;
    tokio::fs::create_dir_all(save).await.ok();
    let mut child = Command::new(python)
      .arg("-W")
      .arg("ignore")
      .arg("-c")
      .arg(SCRIPT)
      .arg(save)
      .stdin(Stdio::null())
      .stdout(Stdio::piped())
      .stderr(Stdio::null())
      .kill_on_drop(true)
      .spawn()
      .context("failed to start the libtorrent helper")?;
    let stdout = child.stdout.take().context("no helper stdout")?;
    let mut line = String::new();
    tokio::time::timeout(
      Duration::from_secs(20),
      BufReader::new(stdout).read_line(&mut line),
    )
    .await
    .context("the libtorrent helper did not start in 20 s")??;
    let port = parse_ready(&line).context("libtorrent is not installed for Homebrew's Python")?;
    tracing::info!(port, "libtorrent helper ready");
    Ok(Self {
      _child: Mutex::new(child),
      port,
      http: reqwest::Client::builder()
        .no_proxy()
        .build()
        .context("helper http client")?,
    })
  }

  fn url(&self, path: &str) -> String {
    format!("http://127.0.0.1:{}{path}", self.port)
  }

  pub fn stream_url(&self, id: &str, idx: u32, name: &str) -> String {
    let n: String = url::form_urlencoded::byte_serialize(name.as_bytes()).collect();
    self.url(&format!("/stream/{id}/{idx}/{n}"))
  }

  async fn post<T: for<'de> Deserialize<'de>>(
    &self,
    path: &str,
    body: serde_json::Value,
    timeout: Duration,
  ) -> Result<T> {
    let r = self
      .http
      .post(self.url(path))
      .json(&body)
      .timeout(timeout)
      .send()
      .await
      .with_context(|| format!("libtorrent helper {path}"))?;
    let ok = r.status().is_success();
    let text = r.text().await?;
    if !ok {
      let msg = serde_json::from_str::<ErrorBody>(&text)
        .map(|e| e.error)
        .unwrap_or(text);
      anyhow::bail!("{msg}");
    }
    serde_json::from_str(&text).with_context(|| format!("libtorrent helper {path} json"))
  }

  /// Add a magnet and wait for its metadata: (info-hash, files).
  pub async fn add(&self, magnet: &str) -> Result<(String, Vec<(String, u64)>)> {
    let a: Added = self
      .post("/add", serde_json::json!({ "magnet": magnet }), ADD_TIMEOUT)
      .await
      .context("could not read torrent metadata (no peers?)")?;
    Ok((a.id, a.files))
  }

  /// Download only file `idx`.
  pub async fn select(&self, id: &str, idx: u32) -> Result<()> {
    let _: serde_json::Value = self
      .post(
        "/select",
        serde_json::json!({ "id": id, "idx": idx }),
        Duration::from_secs(10),
      )
      .await?;
    Ok(())
  }

  pub async fn remove(&self, id: &str) -> Result<()> {
    let _: serde_json::Value = self
      .post(
        "/remove",
        serde_json::json!({ "id": id }),
        Duration::from_secs(15),
      )
      .await?;
    Ok(())
  }

  pub async fn list(&self) -> Result<Vec<String>> {
    #[derive(Deserialize)]
    struct Ids {
      ids: Vec<String>,
    }
    let r: Ids = self
      .http
      .get(self.url("/list"))
      .timeout(Duration::from_secs(5))
      .send()
      .await?
      .json()
      .await?;
    Ok(r.ids)
  }

  pub async fn status(&self, id: &str) -> Result<Option<LtStatus>> {
    let r = self
      .http
      .get(self.url(&format!("/status/{id}")))
      .timeout(Duration::from_secs(5))
      .send()
      .await?;
    if r.status() == reqwest::StatusCode::NOT_FOUND {
      return Ok(None);
    }
    Ok(Some(r.error_for_status()?.json().await?))
  }
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn helper_serves_exact_byte_ranges() {
    // a buffered file object read past the piece end (not downloaded yet:
    // zeros) and served those zeros later — corrupt video and audio while
    // downloading. Reads must be exact, positioned and unbuffered.
    assert!(SCRIPT.contains("os.pread(fd, stop - pos, pos)"));
    assert!(!SCRIPT.contains("f.read("));
  }

  #[test]
  fn reads_the_ready_line() {
    assert_eq!(parse_ready("READY 51234\n"), Some(51234));
    assert_eq!(parse_ready("Traceback (most recent call last):"), None);
    assert_eq!(parse_ready(""), None);
  }

  #[test]
  fn helper_script_is_embedded() {
    assert!(SCRIPT.contains("enable_outgoing_utp"));
    assert!(SCRIPT.contains("READY"));
  }
}
