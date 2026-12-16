//! Line a subtitle up with the speech of the file being played.
//!
//! Subtitles are timed for one release of an episode; another release of the
//! same episode (WEB vs BluRay, a different intro cut) starts seconds earlier
//! or later, so every line runs late or early by the same amount. We read a
//! few minutes of the file's own audio, mark where speech stands out from the
//! background, and slide the subtitle's lines over it to find the best fit —
//! the method of ffsubsync/alass, reduced to a constant shift.
//!
//! Measured on Westworld S01E03 (Vyndros BluRay): three Portuguese subtitles
//! read −2.67…−2.97 s against −2.55…−2.75 s from the file's own embedded
//! track; a subtitle of another episode scores below the confidence floor and
//! is left alone.
use anyhow::{Context, Result, bail};
use std::time::Duration;

const RATE: u32 = 8000;
/// 10 ms analysis frames
const HOP: usize = 80;
const FRAME_S: f64 = HOP as f64 / RATE as f64;
/// how far a subtitle may be off
pub const MAX_SHIFT_S: f64 = 15.0;
/// How far it may be off when the two are cut differently: a subtitle that
/// opens with the "previously on" recap, on a file that has none (or the
/// reverse). Measured on Westworld S02E04 (RARBG BluRay): every subtitle on
/// offer ran 79 s late, the search stopped at 15 s and gave up.
pub const WIDE_SHIFT_S: f64 = 150.0;
/// A search ten times as wide has ten times the chances of a peak by
/// accident: ask more of it.
pub const WIDE_MIN_CONFIDENCE: f64 = 4.5;
/// audio analysed per window
pub const WINDOW_S: f64 = 300.0;
/// below this the best fit is not clearly better than chance: don't move
pub const MIN_CONFIDENCE: f64 = 3.0;
/// shifts smaller than this are noise
pub const MIN_SHIFT_S: f64 = 0.3;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Span {
  pub start: f64,
  pub end: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Fit {
  /// add this to every subtitle time (negative: the subtitle ran late)
  pub offset: f64,
  /// how far the best fit stands above the others, in standard deviations
  pub confidence: f64,
}

impl Fit {
  /// The shift to apply, if the fit is trustworthy and worth applying.
  pub fn shift(&self) -> Option<f64> {
    (self.confidence >= MIN_CONFIDENCE && self.offset.abs() >= MIN_SHIFT_S).then_some(self.offset)
  }
}

/// Per 10 ms frame: speech energy above the background (a 2 s running
/// 20th percentile), so music and effects don't read as dialogue.
pub fn speech_feature(samples: &[i16]) -> Vec<f32> {
  let n = samples.len() / HOP;
  let energy: Vec<f32> = (0..n)
    .map(|i| {
      let s = &samples[i * HOP..(i + 1) * HOP];
      let power = s.iter().map(|&x| (x as f32) * (x as f32)).sum::<f32>() / HOP as f32;
      (power + 1.0).log10()
    })
    .collect();
  if n == 0 {
    return energy;
  }
  let w = 200usize;
  let half = w / 2;
  let rank = w / 5;
  let mut buf = Vec::with_capacity(w);
  (0..n)
    .map(|i| {
      buf.clear();
      buf.extend((0..w).map(|j| energy[(i + j).saturating_sub(half).min(n - 1)]));
      let (_, base, _) = buf.select_nth_unstable_by(rank, |a, b| a.total_cmp(b));
      energy[i] - *base
    })
    .collect()
}

/// 1 where a subtitle line is on screen, frames from `from` seconds.
fn cue_mask(cues: &[Span], from: f64, frames: usize) -> Vec<f32> {
  let mut m = vec![0f32; frames];
  for c in cues {
    let i = ((c.start - from) / FRAME_S).floor();
    let j = ((c.end - from) / FRAME_S).floor();
    if j <= 0.0 || i >= frames as f64 {
      continue;
    }
    let (i, j) = (i.max(0.0) as usize, (j as usize).min(frames));
    m[i..j].iter_mut().for_each(|v| *v = 1.0);
  }
  m
}

fn centred(v: &mut [f32]) -> f32 {
  let mean = v.iter().sum::<f32>() / v.len().max(1) as f32;
  v.iter_mut().for_each(|x| *x -= mean);
  v.iter().map(|x| x * x).sum::<f32>().sqrt()
}

/// Fit score for every shift in ±MAX_SHIFT_S (index K = no shift), for the
/// audio feature of a window starting at `from` seconds.
pub fn fit_curve(feature: &[f32], cues: &[Span], from: f64) -> Vec<f64> {
  fit_curve_within(feature, cues, from, MAX_SHIFT_S)
}

/// The same, for every shift in ±`max_shift` seconds.
pub fn fit_curve_within(feature: &[f32], cues: &[Span], from: f64, max_shift: f64) -> Vec<f64> {
  let k = (max_shift / FRAME_S).round() as usize;
  let len = feature.len();
  let mut a = feature.to_vec();
  let mut c = cue_mask(cues, from - max_shift, len + 2 * k);
  let (na, nc) = (centred(&mut a), centred(&mut c));
  let norm = (na * nc).max(1e-9) as f64;
  (0..=2 * k)
    .map(|s| {
      let seg = &c[s..s + len];
      a.iter().zip(seg).map(|(x, y)| x * y).sum::<f32>() as f64 / norm
    })
    .collect()
}

/// Best shift over one or more windows' curves (summed: more speech, a
/// sharper peak).
pub fn best_fit(curves: &[Vec<f64>]) -> Option<Fit> {
  let len = curves.first()?.len();
  if len == 0 || curves.iter().any(|c| c.len() != len) {
    return None;
  }
  let total: Vec<f64> = (0..len)
    .map(|i| curves.iter().map(|c| c[i]).sum())
    .collect();
  let (arg, max) = total
    .iter()
    .copied()
    .enumerate()
    .max_by(|a, b| a.1.total_cmp(&b.1))?;
  let mean = total.iter().sum::<f64>() / len as f64;
  let sd = (total.iter().map(|v| (v - mean).powi(2)).sum::<f64>() / len as f64).sqrt();
  let k = (len - 1) as f64 / 2.0;
  // the audio at t matches the cue drawn at t + shift: move cues by -shift
  let offset = -((arg as f64 - k) * FRAME_S);
  Some(Fit {
    offset: (offset * 100.0).round() / 100.0,
    confidence: if sd > 0.0 { (max - mean) / sd } else { 0.0 },
  })
}

/// Mono 8 kHz speech band of `url` from `start` for `secs` seconds (blocks
/// until the torrent has delivered that stretch), with ffmpeg's complaints.
pub async fn read_audio(url: &str, start: f64, secs: f64) -> Result<(Vec<i16>, String)> {
  let ffmpeg = crate::remux::find_tool("ffmpeg").context("ffmpeg not found")?;
  let run = tokio::process::Command::new(ffmpeg)
    .args(["-v", "warning", "-nostdin", "-ss"])
    .arg(format!("{:.3}", start.max(0.0)))
    .arg("-i")
    .arg(url)
    .arg("-t")
    .arg(format!("{secs:.3}"))
    .args(["-vn", "-ac", "1", "-ar", &RATE.to_string()])
    .args(["-af", "highpass=f=300,lowpass=f=3000", "-f", "s16le", "-"])
    .kill_on_drop(true)
    .output();
  let out = tokio::time::timeout(Duration::from_secs(600), run)
    .await
    .context("audio read timed out")??;
  let errors = String::from_utf8_lossy(&out.stderr).trim().to_string();
  if !out.status.success() && out.stdout.is_empty() {
    bail!("ffmpeg: {errors}");
  }
  let (pairs, _) = out.stdout.as_chunks::<2>();
  Ok((
    pairs.iter().map(|&b| i16::from_le_bytes(b)).collect(),
    errors,
  ))
}

/// A window to trust: complete (clean reads give 99.99%; the damaged one
/// measured lost 5%), or short only because the film ends there
/// (a clean read). Damaged reads lose seconds mid-way and shift everything
/// after the gap.
pub fn usable_window(samples: usize, secs: f64, ffmpeg_errors: &str) -> bool {
  let expected = secs * RATE as f64;
  samples as f64 >= 0.99 * expected
    || (ffmpeg_errors.is_empty() && samples as f64 >= 60.0 * RATE as f64)
}

/// The fit to go by: the near one when it is clear; otherwise the wide one,
/// when that is clear by its own (higher) floor and lies outside the near
/// search. Else the near one, unsure as it is.
pub fn choose(near: Fit, wide: Option<Fit>) -> Fit {
  match wide {
    Some(w)
      if near.confidence < MIN_CONFIDENCE
        && w.confidence >= WIDE_MIN_CONFIDENCE
        && w.offset.abs() >= MAX_SHIFT_S =>
    {
      w
    }
    _ => near,
  }
}

/// Fit `cues` to the speech of `url`, one WINDOW_S window per start. Looks
/// within ±MAX_SHIFT_S first, and within ±WIDE_SHIFT_S when that says nothing.
pub async fn sync(url: &str, cues: &[Span], starts: &[f64]) -> Result<Fit> {
  let mut windows: Vec<(Vec<f32>, f64)> = Vec::new();
  for &s in starts {
    let (audio, errors) = read_audio(url, s, WINDOW_S).await?;
    if !errors.is_empty() {
      tracing::warn!(start = s, "subtitle sync: ffmpeg complained: {errors}");
    }
    if !usable_window(audio.len(), WINDOW_S, &errors) {
      tracing::warn!(
        start = s,
        samples = audio.len(),
        "subtitle sync: damaged window skipped"
      );
      continue;
    }
    let feature = speech_feature(&audio);
    // at least a minute of audio to say anything
    if feature.len() < (60.0 / FRAME_S) as usize {
      continue;
    }
    windows.push((feature, s.max(0.0)));
  }
  let curves: Vec<_> = windows
    .iter()
    .map(|(f, s)| fit_curve(f, cues, *s))
    .collect();
  let near = best_fit(&curves).context("not enough audio to line the subtitle up")?;
  if near.confidence >= MIN_CONFIDENCE {
    return Ok(near);
  }
  // a second or two of arithmetic: off the async threads
  let all = cues.to_vec();
  let wide = tokio::task::spawn_blocking(move || {
    let curves: Vec<_> = windows
      .iter()
      .map(|(f, s)| fit_curve_within(f, &all, *s, WIDE_SHIFT_S))
      .collect();
    best_fit(&curves)
  })
  .await
  .ok()
  .flatten();
  if let Some(w) = wide {
    tracing::info!(
      offset = w.offset,
      confidence = w.confidence,
      near_offset = near.offset,
      near_confidence = near.confidence,
      "subtitle sync: wide search"
    );
  }
  Ok(choose(near, wide))
}

#[cfg(test)]
mod tests {
  use super::*;

  /// 5 minutes of quiet hum with "speech" bursts at the given times
  fn synthetic(lines: &[Span]) -> Vec<i16> {
    let n = (WINDOW_S * RATE as f64) as usize;
    let mut seed = 7u32;
    (0..n)
      .map(|i| {
        let t = i as f64 / RATE as f64;
        seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12345);
        let noise = ((seed >> 16) % 200) as f64 - 100.0;
        let talking = lines.iter().any(|l| t >= l.start && t < l.end);
        let voice = if talking {
          6000.0 * (t * 2.0 * std::f64::consts::PI * 700.0).sin()
        } else {
          0.0
        };
        (noise + voice) as i16
      })
      .collect()
  }

  /// irregular dialogue: lines of 1–4 s with gaps of 0.5–6 s
  fn dialogue() -> Vec<Span> {
    let mut out = Vec::new();
    let mut t = 3.0;
    let mut seed = 11u32;
    while t < WINDOW_S - 5.0 {
      seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12345);
      let len = 1.0 + ((seed >> 16) % 300) as f64 / 100.0;
      let gap = 0.5 + ((seed >> 8) % 550) as f64 / 100.0;
      out.push(Span {
        start: t,
        end: t + len,
      });
      t += len + gap;
    }
    out
  }

  fn shifted(cues: &[Span], by: f64) -> Vec<Span> {
    cues
      .iter()
      .map(|c| Span {
        start: c.start + by,
        end: c.end + by,
      })
      .collect()
  }

  #[test]
  fn finds_a_subtitle_running_late() {
    let speech = dialogue();
    let audio = synthetic(&speech);
    let late = shifted(&speech, 2.6);
    let fit = best_fit(&[fit_curve(&speech_feature(&audio), &late, 0.0)]).unwrap();
    assert!((fit.offset + 2.6).abs() < 0.05, "{fit:?}");
    assert!(fit.confidence >= MIN_CONFIDENCE, "{fit:?}");
    assert_eq!(fit.shift(), Some(fit.offset));
  }

  #[test]
  fn finds_a_subtitle_running_early() {
    let speech = dialogue();
    let audio = synthetic(&speech);
    let early = shifted(&speech, -4.0);
    let fit = best_fit(&[fit_curve(&speech_feature(&audio), &early, 0.0)]).unwrap();
    assert!((fit.offset - 4.0).abs() < 0.05, "{fit:?}");
  }

  #[test]
  fn leaves_a_subtitle_in_sync_alone() {
    let speech = dialogue();
    let audio = synthetic(&speech);
    let fit = best_fit(&[fit_curve(&speech_feature(&audio), &speech, 0.0)]).unwrap();
    assert!(fit.offset.abs() < 0.05, "{fit:?}");
    assert_eq!(fit.shift(), None);
  }

  #[test]
  fn will_not_move_a_subtitle_that_does_not_match() {
    let audio = synthetic(&dialogue());
    // another episode's lines: no relation to this speech
    let mut other = Vec::new();
    let mut t = 2.0;
    while t < WINDOW_S {
      other.push(Span {
        start: t,
        end: t + 2.0,
      });
      t += 4.7;
    }
    let fit = best_fit(&[fit_curve(&speech_feature(&audio), &other, 0.0)]).unwrap();
    assert_eq!(fit.shift(), None, "{fit:?}");
  }

  #[test]
  fn windows_later_in_the_film_use_film_time() {
    let speech = dialogue();
    let audio = synthetic(&speech);
    // the same audio read from 600 s: cues live at 600 + t (and 3 s late)
    let late = shifted(&speech, 600.0 + 3.0);
    let fit = best_fit(&[fit_curve(&speech_feature(&audio), &late, 600.0)]).unwrap();
    assert!((fit.offset + 3.0).abs() < 0.05, "{fit:?}");
  }

  #[test]
  fn skips_a_window_that_lost_audio_to_bad_data() {
    let full = (WINDOW_S * RATE as f64) as usize;
    assert!(usable_window(full, WINDOW_S, ""));
    // 15 s lost to corrupt data mid-way: the timeline after the gap is off
    let short = full - 15 * RATE as usize;
    assert!(!usable_window(
      short,
      WINDOW_S,
      "0x00 at pos 17811046 invalid as first byte"
    ));
    // short but clean: the film just ends there
    assert!(usable_window(short, WINDOW_S, ""));
    assert!(!usable_window(30 * RATE as usize, WINDOW_S, ""));
  }

  #[test]
  fn finds_a_subtitle_that_opens_with_a_recap_the_file_does_not_have() {
    let speech = dialogue();
    let audio = synthetic(&speech);
    let feature = speech_feature(&audio);
    // 79 s of "previously on" before the episode's own lines
    let late = shifted(&speech, 79.05);
    let near = best_fit(&[fit_curve(&feature, &late, 0.0)]).unwrap();
    assert_eq!(near.shift(), None, "out of the near search: {near:?}");
    let wide = best_fit(&[fit_curve_within(&feature, &late, 0.0, WIDE_SHIFT_S)]).unwrap();
    let fit = choose(near, Some(wide));
    assert!((fit.offset + 79.05).abs() < 0.05, "{fit:?}");
    assert_eq!(fit.shift(), Some(fit.offset));
  }

  #[test]
  fn the_wide_search_does_not_overrule_a_clear_near_fit_nor_invent_one() {
    let clear = Fit {
      offset: -2.6,
      confidence: 6.0,
    };
    let far = Fit {
      offset: -79.0,
      confidence: 9.0,
    };
    assert_eq!(choose(clear, Some(far)), clear);
    let unsure = Fit {
      offset: -14.8,
      confidence: 2.7,
    };
    assert_eq!(choose(unsure, Some(far)), far);
    // not clear enough for a search that wide
    assert_eq!(
      choose(
        unsure,
        Some(Fit {
          offset: -79.0,
          confidence: 4.0
        })
      ),
      unsure
    );
    // inside the near search's own ground: that one's verdict stands
    assert_eq!(
      choose(
        unsure,
        Some(Fit {
          offset: -3.0,
          confidence: 9.0
        })
      ),
      unsure
    );
    assert_eq!(choose(unsure, None), unsure);
  }

  #[test]
  fn no_curves_no_fit() {
    assert_eq!(best_fit(&[]), None);
  }
}
