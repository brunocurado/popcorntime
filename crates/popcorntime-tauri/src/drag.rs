//! Window dragging on macOS 27+, where AppKit ignores Tauri's
//! `start_dragging` ("Window move completed without beginning"). The page calls
//! `window_drag` on a press over a `data-pt-drag-region` (our own attribute, so
//! Tauri's drag script doesn't run a second mover in parallel); `window_drag.m`
//! then moves the window with the mouse until it is released.
use crate::error::Error;

#[cfg(target_os = "macos")]
extern "C" {
  fn pt_drag_needed() -> i32;
  fn pt_drag_install();
  fn pt_drag_arm() -> i32;
}

/// Call once from the main thread (app setup).
pub fn install() {
  #[cfg(target_os = "macos")]
  unsafe {
    if pt_drag_needed() == 1 {
      pt_drag_install();
    }
  }
}

/// Follow the current press (no-op where AppKit's own drag works).
#[tauri::command]
#[specta::specta]
pub fn window_drag(window: tauri::WebviewWindow) -> Result<(), Error> {
  #[cfg(target_os = "macos")]
  {
    if unsafe { pt_drag_needed() } != 1 {
      // older macOS: AppKit's drag works
      window.start_dragging().map_err(anyhow::Error::from)?;
      return Ok(());
    }
    window
      .run_on_main_thread(|| unsafe {
        pt_drag_arm();
      })
      .map_err(anyhow::Error::from)?;
  }
  #[cfg(not(target_os = "macos"))]
  let _ = window;
  Ok(())
}
