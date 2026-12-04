#!/bin/bash
# Собирает AutoVPN.app в ./dist (ad-hoc подпись) со встроенным sing-box.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$(dirname "$0")/.."

swift build -c release

ARCH="$(uname -m)"
case "$ARCH" in
  arm64) GOARCH=arm64 ;;
  x86_64) GOARCH=amd64 ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac

SINGBOX_DIR="$(mktemp -d)"
XRAY_DIR="$(mktemp -d)"
trap 'rm -rf "$SINGBOX_DIR" "$XRAY_DIR"' EXIT
if ! "$ROOT/scripts/fetch-singbox.sh" darwin "$GOARCH" "$SINGBOX_DIR"; then
  for CAND in "$HOME/Applications/AutoVPN.app/Contents/MacOS/sing-box" "dist/AutoVPN.app/Contents/MacOS/sing-box" "/opt/homebrew/bin/sing-box"; do
    if [[ -x "$CAND" ]]; then
      echo "WARN: fetch-singbox failed, using $CAND"
      cp "$CAND" "$SINGBOX_DIR/sing-box"
      chmod +x "$SINGBOX_DIR/sing-box"
      break
    fi
  done
  [[ -x "$SINGBOX_DIR/sing-box" ]] || { echo "ERROR: sing-box binary required" >&2; exit 1; }
fi
if ! "$ROOT/scripts/fetch-xray.sh" darwin "$GOARCH" "$XRAY_DIR"; then
  # fallback: локальный кэш (когда GitHub режется)
  for CAND in "$HOME/Applications/AutoVPN.app/Contents/MacOS/xray" "dist/AutoVPN.app/Contents/MacOS/xray" "/opt/homebrew/bin/xray"; do
    if [[ -x "$CAND" ]]; then
      echo "WARN: fetch-xray failed, using $CAND"
      cp "$CAND" "$XRAY_DIR/xray"
      chmod +x "$XRAY_DIR/xray"
      break
    fi
  done
  [[ -x "$XRAY_DIR/xray" ]] || { echo "ERROR: xray binary required" >&2; exit 1; }
fi

APP=dist/AutoVPN.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.alsh.autovpn</string>
  <key>CFBundleName</key><string>AutoVPN</string>
  <key>CFBundleDisplayName</key><string>AutoVPN</string>
  <key>CFBundleExecutable</key><string>AutoVPN</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.5.0</string>
  <key>CFBundleVersion</key><string>10</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
</dict></plist>
PLIST

cp .build/release/AutoVPN "$APP/Contents/MacOS/AutoVPN"
cp "$SINGBOX_DIR/sing-box" "$APP/Contents/MacOS/sing-box"
cp "$XRAY_DIR/xray" "$APP/Contents/MacOS/xray"
chmod +x "$APP/Contents/MacOS/sing-box" "$APP/Contents/MacOS/xray"
if [[ -f "$SINGBOX_DIR/sing-box-LICENSE" ]]; then
  cp "$SINGBOX_DIR/sing-box-LICENSE" "$APP/Contents/Resources/sing-box-LICENSE"
fi
if [[ -f "$SINGBOX_DIR/sing-box.version" ]]; then
  cp "$SINGBOX_DIR/sing-box.version" "$APP/Contents/Resources/sing-box.version"
fi
if [[ -f "$XRAY_DIR/xray-LICENSE" ]]; then
  cp "$XRAY_DIR/xray-LICENSE" "$APP/Contents/Resources/xray-LICENSE"
fi
if [[ -f "$XRAY_DIR/xray.version" ]]; then
  cp "$XRAY_DIR/xray.version" "$APP/Contents/Resources/xray.version"
fi

codesign --force -s - "$APP/Contents/MacOS/sing-box"
codesign --force -s - "$APP/Contents/MacOS/xray"
codesign --force -s - "$APP"
echo "OK: $APP (sing-box + xray bundled)"
