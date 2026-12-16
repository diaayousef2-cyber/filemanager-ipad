#ifndef FM_GUARD_H
#define FM_GUARD_H
#include <stdint.h>
#include <stddef.h>
// Fail closed for archive paths, persisted relative paths and imported filenames.
int fm_safe_path(const uint8_t *bytes, size_t length);
int fm_parse_header(const uint8_t *bytes, size_t length, uint32_t *chunk, uint64_t *size);
int fm_chunk_range(uint64_t size, uint32_t chunk, uint64_t index,
                   uint64_t *offset, uint32_t *plain_length);
#endif
