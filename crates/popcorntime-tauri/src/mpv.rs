//! Native player (libmpv, macOS). The video is drawn by `mpv_view.m` under
//! the web UI; these commands drive it. Without libmpv everything reports
//! "unavailable" and the UI keeps using the ffmpeg remux.
use crate::error::Error;
use serde::Serialize;
use std::sync::Mutex;

#[derive(Debug, Clone, Default, Serialize, specta::Type)]
pub struct MpvStatus {
  pub time_pos: Option<f64>,
  pub duration: Option<f64>,
  pub paused: bool,
  pub eof: bool,
  /// waiting for the torrent to deliver data
  pub buffering: bool,
  /// seconds of film already read ahead of the playhead
  pub cache_seconds: Option<f64>,
  pub volume: Option<f64>,
  pub muted: bool,
  /// mpv opened the file but found no picture (bad file / codec)
  pub no_video: bool,
}

/// Parse an mpv property string ("yes"/"no", numbers).
pub fn parse_flag(v: Option<&str>) -> bool {
  v == Some("yes")
}

pub fn parse_num(v: Option<&str>) -> Option<f64> {
  v.and_then(|s| s.trim().parse::<f64>().ok())
    .filter(|n| n.is_finite())
}

#[cfg(target_os = "macos")]
mod native {
  use std::ffi::{c_char, c_void, CStr, CString};

  extern "C" {
    pub fn pt_mpv_available() -> i32;
    pub fn pt_mpv_attach(webview: *mut c_void) -> *mut c_void;
    pub fn pt_mpv_load(h: *mut c_void, url: *const c_char, start: f64);
    pub fn pt_mpv_detach(h: *mut c_void);
    pub fn pt_mpv_command(h: *mut c_void, args: *const *const c_char) -> i32;
    pub fn pt_mpv_set(h: *mut c_void, name: *const c_char, value: *const c_char) -> i32;
    pub fn pt_mpv_get(h: *mut c_void, name: *const c_char) -> *mut c_char;
    pub fn pt_mpv_free(s: *mut c_char);
  }

  #[derive(Clone, Copy)]
  pub struct Handle(pub *mut c_void);
  // libmpv's client API is thread-safe; view work is sent to the main thread.
  unsafe impl Send for Handle {}
  unsafe impl Sync for Handle {}

  impl Handle {
    pub fn get(&self, name: &str) -> Option<String> {
      let n = CString::new(name).ok()?;
      unsafe {
        let p = pt_mpv_get(self.0, n.as_ptr());
        if p.is_null() {
          return None;
        }
        let s = CStr::from_ptr(p).to_string_lossy().into_owned();
        pt_mpv_free(p);
        Some(s)
      }
    }
    pub fn set(&self, name: &str, value: &str) -> i32 {
      let (Ok(n), Ok(v)) = (CString::new(name), CString::new(value)) else {
        return -1;
      };
      unsafe { pt_mpv_set(self.0, n.as_ptr(), v.as_ptr()) }
    }
    pub fn command(&self, args: &[&str]) -> i32 {
      let owned: Vec<CString> = match args.iter().map(|a| CString::new(*a)).collect() {
        Ok(v) => v,
        Err(_) => return -1,
      };
      let mut ptrs: Vec<*const c_char> = owned.iter().map(|c| c.as_ptr()).collect();
      ptrs.push(std::ptr::null());
      unsafe { pt_mpv_command(self.0, ptrs.as_ptr()) }
    }
  }
}

#[derive(Default)]
pub struct MpvState {
  #[cfg(target_os = "macos")]
  handle: Mutex<Option<native::Handle>>,
  #[cfg(not(target_os = "macos"))]
  _unused: Mutex<()>,
}

#[cfg(target_os = "macos")]
fn on_main<R: Send + 'static>(
  window: &tauri::WebviewWindow,
  f: impl FnOnce(*mut std::ffi::c_void) -> R + Send + 'static,
) -> anyhow::Result<R> {
  let (tx, rx) = std::sync::mpsc::channel();
  window.with_webview(move |wv| {
    let _ = tx.send(f(wv.inner()));
  })?;
  rx.recv_timeout(std::time::Duration::from_secs(10))
    .map_err(|_| anyhow::anyhow!("main thread did not answer"))
}

#[tauri::command]
#[specta::specta]
pub fn mpv_available() -> bool {
  #[cfg(target_os = "macos")]
  unsafe {
    native::pt_mpv_available() == 1
  }
  #[cfg(not(target_os = "macos"))]
  false
}

/// Put the native video under the page (once) and load `url` from `start` s.
/// Starts paused; the UI resumes it.
#[tauri::command(async)]
#[specta::specta]
pub async fn mpv_open(
  window: tauri::WebviewWindow,
  state: tauri::State<'_, MpvState>,
  url: String,
  start: Option<f64>,
) -> Result<(), Error> {
  #[cfg(target_os = "macos")]
  {
    let current = *state.handle.lock().unwrap();
    let start = start.unwrap_or(0.0).max(0.0);
    let h = match current {
      Some(h) => h,
      None => {
        let raw = on_main(&window, |wk| unsafe { native::pt_mpv_attach(wk) } as usize)?;
        if raw == 0 {
          return Err(anyhow::anyhow!("libmpv is not available").into());
        }
        let h = native::Handle(raw as *mut std::ffi::c_void);
        *state.handle.lock().unwrap() = Some(h);
        h
      }
    };
    let raw = h.0 as usize;
    on_main(&window, move |_| {
      let u = std::ffi::CString::new(url).unwrap_or_default();
      unsafe { native::pt_mpv_load(raw as *mut std::ffi::c_void, u.as_ptr(), start) }
    })?;
    h.set("pause", "yes");
    Ok(())
  }
  #[cfg(not(target_os = "macos"))]
  {
    let _ = (window, state, url, start);
    Err(anyhow::anyhow!("native player is macOS only").into())
  }
}

/// Remove the native video and stop mpv.
#[tauri::command(async)]
#[specta::specta]
pub async fn mpv_close(
  window: tauri::WebviewWindow,
  state: tauri::State<'_, MpvState>,
) -> Result<(), Error> {
  #[cfg(target_os = "macos")]
  {
    let taken = state.handle.lock().unwrap().take();
    if let Some(h) = taken {
      let raw = h.0 as usize;
      on_main(&window, move |_| unsafe {
        native::pt_mpv_detach(raw as *mut std::ffi::c_void)
      })?;
    }
  }
  #[cfg(not(target_os = "macos"))]
  let _ = (window, state);
  Ok(())
}

/// Set an mpv property (`pause`, `volume`, `mute`, `video-margin-ratio-top`…).
/// `async`: plain Tauri commands run on the main thread, which also paints
/// the window — every poll used to steal time from the video there.
#[tauri::command(async)]
#[specta::specta]
pub fn mpv_set(
  state: tauri::State<'_, MpvState>,
  name: String,
  value: String,
) -> Result<(), Error> {
  #[cfg(target_os = "macos")]
  {
    let h = (*state.handle.lock().unwrap()).ok_or_else(|| anyhow::anyhow!("no player"))?;
    let r = h.set(&name, &value);
    if r < 0 {
      return Err(anyhow::anyhow!("mpv set {name}={value} failed ({r})").into());
    }
  }
  #[cfg(not(target_os = "macos"))]
  let _ = (state, name, value);
  Ok(())
}

/// Seek to an absolute film position in seconds.
#[tauri::command(async)]
#[specta::specta]
pub fn mpv_seek(state: tauri::State<'_, MpvState>, seconds: f64) -> Result<(), Error> {
  #[cfg(target_os = "macos")]
  {
    let h = (*state.handle.lock().unwrap()).ok_or_else(|| anyhow::anyhow!("no player"))?;
    let t = format!("{:.3}", seconds.max(0.0));
    h.command(&["seek", &t, "absolute"]);
  }
  #[cfg(not(target_os = "macos"))]
  let _ = (state, seconds);
  Ok(())
}

#[tauri::command(async)]
#[specta::specta]
pub fn mpv_status(state: tauri::State<'_, MpvState>) -> Option<MpvStatus> {
  #[cfg(target_os = "macos")]
  {
    let h = (*state.handle.lock().unwrap())?;
    let g = |n: &str| h.get(n);
    let duration = parse_num(g("duration").as_deref());
    let vid = g("vid");
    Some(MpvStatus {
      time_pos: parse_num(g("time-pos").as_deref()),
      duration,
      paused: parse_flag(g("pause").as_deref()),
      eof: parse_flag(g("eof-reached").as_deref()),
      buffering: parse_flag(g("paused-for-cache").as_deref()),
      cache_seconds: parse_num(g("demuxer-cache-duration").as_deref()),
      volume: parse_num(g("volume").as_deref()),
      muted: parse_flag(g("mute").as_deref()),
      no_video: duration.is_some() && vid.as_deref() == Some("no"),
    })
  }
  #[cfg(not(target_os = "macos"))]
  {
    let _ = state;
    None
  }
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn parses_mpv_property_strings() {
    assert!(parse_flag(Some("yes")));
    assert!(!parse_flag(Some("no")));
    assert!(!parse_flag(None));
    assert_eq!(parse_num(Some("2934.528000")), Some(2934.528));
    assert_eq!(parse_num(Some("nan")), None);
    assert_eq!(parse_num(Some("")), None);
    assert_eq!(parse_num(None), None);
  }

  #[cfg(target_os = "macos")]
  #[test]
  fn reports_libmpv_presence_without_crashing() {
    // true on this Mac (brew install mpv); must never panic either way
    let _ = mpv_available();
  }
}
