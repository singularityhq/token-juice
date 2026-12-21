#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${VERSION:-0.2.0}"
BUILD_NUMBER="${BUILD_NUMBER:-2}"
BUNDLE_ID="${BUNDLE_ID:-dev.singularityhq.TokenJuice}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"
PACKAGE_ZIP=false
DO_INSTALL=false

for arg in "$@"; do
  case "$arg" in
    --zip) PACKAGE_ZIP=true ;;
    --install) DO_INSTALL=true ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

swift build -c release

APP_DIR="$ROOT/build/TokenJuice.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$ROOT/.build/release/TokenJuice" "$APP_DIR/Contents/MacOS/TokenJuice"

if [ -f "$ROOT/assets/AppIcon.icns" ]; then
  cp "$ROOT/assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

# Copy SwiftPM resource bundle into Contents/Resources only so the bundle root stays clean for codesign.
if [ -d "$ROOT/.build/release/TokenJuice_TokenJuice.bundle" ]; then
  cp -R "$ROOT/.build/release/TokenJuice_TokenJuice.bundle" "$APP_DIR/Contents/Resources/"
fi

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>TokenJuice</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Token Juice</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

# Sign the app bundle: use SIGN_IDENTITY if provided, else try first local Developer ID / Apple Development cert,
# falling back cleanly to ad-hoc (-) if no usable signing identity exists (e.g. CI or fresh dev machines).
if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
else
  LOCAL_IDENTITY=""
  if command -v security >/dev/null 2>&1; then
    LOCAL_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
      | grep -E '"(Developer ID Application|Apple Development):' \
      | head -n 1 \
      | awk '{print $2}' || true)"
  fi
  if [ -n "$LOCAL_IDENTITY" ] && codesign --force --deep --sign "$LOCAL_IDENTITY" "$APP_DIR" 2>/dev/null; then
    SIGN_IDENTITY="$LOCAL_IDENTITY"
  else
    SIGN_IDENTITY="-"
    codesign --force --deep --sign - "$APP_DIR"
  fi
fi
codesign --verify --deep --strict "$APP_DIR"
echo "Signed $APP_DIR with identity: $SIGN_IDENTITY"

echo "Built $APP_DIR (v${VERSION}, build ${BUILD_NUMBER})"

if [ "$DO_INSTALL" = true ]; then
  mkdir -p "$INSTALL_DIR"
  TARGET="$INSTALL_DIR/TokenJuice.app"
  rm -rf "$TARGET"
  ditto "$APP_DIR" "$TARGET"
  echo "Installed $TARGET"
fi

if [ "$PACKAGE_ZIP" = true ]; then
  ARCH="$(uname -m)"
  DIST_DIR="$ROOT/dist"
  mkdir -p "$DIST_DIR"
  ARCHIVE="$DIST_DIR/TokenJuice-${VERSION}-macos-${ARCH}.zip"
  rm -f "$ARCHIVE" "${ARCHIVE}.sha256"
  ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ARCHIVE"
  (cd "$DIST_DIR" && shasum -a 256 "$(basename "$ARCHIVE")" > "$(basename "$ARCHIVE").sha256")
  echo "Packaged $ARCHIVE"
fi
