#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$ROOT_DIR/build/cli"
MOD_CACHE="${TMPDIR:-/tmp}/x100fer-modcache"
mkdir -p "$OUT_DIR" "$MOD_CACHE"

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx12.0"

echo "Building FujiPTP module ($TARGET)..."
swiftc \
  -module-cache-path "$MOD_CACHE" \
  -target "$TARGET" \
  -O \
  -whole-module-optimization \
  -parse-as-library \
  -emit-module \
  -module-name FujiPTP \
  -emit-object \
  -o "$OUT_DIR/FujiPTP.o" \
  -emit-module-path "$OUT_DIR/FujiPTP.swiftmodule" \
  "$ROOT_DIR/Sources/FujiPTP/BinaryCodec.swift" \
  "$ROOT_DIR/Sources/FujiPTP/PTPTypes.swift" \
  "$ROOT_DIR/Sources/FujiPTP/TCPTransport.swift" \
  "$ROOT_DIR/Sources/FujiPTP/FujiClient.swift"

ar rcs "$OUT_DIR/libFujiPTP.a" "$OUT_DIR/FujiPTP.o"

echo "Linking x100fer-cli..."
swiftc \
  -module-cache-path "$MOD_CACHE" \
  -target "$TARGET" \
  -O \
  -parse-as-library \
  -I "$OUT_DIR" \
  -L "$OUT_DIR" \
  -lFujiPTP \
  "$ROOT_DIR/Sources/x100fer-cli/main.swift" \
  -o "$OUT_DIR/x100fer-cli"

echo "Built: $OUT_DIR/x100fer-cli"
