#!/bin/sh
# Builds GameNative's download engine (app/src/main/cpp/gn-download) for iOS and packages it
# as Vendor/GNDownload.xcframework, which the app links. Run once after cloning, and again
# whenever the engine changes.
#
#   rustup target add aarch64-apple-ios aarch64-apple-ios-sim
#   ./scripts/build-gndownload.sh
set -eu
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
CRATE="$ROOT/gn-download-ffi"
TARGET_DIR="${CARGO_TARGET_DIR:-$CRATE/target}"
OUT="$ROOT/Vendor/GNDownload.xcframework"

for target in aarch64-apple-ios aarch64-apple-ios-sim; do
    (cd "$CRATE" && CARGO_TARGET_DIR="$TARGET_DIR" IPHONEOS_DEPLOYMENT_TARGET=17.0 \
        cargo build --release --target "$target")
done

HEADERS="$(mktemp -d)"
cp "$CRATE/include/gndownload.h" "$HEADERS/"
cat > "$HEADERS/module.modulemap" <<'MAP'
module GNDownload {
    header "gndownload.h"
    link "gndownload_ffi"
    export *
}
MAP

rm -rf "$OUT"
xcodebuild -create-xcframework \
    -library "$TARGET_DIR/aarch64-apple-ios/release/libgndownload_ffi.a" -headers "$HEADERS" \
    -library "$TARGET_DIR/aarch64-apple-ios-sim/release/libgndownload_ffi.a" -headers "$HEADERS" \
    -output "$OUT"
rm -rf "$HEADERS"
echo "Built $OUT"
