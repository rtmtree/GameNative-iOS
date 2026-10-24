// Zstandard, decompress side only, vendored under Steam/zstd (see the README
// there). Steam has been rebuilding depot chunks into its `VSZa` container,
// whose payload is a plain zstd frame, and Apple's `Compression` framework
// cannot read one.
#include "zstd/zstd.h"
