#!/usr/bin/env bash
set -euo pipefail

OUT="${1:-WaProxyHook.dylib}"
SRC="$(cd "$(dirname "$0")" && pwd)/WaProxyHook.m"

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -dynamiclib \
  -fobjc-arc \
  -O2 \
  -miphoneos-version-min=17.0 \
  -framework Foundation \
  -framework CFNetwork \
  -framework WebKit \
  -framework Network \
  -install_name "@rpath/WaProxyHook.dylib" \
  -o "$OUT" \
  "$SRC"

echo "[OK] Built $OUT ($(wc -c < "$OUT") bytes)"
