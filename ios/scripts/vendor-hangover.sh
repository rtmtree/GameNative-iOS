#!/bin/sh
# Copies the Hangover 32-bit engine into Vendor/ for the GameNative32 target:
#
#   Vendor/HangoverNative.xcframework   the engine (hangover-RTM: cd runtime/native && make xcframework)
#   Vendor/Runtime32/                   Wine's core for it, the runtime system32
#                                       (hangover-RTM: runtime/winepe/build/system32)
#   Vendor/Hangover32Web/               the same engine as wasm and its page, for the
#                                       Hybrid player (hangover-RTM: runtime/build-wasm32.sh;
#                                       web/index32.html and what it loads)
#
# Run once after cloning, and again whenever the engine changes.
#
#   HANGOVER=/path/to/hangover-RTM ./scripts/vendor-hangover.sh    (default ../../hangover-RTM-merged)
set -eu
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
HANGOVER="${HANGOVER:-$ROOT/../../hangover-RTM-merged}"
XCF="$HANGOVER/runtime/native/dist/HangoverNative.xcframework"
SYS32="$HANGOVER/runtime/winepe/build/system32"

[ -d "$XCF" ] || { echo "no $XCF -- build it: (cd $HANGOVER/runtime/native && make xcframework)"; exit 1; }
[ -f "$SYS32/ntdll.dll" ] || { echo "no runtime system32 at $SYS32 -- runtime/winepe/build-winepe.sh"; exit 1; }

mkdir -p "$ROOT/Vendor"
rm -rf "$ROOT/Vendor/HangoverNative.xcframework" "$ROOT/Vendor/Runtime32"
cp -R "$XCF" "$ROOT/Vendor/HangoverNative.xcframework"
mkdir -p "$ROOT/Vendor/Runtime32"
# Files only, as tools/sync-app-runtime32.sh packs them for VNHub.
find "$SYS32" -maxdepth 1 -type f ! -name '.*' -exec cp {} "$ROOT/Vendor/Runtime32/" \;
cp "$HANGOVER/wine/COPYING.LIB" "$ROOT/Vendor/Runtime32/LICENSE-wine.txt" 2>/dev/null || true
rev="$(git -C "$HANGOVER" rev-parse --short HEAD 2>/dev/null || echo unknown)"
dirty="$(git -C "$HANGOVER" status --porcelain -- runtime 2>/dev/null | head -1)"
echo "$rev${dirty:+-dirty}" > "$ROOT/Vendor/Runtime32/hangover-version.txt"
# The wasm engine and its page: index32.html -> harness32.js -> hangover32.worker.js ->
# hangover32.js + .wasm, and the movie decoder worker.
WASM="$HANGOVER/runtime/build32"
[ -f "$WASM/hangover32.wasm" ] || { echo "no $WASM/hangover32.wasm -- (cd $HANGOVER/runtime && ./build-wasm32.sh)"; exit 1; }
rm -rf "$ROOT/Vendor/Hangover32Web"
mkdir -p "$ROOT/Vendor/Hangover32Web"
cp "$WASM/hangover32.js" "$WASM/hangover32.wasm" "$ROOT/Vendor/Hangover32Web/"
for f in index32.html harness32.js harness.css hangover32.worker.js hgcodec32.worker.js; do
  cp "$HANGOVER/web/$f" "$ROOT/Vendor/Hangover32Web/"
done
echo "$rev${dirty:+-dirty}" > "$ROOT/Vendor/Hangover32Web/hangover-version.txt"
echo "vendored the Hangover engine at $rev${dirty:+ (with uncommitted changes)}: $(ls "$ROOT/Vendor/Runtime32" | wc -l | tr -d ' ') runtime files"
