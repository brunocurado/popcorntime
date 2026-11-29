// Window dragging for macOS 27+. AppKit's performWindowDragWithEvent (what
// Tauri's data-tauri-drag-region calls) logs "Window move completed without
// beginning" there and the window stays put. So the app moves it itself: a
// local event monitor remembers each left press; when the page says the press
// was on a drag region (pt_drag_arm), mouse-dragged events move the window
// until the button is released.
#import <Cocoa/Cocoa.h>

static NSWindow *press_window;
static CGPoint press_screen;   // mouse, global display coordinates (never window-relative)
static NSPoint press_origin;   // window frame origin at the press
static BOOL pressed;
static BOOL armed;
static id monitor;

int pt_drag_needed(void) {
  return NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27;
}

/// Main thread, once.
void pt_drag_install(void) {
  if (monitor) return;
  NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp;
  monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                  handler:^NSEvent *(NSEvent *e) {
    switch (e.type) {
      case NSEventTypeLeftMouseDown:
        press_window = e.window;
        // global position: window-relative points go stale while the window moves
        // (queued events carry the old origin → the window jitters)
        press_screen = CGEventGetLocation(e.CGEvent);
        if (e.window) press_origin = e.window.frame.origin;
        pressed = YES;
        armed = NO;
        break;
      case NSEventTypeLeftMouseDragged:
        if (armed && press_window && !(press_window.styleMask & NSWindowStyleMaskFullScreen)) {
          CGPoint now = CGEventGetLocation(e.CGEvent);
          // CG y grows downward, AppKit y upward
          NSPoint to = NSMakePoint(round(press_origin.x + now.x - press_screen.x),
                                   round(press_origin.y - (now.y - press_screen.y)));
          if (!NSEqualPoints(to, press_window.frame.origin)) [press_window setFrameOrigin:to];
        }
        break;
      case NSEventTypeLeftMouseUp:
        pressed = NO;
        armed = NO;
        press_window = nil;
        break;
      default:
        break;
    }
    return e;
  }];
}

/// Main thread. The page saw a press on a drag region: follow this press.
/// Returns 1 when armed (a press is in progress).
int pt_drag_arm(void) {
  if (!pressed || !press_window) return 0;
  armed = YES;
  return 1;
}
