#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRCS=("$ROOT/Sources"/*.swift)
VERSION="${DESKCRAFT_VERSION:-1.1.1}"
MODE="install"
DIST_DIR="$ROOT/dist"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dist) MODE="dist"; shift ;;
    --release)
      MODE="release"
      if [[ $# -gt 1 && "${2:-}" != --* ]]; then
        VERSION="$2"; shift 2
      else
        shift
      fi
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

BUILD_TMP="${BUILD_TMP:-$ROOT/.build/deskcraft}"
mkdir -p "$BUILD_TMP"

if [[ "$MODE" == "install" ]]; then
  APP_BUNDLE="${APP_BUNDLE:-/Applications/DeskCraft.app}"
else
  mkdir -p "$DIST_DIR"
  APP_BUNDLE="$BUILD_TMP/DeskCraft.app"
  rm -rf "$APP_BUNDLE"
fi

FRAMEWORKS=(
  -framework SwiftUI -framework AppKit -framework CoreGraphics -framework CoreImage
  -framework CoreMedia -framework CoreVideo -framework ScreenCaptureKit
  -framework VideoToolbox -framework Network -framework CryptoKit
)

echo "[1/4] Compiling DeskCraft v${VERSION} universal binary (arm64 + x86_64, minos 13.0)..."
swiftc -O -target arm64-apple-macos13.0 -parse-as-library \
  "${FRAMEWORKS[@]}" "${SRCS[@]}" -o "$BUILD_TMP/DeskCraft-arm64"

swiftc -O -target x86_64-apple-macos13.0 -parse-as-library \
  "${FRAMEWORKS[@]}" "${SRCS[@]}" -o "$BUILD_TMP/DeskCraft-x86_64"

lipo -create -output "$BUILD_TMP/DeskCraft" "$BUILD_TMP/DeskCraft-arm64" "$BUILD_TMP/DeskCraft-x86_64"

echo "[2/4] Assembling $APP_BUNDLE ..."
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BUILD_TMP/DeskCraft" "$APP_BUNDLE/Contents/MacOS/DeskCraft"
chmod +x "$APP_BUNDLE/Contents/MacOS/DeskCraft"

if [[ -f "$ROOT/assets/DeskCraft.icns" ]]; then
  cp "$ROOT/assets/DeskCraft.icns" "$APP_BUNDLE/Contents/Resources/DeskCraft.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>DeskCraft</string>
  <key>CFBundleName</key>
  <string>DeskCraft</string>
  <key>CFBundleExecutable</key>
  <string>DeskCraft</string>
  <key>CFBundleIdentifier</key>
  <string>io.github.mofinnear.deskcraft</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>CFBundleIconFile</key>
  <string>DeskCraft</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
  <key>NSLocalNetworkUsageDescription</key>
  <string>DeskCraft uses the local network to discover and stream desktops between nearby devices.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_deskcraft._tcp</string>
  </array>
  <key>NSHumanReadableCopyright</key>
  <string>MIT License — mofinnear &amp; DeskCraft Contributors</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
PLIST

plutil -lint "$APP_BUNDLE/Contents/Info.plist"

echo "[3/4] Ad-hoc signing & strictly verifying..."
xattr -cr "$APP_BUNDLE" 2>/dev/null || true
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"
CS_INFO="$(codesign -dvv "$APP_BUNDLE" 2>&1)"
grep -q "Identifier=io.github.mofinnear.deskcraft" <<< "$CS_INFO"
grep -q "Info.plist entries=" <<< "$CS_INFO"

echo "[4/4] Running headless self-test..."
"$APP_BUNDLE/Contents/MacOS/DeskCraft" --version
"$APP_BUNDLE/Contents/MacOS/DeskCraft" --self-test
file "$APP_BUNDLE/Contents/MacOS/DeskCraft"

if [[ "$MODE" == "install" ]]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R -trusted "$APP_BUNDLE" >/dev/null 2>&1 || true
  echo "[DONE] Installed $APP_BUNDLE"
else
  DMG_NAME="deskcraft-${VERSION}-macos-universal.dmg"
  DMG_PATH="$DIST_DIR/$DMG_NAME"
  STAGING="$BUILD_TMP/dmg-staging"
  rm -rf "$STAGING" "$DMG_PATH"
  mkdir -p "$STAGING"
  cp -R "$APP_BUNDLE" "$STAGING/DeskCraft.app"
  ln -s /Applications "$STAGING/Applications"
  hdiutil create -volname "DeskCraft ${VERSION}" -srcfolder "$STAGING" -ov -format UDZO "$DMG_PATH"
  (cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" > SHA256SUMS.txt)
  echo "[DONE] Packaged $DMG_PATH"
  cat "$DIST_DIR/SHA256SUMS.txt"
fi
