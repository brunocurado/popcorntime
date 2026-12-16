//! Extra torrent sources keyed by IMDb id, merged next to the YTS list.
//!
//! - **Torrentio** (`torrentio.strem.fun`): a Stremio addon that aggregates
//!   many indexers (RARBG archive, 1337x, TPB, Rutracker, TorrentGalaxy…).
//! - **The Pirate Bay** via `apibay.org`, its public JSON API.
//! - **KickassTorrents** (`kickasstorrents.to`): HTML search + detail pages.
//!
//! Each source fails independently: one being down never hides the other.

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::time::Duration;

pub const TORRENTIO_BASE_URL: &str = "https://torrentio.strem.fun";
pub const APIBAY_BASE_URL: &str = "https://apibay.org";
/// Upper bound per source so the dialog stays readable.
pub const MAX_PER_SOURCE: usize = 25;

/// One torrent from a non-YTS source, normalised for the UI.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, specta::Type)]
pub struct ExtraTorrent {
  /// Where it came from, e.g. `Torrentio · 1337x` or `The Pirate Bay`.
  pub source: String,
  /// Release name as published.
  pub title: String,
  /// 40-char hex info-hash, lowercase.
  pub hash: String,
  /// Quality label (`4k`, `1080p`…), empty when unknown.
  pub quality: String,
  pub seeds: u32,
  /// Human-readable size (`1.85 GB`), empty when unknown.
  pub size: String,
  /// File inside a multi-file torrent (season packs), when the source says.
  pub file_idx: Option<u32>,
  /// Exact file name inside the torrent, when the source says.
  pub file_name: Option<String>,
}

fn http_client() -> Result<reqwest::Client> {
  reqwest::ClientBuilder::new()
    // Both endpoints sit behind Cloudflare and reject unknown agents.
    .user_agent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15")
    .timeout(Duration::from_secs(12))
    .build()
    .context("failed to build sources http client")
}

fn valid_hash(h: &str) -> bool {
  h.len() == 40 && h.chars().all(|c| c.is_ascii_hexdigit()) && h.chars().any(|c| c != '0')
}

/// `tt0133093` → `tt0133093`; `0133093` → `tt0133093`. Rejects anything else.
pub fn normalize_imdb(imdb: &str) -> Result<String> {
  let digits = imdb.trim().trim_start_matches("tt");
  anyhow::ensure!(
    !digits.is_empty() && digits.len() <= 10 && digits.chars().all(|c| c.is_ascii_digit()),
    "invalid IMDb id: {imdb}"
  );
  Ok(format!("tt{digits}"))
}

pub fn human_size(bytes: u64) -> String {
  const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
  let mut v = bytes as f64;
  let mut i = 0;
  while v >= 1024.0 && i < UNITS.len() - 1 {
    v /= 1024.0;
    i += 1;
  }
  if i == 0 {
    format!("{bytes} B")
  } else {
    format!("{v:.2} {}", UNITS[i])
  }
}

// ---------- Torrentio ----------

#[derive(Deserialize)]
struct TorrentioResponse {
  #[serde(default)]
  streams: Vec<TorrentioStream>,
}

#[derive(Deserialize)]
struct TorrentioStream {
  #[serde(default)]
  name: String,
  #[serde(default)]
  title: String,
  #[serde(rename = "infoHash", default)]
  info_hash: String,
  #[serde(rename = "fileIdx", default)]
  file_idx: Option<u32>,
  #[serde(rename = "behaviorHints", default)]
  hints: Option<TorrentioHints>,
}

#[derive(Deserialize, Default)]
struct TorrentioHints {
  #[serde(default)]
  filename: Option<String>,
}

/// Parse a Torrentio stream. `name` is `Torrentio\n<quality…>`; `title` is
/// `<release>\n👤 <seeds> 💾 <size> ⚙️ <provider>[\n…]`.
fn parse_torrentio(s: &TorrentioStream) -> Option<ExtraTorrent> {
  let hash = s.info_hash.to_ascii_lowercase();
  if !valid_hash(&hash) {
    return None;
  }
  let quality = s
    .name
    .lines()
    .nth(1)
    .and_then(|l| l.split_whitespace().next())
    .unwrap_or("")
    .to_string();
  let mut lines = s.title.lines();
  let title = lines.next().unwrap_or("").trim().to_string();
  let meta = s
    .title
    .lines()
    .find(|l| l.contains('👤') || l.contains('💾') || l.contains('⚙'))
    .unwrap_or("");
  let after = |marker: &str| -> Option<&str> { meta.split(marker).nth(1).map(str::trim) };
  let seeds = after("👤")
    .and_then(|r| r.split_whitespace().next())
    .and_then(|n| n.parse().ok())
    .unwrap_or(0);
  let size = after("💾")
    .map(|r| r.split_whitespace().take(2).collect::<Vec<_>>().join(" "))
    .unwrap_or_default();
  let provider = after("⚙️")
    .or_else(|| after("⚙"))
    .map(|r| r.trim_start_matches('\u{fe0f}').trim().to_string())
    .unwrap_or_default();
  let source = if provider.is_empty() {
    "Torrentio".to_string()
  } else {
    format!("Torrentio · {provider}")
  };
  let file_name = s
    .hints
    .as_ref()
    .and_then(|h| h.filename.clone())
    .filter(|f| !f.is_empty());
  Some(ExtraTorrent {
    source,
    title,
    hash,
    quality,
    seeds,
    size,
    file_idx: s.file_idx,
    file_name,
  })
}

pub async fn torrentio_movie(imdb: &str) -> Result<Vec<ExtraTorrent>> {
  let imdb = normalize_imdb(imdb)?;
  torrentio_streams(format!("{TORRENTIO_BASE_URL}/stream/movie/{imdb}.json")).await
}

/// Streams for one episode (`tt…:season:episode`); packs carry `file_idx`.
pub async fn torrentio_episode(imdb: &str, season: u32, episode: u32) -> Result<Vec<ExtraTorrent>> {
  let imdb = normalize_imdb(imdb)?;
  torrentio_streams(format!(
    "{TORRENTIO_BASE_URL}/stream/series/{imdb}:{season}:{episode}.json"
  ))
  .await
}

async fn torrentio_streams(url: String) -> Result<Vec<ExtraTorrent>> {
  let res: TorrentioResponse = http_client()?
    .get(&url)
    .send()
    .await
    .with_context(|| format!("torrentio request failed: {url}"))?
    .error_for_status()?
    .json()
    .await
    .context("torrentio payload")?;
  let mut out: Vec<_> = res.streams.iter().filter_map(parse_torrentio).collect();
  out.sort_by_key(|t| std::cmp::Reverse(t.seeds));
  out.truncate(MAX_PER_SOURCE);
  Ok(out)
}

// ---------- The Pirate Bay (apibay) ----------

#[derive(Deserialize)]
struct ApibayItem {
  #[serde(default)]
  name: String,
  #[serde(default)]
  info_hash: String,
  #[serde(default)]
  seeders: String,
  #[serde(default)]
  size: String,
}

fn guess_quality(title: &str) -> String {
  let t = title.to_ascii_lowercase();
  for (needle, label) in [
    ("2160p", "4k"),
    ("4k", "4k"),
    ("1080p", "1080p"),
    ("720p", "720p"),
    ("480p", "480p"),
  ] {
    if t.contains(needle) {
      return label.to_string();
    }
  }
  String::new()
}

fn parse_apibay(i: &ApibayItem) -> Option<ExtraTorrent> {
  let hash = i.info_hash.to_ascii_lowercase();
  if !valid_hash(&hash) {
    return None; // "No results returned" row carries an all-zero hash
  }
  let size = i.size.parse::<u64>().map(human_size).unwrap_or_default();
  Some(ExtraTorrent {
    source: "The Pirate Bay".to_string(),
    quality: guess_quality(&i.name),
    title: i.name.clone(),
    hash,
    seeds: i.seeders.parse().unwrap_or(0),
    size,
    file_idx: None,
    file_name: None,
  })
}

pub async fn apibay_movie(imdb: &str) -> Result<Vec<ExtraTorrent>> {
  let imdb = normalize_imdb(imdb)?;
  // without `cat` apibay now answers IMDb ids with "No results returned"
  let url = format!("{APIBAY_BASE_URL}/q.php?q={imdb}&cat=0");
  let items: Vec<ApibayItem> = http_client()?
    .get(&url)
    .send()
    .await
    .with_context(|| format!("apibay request failed: {url}"))?
    .error_for_status()?
    .json()
    .await
    .context("apibay payload")?;
  let mut out: Vec<_> = items.iter().filter_map(parse_apibay).collect();
  out.sort_by_key(|t| std::cmp::Reverse(t.seeds));
  out.truncate(MAX_PER_SOURCE);
  Ok(out)
}

// ---------- KickassTorrents (HTML) ----------

pub const KAT_BASE_URL: &str = "https://kickasstorrents.to";
/// Detail pages fetched per search (each one is a request for the magnet).
const KAT_DETAILS: usize = 8;

#[derive(Debug, Clone, PartialEq)]
struct KatRow {
  title: String,
  href: String,
  size: String,
  seeds: u32,
}

fn strip_tags(s: &str) -> String {
  let mut out = String::new();
  let mut in_tag = false;
  for c in s.chars() {
    match c {
      '<' => in_tag = true,
      '>' => in_tag = false,
      _ if !in_tag => out.push(c),
      _ => {}
    }
  }
  let out = out
    .replace("&amp;", "&")
    .replace("&quot;", "\"")
    .replace("&#039;", "'")
    .replace("&lt;", "<")
    .replace("&gt;", ">");
  out.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn between<'a>(s: &'a str, start: &str, end: &str) -> Option<&'a str> {
  let i = s.find(start)? + start.len();
  let j = s[i..].find(end)? + i;
  Some(&s[i..j])
}

/// Parse a KAT search results page into rows.
fn parse_kat_search(html: &str) -> Vec<KatRow> {
  let mut rows = Vec::new();
  for chunk in html.split("<tr class=\"").skip(1) {
    if !(chunk.starts_with("odd") || chunk.starts_with("even")) {
      continue;
    }
    let row = chunk.split("</tr>").next().unwrap_or(chunk);
    let Some(link_start) = row.find("class=\"cellMainLink\"") else {
      continue;
    };
    // href is the attribute right before class="cellMainLink"
    let before = &row[..link_start];
    let Some(href) = before
      .rsplit("href=\"")
      .next()
      .and_then(|r| r.split('"').next())
    else {
      continue;
    };
    let title = between(&row[link_start..], ">", "</a>")
      .map(strip_tags)
      .unwrap_or_default();
    let size = between(row, "<td class=\"nobr center\">", "</td>")
      .map(strip_tags)
      .unwrap_or_default();
    let seeds = between(row, "<td class=\"green center\">", "</td>")
      .map(strip_tags)
      .and_then(|s| s.parse().ok())
      .unwrap_or(0);
    if title.is_empty() || !href.starts_with('/') {
      continue;
    }
    rows.push(KatRow {
      title,
      href: href.to_string(),
      size,
      seeds,
    });
  }
  rows
}

fn parse_kat_magnet_hash(html: &str) -> Option<String> {
  let i = html.find("magnet:?xt=urn:btih:")? + "magnet:?xt=urn:btih:".len();
  let hash: String = html[i..]
    .chars()
    .take_while(|c| c.is_ascii_alphanumeric())
    .collect();
  let hash = hash.to_ascii_lowercase();
  valid_hash(&hash).then_some(hash)
}

/// Search KAT and resolve the best-seeded results to magnet hashes.
pub async fn kat_search(query: &str) -> Result<Vec<ExtraTorrent>> {
  let q = query.trim();
  anyhow::ensure!(!q.is_empty(), "empty KAT query");
  let client = http_client()?;
  let encoded: String = url::form_urlencoded::byte_serialize(q.as_bytes()).collect();
  let url = format!("{KAT_BASE_URL}/usearch/{}/", encoded.replace('+', "%20"));
  let html = client
    .get(&url)
    .send()
    .await
    .with_context(|| format!("kat request failed: {url}"))?
    .error_for_status()?
    .text()
    .await?;
  let mut rows = parse_kat_search(&html);
  rows.sort_by_key(|r| std::cmp::Reverse(r.seeds));
  rows.truncate(KAT_DETAILS);
  let fetches = rows.into_iter().map(|row| {
    let client = client.clone();
    async move {
      let page = client
        .get(format!("{KAT_BASE_URL}{}", row.href))
        .send()
        .await
        .ok()?
        .text()
        .await
        .ok()?;
      let hash = parse_kat_magnet_hash(&page)?;
      Some(ExtraTorrent {
        source: "KickassTorrents".to_string(),
        quality: guess_quality(&row.title),
        title: row.title,
        hash,
        seeds: row.seeds,
        size: row.size,
        file_idx: None,
        file_name: None,
      })
    }
  });
  Ok(
    futures_util::future::join_all(fetches)
      .await
      .into_iter()
      .flatten()
      .collect(),
  )
}

// ---------------------------------------------------------------- Knaben
/// Knaben: one API over many trackers (The Pirate Bay proxy, 1337x, …).
pub const KNABEN_API_URL: &str = "https://api.knaben.org/v1";

#[derive(Debug, Deserialize)]
struct KnabenResponse {
  #[serde(default)]
  hits: Vec<KnabenHit>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct KnabenHit {
  #[serde(default)]
  title: String,
  hash: Option<String>,
  bytes: Option<u64>,
  seeders: Option<u32>,
  live_seeders: Option<u32>,
  tracker: Option<String>,
}

fn parse_knaben(json: &str) -> Result<Vec<ExtraTorrent>> {
  let r: KnabenResponse = serde_json::from_str(json).context("knaben json")?;
  Ok(
    r.hits
      .into_iter()
      .filter_map(|h| {
        let hash = h.hash?.to_ascii_lowercase();
        if !valid_hash(&hash) || h.title.trim().is_empty() {
          return None;
        }
        Some(ExtraTorrent {
          source: match h.tracker.as_deref().map(str::trim) {
            Some(t) if !t.is_empty() => format!("Knaben · {t}"),
            _ => "Knaben".to_string(),
          },
          quality: guess_quality(&h.title),
          seeds: h.live_seeders.unwrap_or(0).max(h.seeders.unwrap_or(0)),
          size: h.bytes.map(human_size).unwrap_or_default(),
          title: h.title,
          hash,
          file_idx: None,
          file_name: None,
        })
      })
      .collect(),
  )
}

pub async fn knaben_search(query: &str) -> Result<Vec<ExtraTorrent>> {
  let q = query.trim();
  anyhow::ensure!(!q.is_empty(), "empty Knaben query");
  let body = serde_json::json!({
    "search_type": "100%",
    "search_field": "title",
    "query": q,
    "order_by": "seeders",
    "order_direction": "desc",
    "size": 50,
    "hide_unsafe": true,
    "hide_xxx": true,
  });
  let text = http_client()?
    .post(KNABEN_API_URL)
    .json(&body)
    .send()
    .await
    .context("knaben request failed")?
    .error_for_status()?
    .text()
    .await?;
  parse_knaben(&text)
}

// --------------------------------------------------------------- Torrentz
/// Torrentz (torrentz.cc, a 2020s successor of the old site): RSS per search.
pub const TORRENTZ_BASE_URL: &str = "https://torrentz.cc";

fn xml_unescape(s: &str) -> String {
  s.replace("&lt;", "<")
    .replace("&gt;", ">")
    .replace("&quot;", "\"")
    .replace("&#39;", "'")
    .replace("&apos;", "'")
    .replace("&amp;", "&")
}

fn parse_torrentz_rss(xml: &str) -> Vec<ExtraTorrent> {
  xml
    .split("<item>")
    .skip(1)
    .filter_map(|item| {
      let title = xml_unescape(between(item, "<title>", "</title>")?.trim());
      let desc = between(item, "<description>", "</description>")?;
      // "Size: 5.27 GB Seeds: 176 Peers: 130 Hash: 7b77…"
      let size = between(desc, "Size: ", " Seeds:")?.trim().to_string();
      let seeds = between(desc, "Seeds: ", " Peers:")?.trim().parse().ok()?;
      let hash = desc
        .split("Hash: ")
        .nth(1)?
        .trim()
        .get(..40)?
        .to_ascii_lowercase();
      if !valid_hash(&hash) || title.is_empty() {
        return None;
      }
      Some(ExtraTorrent {
        source: "Torrentz".to_string(),
        quality: guess_quality(&title),
        title,
        hash,
        seeds,
        size,
        file_idx: None,
        file_name: None,
      })
    })
    .collect()
}

pub async fn torrentz_search(query: &str) -> Result<Vec<ExtraTorrent>> {
  let q = query.trim();
  anyhow::ensure!(!q.is_empty(), "empty Torrentz query");
  let encoded: String = url::form_urlencoded::byte_serialize(q.as_bytes()).collect();
  let url = format!("{TORRENTZ_BASE_URL}/feed?q={encoded}");
  let xml = http_client()?
    .get(&url)
    .send()
    .await
    .with_context(|| format!("torrentz request failed: {url}"))?
    .error_for_status()?
    .text()
    .await?;
  Ok(parse_torrentz_rss(&xml))
}

// ------------------------------------------------------- text-search filter
fn normalise_name(s: &str) -> String {
  let spaced: String = s
    .chars()
    .map(|c| if matches!(c, '.' | '_' | '+') { ' ' } else { c })
    .collect();
  spaced
    .split_whitespace()
    .collect::<Vec<_>>()
    .join(" ")
    .to_lowercase()
}

/// Text searches (Knaben, Torrentz, KAT) also return look-alikes: "Beyond
/// Westworld", "The Bad Guys Breaking In". Keep a release only when its name
/// starts with the title — after any site prefix such as "[EZTV] " or
/// "www.UIndex.org - ".
pub fn release_matches(release: &str, title: &str) -> bool {
  let (r, t) = (normalise_name(release), normalise_name(title));
  if t.is_empty() {
    return false;
  }
  let mut from = 0;
  while let Some(pos) = r[from..].find(&t) {
    let at = from + pos;
    let before = r[..at].trim_end();
    let after = r[at + t.len()..].chars().next();
    let ends_word = after.is_none_or(|c| !c.is_alphanumeric());
    let starts_clean = before.is_empty() || before.ends_with(['-', ']', ')', '|', ':', '】', '}']);
    if ends_word && starts_clean {
      return true;
    }
    from = at + t.len();
  }
  false
}

/// Same `SxxEyy` and the same show.
pub fn is_episode_release(release: &str, show: &str, season: u32, episode: u32) -> bool {
  let tag = episode_tag(season, episode);
  release
    .to_ascii_uppercase()
    .replace([' ', '.'], "")
    .contains(&tag)
    && release_matches(release, show)
}

/// Same title and, when known, the same year.
pub fn is_movie_release(release: &str, title: &str, year: Option<u32>) -> bool {
  release_matches(release, title) && year.is_none_or(|y| release.contains(&y.to_string()))
}

/// `S01E02` tag used to keep only matching KAT episode results.
pub fn episode_tag(season: u32, episode: u32) -> String {
  format!("S{season:02}E{episode:02}")
}

/// Once at least one source has brought torrents, the slow ones get this long
/// (from the start) before the answer goes out without them. A source having a
/// bad day used to hold Play for its whole 12 s timeout.
pub const SOFT_DEADLINE: Duration = Duration::from_millis(2500);

/// A patient ask: the first answer was thin (a handful of seeds), so this
/// time the slow sources are worth waiting for. Seen on 16-Dec-2026: Torrentio
/// took a little over 2.5 s on a cold start, the answer went out with three
/// 3-6 seed torrents and the 60-seed one arrived only three minutes later.
pub const PATIENT_DEADLINE: Duration = Duration::from_secs(8);

fn deadline(patient: bool) -> Duration {
  if patient {
    PATIENT_DEADLINE
  } else {
    SOFT_DEADLINE
  }
}

type SourceFuture<'a> =
  std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<ExtraTorrent>>> + Send + 'a>>;

/// Run the sources together. Returns when all answered, or at `soft` when
/// something playable is already in; with nothing in hand it keeps waiting.
pub async fn gather_with<'a>(
  tasks: Vec<(&'static str, SourceFuture<'a>)>,
  soft: Duration,
) -> Vec<(&'static str, Result<Vec<ExtraTorrent>>)> {
  use futures_util::stream::{FuturesUnordered, StreamExt};
  let started = tokio::time::Instant::now();
  let mut pending: FuturesUnordered<_> = tasks
    .into_iter()
    .map(|(name, f)| async move { (name, f.await) })
    .collect();
  let mut done = Vec::new();
  let mut have = false;
  while !pending.is_empty() {
    let next = if have {
      let left = soft.saturating_sub(started.elapsed());
      match tokio::time::timeout(left, pending.next()).await {
        Ok(n) => n,
        Err(_) => {
          tracing::info!(
            waiting = pending.len(),
            "sources: answering without the slow ones"
          );
          break;
        }
      }
    } else {
      pending.next().await
    };
    let Some((name, r)) = next else { break };
    have |= matches!(&r, Ok(v) if !v.is_empty());
    done.push((name, r));
  }
  done
}

fn merge(results: Vec<(&str, Result<Vec<ExtraTorrent>>)>) -> Vec<ExtraTorrent> {
  let mut all = Vec::new();
  for (name, r) in results {
    match r {
      Ok(v) => all.extend(v),
      Err(e) => tracing::warn!("extra source {name} failed: {e:#}"),
    }
  }
  all.sort_by_key(|t| std::cmp::Reverse(t.seeds));
  let mut seen = std::collections::HashSet::new();
  all.retain(|t| seen.insert(t.hash.clone()));
  all
}

/// Query every extra source concurrently; a failing source is logged and
/// skipped. Duplicate hashes keep the entry with more seeds. `title`/`year`
/// feed the KAT text search (KAT has no IMDb lookup).
pub async fn extra_sources(
  imdb: &str,
  title: Option<&str>,
  year: Option<u32>,
  patient: bool,
) -> Result<Vec<ExtraTorrent>> {
  normalize_imdb(imdb)?;
  let kat_query = title.filter(|t| !t.trim().is_empty()).map(|t| match year {
    Some(y) => format!("{t} {y}"),
    None => t.to_string(),
  });
  let filtered = |r: Result<Vec<ExtraTorrent>>| {
    r.map(|mut v| {
      if let Some(t) = title {
        v.retain(|x| is_movie_release(&x.title, t, year));
      }
      v
    })
  };
  let q = kat_query.as_deref();
  let kat = async {
    match q {
      Some(q) => kat_search(q).await,
      None => Ok(Vec::new()),
    }
  };
  let knaben = async {
    match q {
      Some(q) => knaben_search(q).await,
      None => Ok(Vec::new()),
    }
  };
  let torrentz = async {
    match q {
      Some(q) => torrentz_search(q).await,
      None => Ok(Vec::new()),
    }
  };
  let found = gather_with(
    vec![
      ("torrentio", Box::pin(torrentio_movie(imdb))),
      ("apibay", Box::pin(apibay_movie(imdb))),
      ("kat", Box::pin(async { filtered(kat.await) })),
      ("knaben", Box::pin(async { filtered(knaben.await) })),
      ("torrentz", Box::pin(async { filtered(torrentz.await) })),
    ],
    deadline(patient),
  )
  .await;
  Ok(merge(found))
}

/// Torrents for one episode: Torrentio (with pack file hints) plus the text
/// searches (KAT, Knaben, Torrentz), kept only for the same show and `SxxEyy`.
pub async fn episode_sources(
  imdb: &str,
  show: &str,
  season: u32,
  episode: u32,
  patient: bool,
) -> Result<Vec<ExtraTorrent>> {
  normalize_imdb(imdb)?;
  let tag = episode_tag(season, episode);
  let query = format!("{show} {tag}");
  let has_show = !show.trim().is_empty();
  let keep = |r: Result<Vec<ExtraTorrent>>| {
    r.map(|mut v| {
      v.retain(|t| is_episode_release(&t.title, show, season, episode));
      v
    })
  };
  let kat = async {
    if has_show {
      kat_search(&query).await
    } else {
      Ok(Vec::new())
    }
  };
  let knaben = async {
    if has_show {
      knaben_search(&query).await
    } else {
      Ok(Vec::new())
    }
  };
  let torrentz = async {
    if has_show {
      torrentz_search(&query).await
    } else {
      Ok(Vec::new())
    }
  };
  let found = gather_with(
    vec![
      (
        "torrentio",
        Box::pin(torrentio_episode(imdb, season, episode)),
      ),
      ("kat", Box::pin(async { keep(kat.await) })),
      ("knaben", Box::pin(async { keep(knaben.await) })),
      ("torrentz", Box::pin(async { keep(torrentz.await) })),
    ],
    deadline(patient),
  )
  .await;
  Ok(merge(found))
}

#[cfg(test)]
mod tests {
  use super::*;

  fn one(hash_tail: &str) -> ExtraTorrent {
    ExtraTorrent {
      source: "t".into(),
      title: "t".into(),
      hash: format!("{:0>40}", hash_tail),
      quality: String::new(),
      seeds: 1,
      size: String::new(),
      file_idx: None,
      file_name: None,
    }
  }

  #[tokio::test]
  async fn a_slow_source_no_longer_holds_the_fast_ones() {
    let t0 = std::time::Instant::now();
    let got = gather_with(
      vec![
        ("fast", Box::pin(async { Ok(vec![one("a")]) })),
        (
          "slow",
          Box::pin(async {
            tokio::time::sleep(Duration::from_millis(1500)).await;
            Ok(vec![one("b")])
          }),
        ),
      ],
      Duration::from_millis(100),
    )
    .await;
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].0, "fast");
    assert!(
      t0.elapsed() < Duration::from_millis(900),
      "{:?}",
      t0.elapsed()
    );
  }

  #[tokio::test]
  async fn with_nothing_in_hand_it_waits_for_the_slow_source() {
    let got = gather_with(
      vec![
        ("empty", Box::pin(async { Ok(Vec::new()) })),
        ("failed", Box::pin(async { anyhow::bail!("down") })),
        (
          "slow",
          Box::pin(async {
            tokio::time::sleep(Duration::from_millis(300)).await;
            Ok(vec![one("b")])
          }),
        ),
      ],
      Duration::from_millis(50),
    )
    .await;
    assert_eq!(got.len(), 3);
    assert_eq!(merge(got).len(), 1);
  }

  #[tokio::test]
  async fn a_patient_ask_waits_for_the_slow_source() {
    let got = gather_with(
      vec![
        ("fast", Box::pin(async { Ok(vec![one("a")]) })),
        (
          "slow",
          Box::pin(async {
            tokio::time::sleep(Duration::from_millis(300)).await;
            Ok(vec![one("b")])
          }),
        ),
      ],
      deadline(true),
    )
    .await;
    assert_eq!(got.len(), 2);
    assert_eq!(merge(got).len(), 2);
    assert!(deadline(true) > deadline(false));
  }

  #[test]
  fn imdb_normalisation() {
    assert_eq!(normalize_imdb("tt0133093").unwrap(), "tt0133093");
    assert_eq!(normalize_imdb("0133093").unwrap(), "tt0133093");
    assert!(normalize_imdb("tt01a").is_err());
    assert!(normalize_imdb("").is_err());
  }

  #[test]
  fn parses_real_torrentio_stream() {
    let s = TorrentioStream {
      name: "Torrentio\n4k HDR".into(),
      title: "The.Matrix.1999.2160p.UHD.BluRay.x265-IAMABLE\n👤 124 💾 35.09 GB ⚙️ RARBG".into(),
      info_hash: "03DD34FEA0FF15A451C1723062A901AA3A0AD458".into(),
      file_idx: None,
      hints: None,
    };
    let t = parse_torrentio(&s).unwrap();
    assert_eq!(t.source, "Torrentio · RARBG");
    assert_eq!(t.quality, "4k");
    assert_eq!(t.seeds, 124);
    assert_eq!(t.size, "35.09 GB");
    assert_eq!(t.hash, "03dd34fea0ff15a451c1723062a901aa3a0ad458");
    assert_eq!(t.title, "The.Matrix.1999.2160p.UHD.BluRay.x265-IAMABLE");
  }

  #[test]
  fn parses_apibay_and_skips_empty_row() {
    let ok = ApibayItem {
      name: "The Matrix (1999) 1080p BrRip x264 - YIFY".into(),
      info_hash: "D7A46713EAEE18C746B3254B7D1492A50FD9D6CE".into(),
      seeders: "1075".into(),
      size: "1992277407".into(),
    };
    let t = parse_apibay(&ok).unwrap();
    assert_eq!(
      (t.seeds, t.quality.as_str(), t.size.as_str()),
      (1075, "1080p", "1.86 GB")
    );
    let none = ApibayItem {
      name: "No results returned".into(),
      info_hash: "0000000000000000000000000000000000000000".into(),
      seeders: "0".into(),
      size: "0".into(),
    };
    assert!(parse_apibay(&none).is_none());
  }

  #[test]
  fn torrentio_season_pack_keeps_file_hint() {
    let s = TorrentioStream {
      name: "Torrentio\n1080p".into(),
      title: "Breaking Bad S01 1080p\nBreaking.Bad.S01E02.1080p.mkv\n👤 40 💾 1.2 GB ⚙️ 1337x"
        .into(),
      info_hash: "a584351126afcf50d32be068f3c9a62550d41ecc".into(),
      file_idx: Some(2),
      hints: Some(TorrentioHints {
        filename: Some("Breaking.Bad.S01E02.1080p.mkv".into()),
      }),
    };
    let t = parse_torrentio(&s).unwrap();
    assert_eq!(t.file_idx, Some(2));
    assert_eq!(
      t.file_name.as_deref(),
      Some("Breaking.Bad.S01E02.1080p.mkv")
    );
    assert_eq!((t.seeds, t.size.as_str()), (40, "1.2 GB"));
  }

  const KAT_ROW: &str = r#"<table><tr class="odd" >
    <td><div class="torrentname">
      <a href="/insidious-1080p-t6766520.html" class="torType filmType"></a>
      <div class="markeredBlock torType filmType">
        <a href="/insidious-1080p-t6766520.html"
        class="cellMainLink">
          <strong class="red">Insidious</strong> - Out of the Further 2026 <strong class="red">1080p</strong> Blu-Ray HEVC</a>
      </div></div></td>
    <td class="nobr center">
        5.6 GB                </td>
    <td class="center">Johhnnoo</td>
    <td class="center" title="2<br/>days">2<br/>days</td>
    <td class="green center">
        191                </td>
    <td class="red lasttd center">51</td>
  </tr><tr class="even" ><td>no link here</td></tr></table>"#;

  #[test]
  fn parses_kat_search_rows() {
    let rows = parse_kat_search(KAT_ROW);
    assert_eq!(
      rows,
      vec![KatRow {
        title: "Insidious - Out of the Further 2026 1080p Blu-Ray HEVC".into(),
        href: "/insidious-1080p-t6766520.html".into(),
        size: "5.6 GB".into(),
        seeds: 191,
      }]
    );
    let page = r#"<a href="magnet:?xt=urn:btih:3AF1684AE2B5CB57AEAE03A4216B5928AC258D42&dn=x">"#;
    assert_eq!(
      parse_kat_magnet_hash(page).as_deref(),
      Some("3af1684ae2b5cb57aeae03a4216b5928ac258d42")
    );
    assert!(parse_kat_magnet_hash("no magnet").is_none());
  }

  #[test]
  fn keeps_the_same_show_only() {
    assert!(release_matches(
      "Westworld.S01E02.1080p.WEB-DL",
      "Westworld"
    ));
    assert!(release_matches(
      "www UIndex org - Mobland S02E01 720p",
      "MobLand"
    ));
    assert!(release_matches(
      "[EZTV] Breaking Bad S01E02",
      "Breaking Bad"
    ));
    assert!(!release_matches("Beyond Westworld S01 1080p", "Westworld"));
    assert!(!release_matches(
      "The Bad Guys Breaking In S01E02",
      "Breaking Bad"
    ));
    assert!(!release_matches("Westworlds S01E02", "Westworld"));
    assert!(is_episode_release(
      "Westworld S01E02 720p",
      "Westworld",
      1,
      2
    ));
    assert!(is_episode_release(
      "Westworld.S01E02.HDTV",
      "Westworld",
      1,
      2
    ));
    assert!(!is_episode_release(
      "Westworld S01E03 720p",
      "Westworld",
      1,
      2
    ));
    assert!(is_movie_release(
      "The.Matrix.1999.1080p",
      "The Matrix",
      Some(1999)
    ));
    assert!(!is_movie_release(
      "The Matrix Reloaded 2003",
      "The Matrix",
      Some(1999)
    ));
  }

  #[test]
  fn parses_knaben_hits() {
    let json = r#"{"hits":[
      {"title":"Westworld S01E02 1080p WEB-DL DD5.1 H.264-monkee","hash":"12FDA0D40B5CDF009E2085A3A08301A1E2C4F81F",
       "bytes":1750199173,"seeders":12,"liveSeeders":14,"tracker":"The Pirate Bay"},
      {"title":"no hash","hash":null,"bytes":1,"seeders":5}
    ],"total":{"value":2}}"#;
    let v = parse_knaben(json).unwrap();
    assert_eq!(v.len(), 1);
    assert_eq!(v[0].hash, "12fda0d40b5cdf009e2085a3a08301a1e2c4f81f");
    assert_eq!(v[0].seeds, 14);
    assert_eq!(v[0].source, "Knaben · The Pirate Bay");
    assert_eq!(v[0].quality, "1080p");
    assert!(v[0].size.starts_with("1.6"));
  }

  #[test]
  fn parses_torrentz_rss() {
    let xml = "<rss><channel><title>x</title>\
      <item><title>MobLand S02E01 1080p WEB-DL DDP5 1 x265 FLUX &amp; co</title><link>l</link>\
      <description>Size: 999.7 MB Seeds: 44 Peers: 12 Hash: 7b77662ab97be0f968973febe8ccac977ed7ee71</description></item>\
      <item><title>broken</title><description>Size: 1 GB</description></item>\
      </channel></rss>";
    let v = parse_torrentz_rss(xml);
    assert_eq!(v.len(), 1);
    assert_eq!(
      v[0].title,
      "MobLand S02E01 1080p WEB-DL DDP5 1 x265 FLUX & co"
    );
    assert_eq!(v[0].seeds, 44);
    assert_eq!(v[0].size, "999.7 MB");
    assert_eq!(v[0].hash, "7b77662ab97be0f968973febe8ccac977ed7ee71");
  }

  #[tokio::test]
  #[ignore = "hits the live network"]
  async fn live_knaben_and_torrentz_find_westworld() {
    let all = episode_sources("tt0475784", "Westworld", 1, 2, false)
      .await
      .unwrap();
    assert!(all.iter().any(|t| t.source.starts_with("Knaben")));
    assert!(all.iter().any(|t| t.source == "Torrentz"));
    assert!(all.iter().all(|t| !t.title.contains("Beyond")));
  }

  #[tokio::test]
  #[ignore = "hits the live network"]
  async fn live_extra_sources_return_torrents() {
    let all = extra_sources("tt0133093", Some("The Matrix"), Some(1999), false)
      .await
      .unwrap();
    assert!(all.iter().any(|t| t.source.starts_with("Torrentio")));
    assert!(all.iter().any(|t| t.source == "The Pirate Bay"));
    assert!(all.iter().any(|t| t.source == "KickassTorrents"));
  }

  #[tokio::test]
  #[ignore = "hits the live network"]
  async fn live_episode_sources_carry_file_hints() {
    let all = episode_sources("tt0903747", "Breaking Bad", 1, 2, false)
      .await
      .unwrap();
    assert!(all.len() > 10);
    assert!(
      all
        .iter()
        .any(|t| t.file_name.as_deref().is_some_and(|f| f.contains("S01E02")))
    );
  }
}
