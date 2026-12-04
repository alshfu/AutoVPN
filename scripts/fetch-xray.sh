#!/bin/bash
# Скачивает официальный Xray-core в OUTDIR (имя: xray или xray.exe).
# Usage: fetch-xray.sh <os> <arch> <outdir>
#   os:   darwin | linux | windows
#   arch: amd64 | arm64
# Env:    XRAY_VERSION (default: 26.11.9 — без ведущей v)
set -euo pipefail

OS="${1:?os (darwin|linux|windows)}"
ARCH="${2:?arch (amd64|arm64)}"
OUTDIR="${3:?outdir}"
VERSION="${XRAY_VERSION:-26.11.9}"

BIN_NAME="xray"
case "$OS-$ARCH" in
  darwin-amd64)  ARCHIVE="Xray-macos-64.zip" ;;
  darwin-arm64)  ARCHIVE="Xray-macos-arm64-v8a.zip" ;;
  linux-amd64)   ARCHIVE="Xray-linux-64.zip" ;;
  linux-arm64)   ARCHIVE="Xray-linux-arm64-v8a.zip" ;;
  windows-amd64) ARCHIVE="Xray-windows-64.zip"; BIN_NAME="xray.exe" ;;
  windows-arm64) ARCHIVE="Xray-windows-arm64-v8a.zip"; BIN_NAME="xray.exe" ;;
  *) echo "unsupported: $OS/$ARCH" >&2; exit 1 ;;
esac

URL="https://github.com/XTLS/Xray-core/releases/download/v${VERSION}/${ARCHIVE}"
mkdir -p "$OUTDIR"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "fetch Xray v${VERSION} ($OS/$ARCH)..."
curl -fsSL -o "$TMP/$ARCHIVE" "$URL"
unzip -q "$TMP/$ARCHIVE" -d "$TMP/extract"

FOUND="$(find "$TMP/extract" -type f \( -name xray -o -name xray.exe \) | head -1)"
if [[ -z "$FOUND" ]]; then
  echo "xray binary not found in archive" >&2
  find "$TMP/extract" >&2
  exit 1
fi

rm -f "$OUTDIR/xray" "$OUTDIR/xray.exe"
cp "$FOUND" "$OUTDIR/$BIN_NAME"
chmod +x "$OUTDIR/$BIN_NAME"

LICENSE="$(find "$TMP/extract" -type f \( -name LICENSE -o -name LICENSE\* \) | head -1 || true)"
if [[ -n "$LICENSE" ]]; then
  cp "$LICENSE" "$OUTDIR/xray-LICENSE"
fi
echo "$VERSION" > "$OUTDIR/xray.version"
echo "OK: $OUTDIR/$BIN_NAME ($(du -h "$OUTDIR/$BIN_NAME" | awk '{print $1}'))"
