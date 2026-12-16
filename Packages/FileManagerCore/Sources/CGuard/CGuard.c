#include "CGuard.h"
#include <string.h>
#include <limits.h>

int fm_safe_path(const uint8_t *p, size_t n) {
    if (!p || !n || n > 4096 || p[0] == '/' || p[n-1] == '/') return 0;
    size_t start = 0;
    for (size_t i = 0; i <= n; ++i) {
        if (i < n && (p[i] < 32 || p[i] == 127 || p[i] == '\\' || p[i] == ':')) return 0;
        if (i == n || p[i] == '/') {
            size_t length = i - start;
            if (!length || length > 255 || p[i-1] == '.' || p[i-1] == ' ' ||
                (length == 1 && p[start] == '.') ||
                (length == 2 && p[start] == '.' && p[start+1] == '.')) return 0;
            start = i + 1;
        }
    }
    return 1;
}
static uint64_t little(const uint8_t *p, size_t n) {
    uint64_t v = 0;
    for (size_t i=0; i<n; ++i) v |= (uint64_t)p[i] << (i*8);
    return v;
}
int fm_parse_header(const uint8_t *p, size_t n, uint32_t *chunk, uint64_t *size) {
    if (!p || !chunk || !size || n != 32 || memcmp(p, "FMV1", 4)) return 0;
    uint64_t c = little(p+4, 4), s = little(p+8, 8);
    if (c != 1048576 || s > ((uint64_t)1 << 40)) return 0;
    *chunk = (uint32_t)c; *size = s;
    return 1;
}
int fm_chunk_range(uint64_t size, uint32_t chunk, uint64_t index,
                   uint64_t *offset, uint32_t *plain_length) {
    if (!offset || !plain_length || chunk != 1048576 || size > ((uint64_t)1 << 40)) return 0;
    uint64_t count = size / chunk + (size % chunk != 0);
    if (index >= count) return 0;
    *offset = 64 + index * ((uint64_t)chunk + 28);
    uint64_t remaining = size - index * chunk;
    *plain_length = (uint32_t)(remaining < chunk ? remaining : chunk);
    return 1;
}
