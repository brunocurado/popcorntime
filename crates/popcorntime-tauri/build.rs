fn main() {
  // native video (libmpv under the web UI), macOS only
  if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
    println!("cargo:rerun-if-changed=src/mpv_view.m");
    println!("cargo:rerun-if-changed=src/window_drag.m");
    cc::Build::new()
      .file("src/mpv_view.m")
      .file("src/window_drag.m")
      .flag("-fobjc-arc")
      .flag("-Wno-deprecated-declarations")
      .compile("pt_mpv_view");
    for fw in ["Cocoa", "QuartzCore", "OpenGL", "WebKit", "CoreVideo"] {
      println!("cargo:rustc-link-lib=framework={fw}");
    }
  }
  tauri_build::build()
}
