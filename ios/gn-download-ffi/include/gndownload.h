// C interface to GameNative's download engine (see ../src/lib.rs).
#ifndef GNDOWNLOAD_H
#define GNDOWNLOAD_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct GNHandle GNHandle;

typedef struct {
    void *ctx;
    void (*on_progress)(void *ctx, uint64_t bytes_done, uint64_t bytes_total,
                        uint64_t items_done, uint64_t items_total);
    void (*on_log)(void *ctx, const char *line);
    void (*on_complete)(void *ctx, bool success, bool cancelled, bool link_expiry,
                        const char *error, uint64_t bytes_written);
} GNCallbacks;

GNHandle *gn_epic_start(const uint8_t *manifest, size_t manifest_len, const char *install_dir,
                        const char *const *cdn_prefixes, size_t cdn_count,
                        const int32_t *pending_files, size_t pending_count,
                        int64_t expected_chunks, int64_t expected_bytes,
                        uint32_t max_workers, GNCallbacks callbacks);

GNHandle *gn_gog_start(int32_t kind, const char *const *manifests, size_t manifest_count,
                       const char *const *cdn_bases, size_t cdn_count, const char *install_dir,
                       const char *const *skip_paths, size_t skip_count, uint32_t max_workers,
                       GNCallbacks callbacks);

GNHandle *gn_amazon_start(const char *plan_json, const char *install_dir, uint32_t max_workers,
                          GNCallbacks callbacks);

char *gn_epic_pending(const uint8_t *manifest, size_t manifest_len, const char *install_dir,
                      const char *const *tags, size_t tag_count);
char *gn_amazon_plan(const uint8_t *manifest, size_t manifest_len, const char *download_url);
void gn_string_free(char *s);

void gn_cancel(GNHandle *handle);
void gn_release(GNHandle *handle);

#endif
