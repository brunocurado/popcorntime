//! Live torrent health: ask the UDP trackers how many seeders and leechers a
//! torrent has *right now* (BEP 15 "scrape"), without downloading anything.
//! The seed counts the sources publish can be days old; this is ~1 s for a
//! whole list of candidates.
use crate::consts::YTS_DEFAULT_TRACKERS;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::time::Duration;
use tokio::net::UdpSocket;

/// Per-tracker answer time limit.
pub const TRACKER_TIMEOUT: Duration = Duration::from_millis(1500);
/// BEP 15 allows ~74 hashes per scrape packet.
const HASHES_PER_SCRAPE: usize = 70;
const PROTOCOL_ID: u64 = 0x41727101980;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, specta::Type)]
pub struct TorrentHealth {
  /// 40-char hex info-hash, lowercase
  pub hash: String,
  /// most seeders any tracker reported
  pub seeds: u32,
  /// most leechers (downloading, also sharing) any tracker reported
  pub leechers: u32,
  /// trackers that answered for this hash (0 = unknown, not dead)
  pub trackers: u32,
}

/// `udp://host:port/announce` → `host:port`
pub fn udp_tracker_addr(url: &str) -> Option<String> {
  let rest = url.strip_prefix("udp://")?;
  let hostport = rest.split('/').next()?;
  let (host, port) = hostport.rsplit_once(':')?;
  port.parse::<u16>().ok()?;
  (!host.is_empty()).then(|| hostport.to_string())
}

pub fn connect_request(tx: u32) -> Vec<u8> {
  let mut p = Vec::with_capacity(16);
  p.extend_from_slice(&PROTOCOL_ID.to_be_bytes());
  p.extend_from_slice(&0u32.to_be_bytes()); // action: connect
  p.extend_from_slice(&tx.to_be_bytes());
  p
}

pub fn parse_connect_response(buf: &[u8], tx: u32) -> Option<u64> {
  if buf.len() < 16 || u32::from_be_bytes(buf[0..4].try_into().ok()?) != 0 {
    return None;
  }
  (u32::from_be_bytes(buf[4..8].try_into().ok()?) == tx)
    .then(|| u64::from_be_bytes(buf[8..16].try_into().unwrap()))
}

pub fn scrape_request(conn: u64, tx: u32, hashes: &[[u8; 20]]) -> Vec<u8> {
  let mut p = Vec::with_capacity(16 + 20 * hashes.len());
  p.extend_from_slice(&conn.to_be_bytes());
  p.extend_from_slice(&2u32.to_be_bytes()); // action: scrape
  p.extend_from_slice(&tx.to_be_bytes());
  for h in hashes {
    p.extend_from_slice(h);
  }
  p
}

/// (seeders, leechers) per requested hash, in order.
pub fn parse_scrape_response(buf: &[u8], tx: u32, n: usize) -> Option<Vec<(u32, u32)>> {
  if buf.len() < 8 + 12 * n
    || u32::from_be_bytes(buf[0..4].try_into().ok()?) != 2
    || u32::from_be_bytes(buf[4..8].try_into().ok()?) != tx
  {
    return None;
  }
  Some(
    (0..n)
      .map(|i| {
        let o = 8 + 12 * i;
        let be = |a: usize| u32::from_be_bytes(buf[a..a + 4].try_into().unwrap());
        (be(o), be(o + 8)) // seeders, (completed), leechers
      })
      .collect(),
  )
}

fn hex20(h: &str) -> Option<[u8; 20]> {
  let h = h.trim();
  if h.len() != 40 {
    return None;
  }
  let mut out = [0u8; 20];
  for (i, b) in out.iter_mut().enumerate() {
    *b = u8::from_str_radix(h.get(2 * i..2 * i + 2)?, 16).ok()?;
  }
  Some(out)
}

async fn scrape_one(addr: &str, hashes: &[[u8; 20]]) -> anyhow::Result<Vec<(u32, u32)>> {
  let sock = UdpSocket::bind("0.0.0.0:0").await?;
  sock.connect(addr).await?;
  let mut buf = [0u8; 2048];
  let tx: u32 = rand_u32();
  sock.send(&connect_request(tx)).await?;
  let n = sock.recv(&mut buf).await?;
  let conn = parse_connect_response(&buf[..n], tx).ok_or_else(|| anyhow::anyhow!("bad connect"))?;
  let mut out = Vec::with_capacity(hashes.len());
  for chunk in hashes.chunks(HASHES_PER_SCRAPE) {
    let tx = rand_u32();
    sock.send(&scrape_request(conn, tx, chunk)).await?;
    let mut big = vec![0u8; 8 + 12 * chunk.len() + 64];
    let n = sock.recv(&mut big).await?;
    out.extend(
      parse_scrape_response(&big[..n], tx, chunk.len())
        .ok_or_else(|| anyhow::anyhow!("bad scrape"))?,
    );
  }
  Ok(out)
}

fn rand_u32() -> u32 {
  use std::hash::{BuildHasher, Hasher};
  let mut h = std::collections::hash_map::RandomState::new().build_hasher();
  h.write_u128(
    std::time::SystemTime::now()
      .duration_since(std::time::UNIX_EPOCH)
      .map(|d| d.as_nanos())
      .unwrap_or_default(),
  );
  h.finish() as u32
}

/// Fold per-tracker answers: the highest numbers win (trackers only see part
/// of the swarm each).
pub fn merge_answers(hashes: &[String], answers: &[Option<Vec<(u32, u32)>>]) -> Vec<TorrentHealth> {
  hashes
    .iter()
    .enumerate()
    .map(|(i, h)| {
      let mut t = TorrentHealth {
        hash: h.clone(),
        seeds: 0,
        leechers: 0,
        trackers: 0,
      };
      for (s, l) in answers.iter().flatten().filter_map(|a| a.get(i)) {
        t.seeds = t.seeds.max(*s);
        t.leechers = t.leechers.max(*l);
        t.trackers += 1;
      }
      t
    })
    .collect()
}

/// Live seeders/leechers for each hash (same order). Unreachable trackers are
/// skipped; a hash nobody answered for has `trackers == 0`.
pub async fn scrape_health(hashes: &[String]) -> Vec<TorrentHealth> {
  let mut uniq: Vec<String> = Vec::new();
  let mut index: HashMap<String, usize> = HashMap::new();
  let mut raw: Vec<[u8; 20]> = Vec::new();
  for h in hashes {
    let h = h.trim().to_ascii_lowercase();
    if index.contains_key(&h) {
      continue;
    }
    if let Some(b) = hex20(&h) {
      index.insert(h.clone(), uniq.len());
      uniq.push(h);
      raw.push(b);
    }
  }
  if uniq.is_empty() {
    return hashes
      .iter()
      .map(|h| TorrentHealth {
        hash: h.to_ascii_lowercase(),
        seeds: 0,
        leechers: 0,
        trackers: 0,
      })
      .collect();
  }
  let addrs: Vec<String> = YTS_DEFAULT_TRACKERS
    .iter()
    .filter_map(|u| udp_tracker_addr(u))
    .collect();
  let answers = futures_util::future::join_all(addrs.iter().map(|a| {
    let raw = raw.clone();
    async move {
      match tokio::time::timeout(TRACKER_TIMEOUT, scrape_one(a, &raw)).await {
        Ok(Ok(v)) => Some(v),
        _ => None,
      }
    }
  }))
  .await;
  let merged = merge_answers(&uniq, &answers);
  hashes
    .iter()
    .map(|h| {
      let h = h.trim().to_ascii_lowercase();
      index
        .get(&h)
        .map(|&i| merged[i].clone())
        .unwrap_or(TorrentHealth {
          hash: h,
          seeds: 0,
          leechers: 0,
          trackers: 0,
        })
    })
    .collect()
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn parses_tracker_urls() {
    assert_eq!(
      udp_tracker_addr("udp://tracker.opentrackr.org:1337/announce").as_deref(),
      Some("tracker.opentrackr.org:1337")
    );
    assert_eq!(udp_tracker_addr("https://x.org/announce"), None);
    assert_eq!(udp_tracker_addr("udp://nohost/announce"), None);
  }

  #[test]
  fn builds_and_reads_bep15_packets() {
    let c = connect_request(7);
    assert_eq!(c.len(), 16);
    assert_eq!(&c[0..8], &PROTOCOL_ID.to_be_bytes());
    let mut resp = vec![0, 0, 0, 0, 0, 0, 0, 7];
    resp.extend_from_slice(&42u64.to_be_bytes());
    assert_eq!(parse_connect_response(&resp, 7), Some(42));
    assert_eq!(parse_connect_response(&resp, 8), None);

    let h = hex20("d1a15ddc6c2b1690af0f179958f7de163d38f363").unwrap();
    let s = scrape_request(42, 9, &[h, h]);
    assert_eq!(s.len(), 16 + 40);
    assert_eq!(&s[16..36], &h);

    let mut r = vec![0, 0, 0, 2, 0, 0, 0, 9];
    for (se, co, le) in [(377u32, 9000u32, 225u32), (0, 3, 6)] {
      r.extend_from_slice(&se.to_be_bytes());
      r.extend_from_slice(&co.to_be_bytes());
      r.extend_from_slice(&le.to_be_bytes());
    }
    assert_eq!(
      parse_scrape_response(&r, 9, 2),
      Some(vec![(377, 225), (0, 6)])
    );
    assert_eq!(parse_scrape_response(&r, 10, 2), None);
    assert_eq!(parse_scrape_response(&r[..20], 9, 2), None);
  }

  #[test]
  fn keeps_the_best_answer_per_hash() {
    let hashes = vec!["a".repeat(40), "b".repeat(40)];
    let answers = vec![
      Some(vec![(377, 225), (0, 6)]),
      None,
      Some(vec![(361, 188), (2, 1)]),
    ];
    let m = merge_answers(&hashes, &answers);
    assert_eq!((m[0].seeds, m[0].leechers, m[0].trackers), (377, 225, 2));
    assert_eq!((m[1].seeds, m[1].leechers, m[1].trackers), (2, 6, 2));
  }

  #[tokio::test]
  #[ignore = "hits the live network"]
  async fn live_scrape_answers_in_seconds() {
    let t0 = std::time::Instant::now();
    let h = scrape_health(&[
      "d1a15ddc6c2b1690af0f179958f7de163d38f363".into(),
      "not-a-hash".into(),
    ])
    .await;
    eprintln!("{h:?} in {:?}", t0.elapsed());
    assert!(t0.elapsed() < Duration::from_secs(3));
    assert!(h[0].trackers > 0 && h[0].seeds > 0);
    assert_eq!(h[1].trackers, 0);
  }
}
