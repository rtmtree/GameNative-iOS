# Zstandard, decompress only

Zstandard v1.5.6, vendored from https://github.com/facebook/zstd, BSD licensed
(`LICENSE` beside this file). Upstream `lib/` with the compression, dictionary
builder, deprecated and legacy trees left out; `lib/zstd.h`, `lib/zstd_errors.h`,
`lib/common/` and `lib/decompress/` are here unmodified, so updating means
copying those four paths again and changing nothing else.

## Why it is here

Steam depot chunks arrive in one of three containers. `VZ` (raw LZMA1) and `PK`
(zip) are read by `SteamCDN` and `LZMADecoder`. The third, `VSZa`, wraps a plain
Zstandard frame, and Steam has been rebuilding depots into it — which game you
get is a property of the depot, so this is not optional for a download path that
should keep working.

Apple's `Compression` framework has no Zstandard. The alternative was writing a
decoder, as `LZMADecoder` does for LZMA1; a wrong decode here corrupts game
files silently, so the reference implementation is the safer of the two.

## Build notes

- `huf_decompress_amd64.S` is deliberately **not** vendored, and
  `ZSTD_DISABLE_ASM=1` is set in the app target's
  `GCC_PREPROCESSOR_DEFINITIONS` so the portable C Huffman decoder is used on
  every architecture. The assembly is an x86-64 fast path; the app ships arm64.
- `GameReady/` is a file-system-synchronized group, so these sources are
  compiled by being here — there is no target membership to maintain.
- The App Store build compiles them too (`APPSTORE` is a Swift condition, not a
  C one), but nothing references them there once `SteamCDN` is compiled out, so
  dead-stripping drops them. Nothing in this tree names Steam.
