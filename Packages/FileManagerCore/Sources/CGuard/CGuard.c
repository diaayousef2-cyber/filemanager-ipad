#include "CGuard.h"
#include <string.h>
#include <limits.h>
#include <errno.h>
#if defined(__APPLE__) || defined(__linux__)
#include <sys/xattr.h>
#include <dirent.h>
#elif defined(_WIN32)
#include "WindowsHost.h"
#endif

static int fm_path(const uint8_t *p, size_t n, int portable) {
    if (!p || !n || n > 4096 || p[0] == '/' || p[n-1] == '/') return 0;
    size_t start = 0;
    for (size_t i = 0; i <= n; ++i) {
        if (i < n && (p[i] < 32 || p[i] == 127 || (portable && (p[i] == '\\' || p[i] == ':')))) return 0;
        if (i == n || p[i] == '/') {
            size_t length = i - start;
            if (!length || length > 255 || (portable && (p[i-1] == '.' || p[i-1] == ' ')) ||
                (length == 1 && p[start] == '.') ||
                (length == 2 && p[start] == '.' && p[start+1] == '.')) return 0;
            start = i + 1;
        }
    }
    return 1;
}
int fm_safe_path(const uint8_t *p, size_t n) { return fm_path(p, n, 1); }
int fm_existing_path(const uint8_t *p, size_t n) { return fm_path(p, n, 0); }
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


// Linux uses the user.* namespace; Apple's xattr names have no prefix.
// The same bounded metadata code can therefore be exercised by real
// host crossing tests instead of a stubbed or skipped implementation.
#if defined(__linux__)
static int fm_user_xattr(const char *name, char output[256]) {
    const size_t n = strlen(name);
    if (n > 250) return 0;
    memcpy(output, "user.", 5);
    memcpy(output + 5, name, n + 1);
    return 1;
}
#endif

int64_t fm_item_xattr_read(const char *path, const char *name, void *value, size_t length) {
#if defined(__APPLE__)
    ssize_t result = getxattr(path, name, value, length, 0, XATTR_NOFOLLOW);
#elif defined(__linux__)
    char qualified[256];
    if (!fm_user_xattr(name, qualified)) return -EINVAL;
    ssize_t result = lgetxattr(path, qualified, value, length);
#elif defined(_WIN32)
    return fm_windows_attribute_read(path, name, value, length);
#else
    (void)path; (void)name; (void)value; (void)length;
    return -ENOENT;
#endif
#if defined(__APPLE__) || defined(__linux__)
    return result < 0 ? -errno : (int64_t)result;
#endif
}
int fm_item_xattr_write(const char *path, const char *name, const void *value, size_t length) {
#if defined(__APPLE__)
    int result = setxattr(path, name, value, length, 0, XATTR_NOFOLLOW);
#elif defined(__linux__)
    char qualified[256];
    if (!fm_user_xattr(name, qualified)) return -EINVAL;
    int result = lsetxattr(path, qualified, value, length, 0);
#elif defined(_WIN32)
    return fm_windows_attribute_write(path, name, value, length);
#else
    (void)path; (void)name; (void)value; (void)length;
    return -EINVAL;
#endif
#if defined(__APPLE__) || defined(__linux__)
    return result < 0 ? -errno : 0;
#endif
}
int fm_item_xattr_remove(const char *path, const char *name) {
#if defined(__APPLE__)
    int result = removexattr(path, name, XATTR_NOFOLLOW);
#elif defined(__linux__)
    char qualified[256];
    if (!fm_user_xattr(name, qualified)) return -EINVAL;
    int result = lremovexattr(path, qualified);
#elif defined(_WIN32)
    return fm_windows_attribute_remove(path, name);
#else
    (void)path; (void)name;
    return -ENOENT;
#endif
#if defined(__APPLE__) || defined(__linux__)
    return result < 0 ? -errno : 0;
#endif
}
int fm_item_xattr_missing(int64_t result) {
#if defined(__APPLE__)
    return result == -ENOATTR;
#elif defined(__linux__)
    return result == -ENODATA;
#else
    return result == -ENOENT;
#endif
}

// The number under a folder tile. Building a string for every name of every folder on screen
// costs ten times as much as reading the directories.
int64_t fm_visible_children(const char *path) {
#if defined(__APPLE__) || defined(__linux__)
    DIR *directory = opendir(path);
    if (!directory) return -1;
    int64_t count = 0;
    struct dirent *entry;
    errno = 0;
    while ((entry = readdir(directory))) { if (entry->d_name[0] != '.') ++count; }
    if (errno) count = -1;
    (void)closedir(directory);
    return count;
#elif defined(_WIN32)
    return fm_windows_children(path);
#else
    (void)path; return -1;
#endif
}
