#!/bin/bash
# Build "Popcorn Time.app" (native SwiftUI + the Rust engine inside) into mac/dist/.
# Needs only the Command Line Tools, cargo and Homebrew's mpv/libtorrent at run time.
#   ./build.sh            build
#   ./build.sh --install  build, then put it in /Applications (replacing a previous copy of THIS app only)
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
REPO="$(cd .. && pwd)"
APP="dist/Popcorn Time.app"
VERSION="$(git -C "$REPO" describe --always --dirty 2>/dev/null || echo dev)"

echo "== motor (Rust)"
(cd "$REPO" && CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=256 cargo build --release -p popcorntime-engine)

echo "== app (Swift)"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/PopcornTime"

echo "== pacote"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PopcornTime"
cp "$REPO/target/release/popcorntime-engine" "$APP/Contents/Resources/popcorntime-engine"
cp "$REPO/crates/popcorntime-tauri/icons/release/icon.icns" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>app.popcorntime.mac</string>
  <key>CFBundleName</key><string>Popcorn Time</string>
  <key>CFBundleDisplayName</key><string>Popcorn Time</string>
  <key>CFBundleExecutable</key><string>PopcornTime</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleDevelopmentRegion</key><string>pt-PT</string>
  <key>CFBundleLocalizations</key><array><string>pt-PT</string></array>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.entertainment</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Para falar com o motor de torrents que corre dentro da app e encontrar quem partilha o mesmo filme na tua rede.</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
</dict>
</plist>
PLIST

# ad-hoc signature, inside out: the engine first, then the app
codesign --force -s - "$APP/Contents/Resources/popcorntime-engine"
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"
echo "feito: $(pwd)/$APP  ($(du -sh "$APP" | cut -f1), versão $VERSION)"

if [ "${1:-}" = "--install" ]; then
  DEST="/Applications/Popcorn Time.app"
  if pgrep -x PopcornTime >/dev/null; then
    echo "A app está aberta: fecha-a primeiro (não a fecho por ti, podes estar a ver um filme)." >&2
    exit 1
  fi
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  codesign --verify --deep --strict "$DEST"
  echo "instalada: $DEST"
fi
