#ifndef FM_GUARD_H
#define FM_GUARD_H
#include <stdint.h>
#include <stddef.h>
// Fail closed for archive paths, persisted relative paths and imported filenames.
int fm_safe_path(const uint8_t *bytes, size_t length);
// The same without the rules that only make names portable (no ':', '\\', trailing dot or space):
// what another app may have given a file that already lies in the public library.
int fm_existing_path(const uint8_t *bytes, size_t length);
int fm_parse_header(const uint8_t *bytes, size_t length, uint32_t *chunk, uint64_t *size);
int fm_chunk_range(uint64_t size, uint32_t chunk, uint64_t index,
                   uint64_t *offset, uint32_t *plain_length);
// Bounded extended attribute operations; negative return values are -errno.
int64_t fm_item_xattr_read(const char *path, const char *name, void *value, size_t length);
int fm_item_xattr_write(const char *path, const char *name, const void *value, size_t length);
int fm_item_xattr_remove(const char *path, const char *name);
int fm_item_xattr_missing(int64_t result);
// Exclusive same-volume publication of a file or directory. Returns 0 or errno.
int fm_download_rename_exclusive(const char *from, const char *to);
// Exchange two names in a single filesystem transaction; no destructive fallback.
int fm_file_exchange(const char *first, const char *second);
// Entries of a folder whose names do not start with a dot, or -1 when it cannot be read.
int64_t fm_visible_children(const char *path);
typedef struct {
    uint64_t device, inode;
    int64_t birth_seconds, bytes;
    uint32_t birth_nanos;
    int directory;
#if defined(__linux__)
    // Linux directory entries and later destructive checks must use the same statx clock.
    int64_t modified_seconds;
    uint32_t modified_nanos;
#endif
} FMDownloadObject;
int fm_download_object(const char *path, FMDownloadObject *out);
int fm_download_publish_in(const char *from, const char *directory, const char *name,
                           uint64_t device, uint64_t inode);
#endif
