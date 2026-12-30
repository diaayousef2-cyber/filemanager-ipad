#if defined(__linux__)
#define _GNU_SOURCE
#endif
#include "CGuard.h"
#include <errno.h>
#include <stdio.h>
#if defined(__APPLE__) || defined(__linux__)
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#endif
#if defined(__linux__)
#include <sys/sysmacros.h>
#endif
#if defined(_WIN32)
#include "WindowsHost.h"
#endif

// A persistent download intent refers to an inode. A copying move or a
// check-then-overwrite rename would silently break that invariant.
int fm_download_rename_exclusive(const char *from, const char *to) {
#if defined(__APPLE__)
    return renamex_np(from, to, RENAME_EXCL) == 0 ? 0 : errno;
#elif defined(__linux__)
    return renameat2(AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE) == 0 ? 0 : errno;
#elif defined(_WIN32)
    return fm_windows_rename(from, to);
#else
    (void)from; (void)to;
    return ENOTSUP;
#endif
}

// Do not substitute ctime: adding a hard link and renaming the file change it.
// lstat/statx avoid following a link inserted through a public library folder.
int fm_download_object(const char *path, FMDownloadObject *out) {
#if defined(__APPLE__)
    struct stat s;
    if (lstat(path, &s) != 0) return errno;
    if ((!S_ISREG(s.st_mode) && !S_ISDIR(s.st_mode)) || s.st_size < 0) return EINVAL;
    out->device = (uint32_t)s.st_dev; out->inode = s.st_ino;
    out->birth_seconds = s.st_birthtimespec.tv_sec; out->birth_nanos = (uint32_t)s.st_birthtimespec.tv_nsec;
    out->bytes = s.st_size; out->directory = S_ISDIR(s.st_mode);
#elif defined(__linux__)
    struct statx s;
    unsigned int required = STATX_TYPE | STATX_INO | STATX_SIZE | STATX_BTIME | STATX_MTIME;
    if (statx(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW, required, &s) != 0) return errno;
    if ((s.stx_mask & required) != required) return ENOTSUP;
    if ((!S_ISREG(s.stx_mode) && !S_ISDIR(s.stx_mode)) || s.stx_size > INT64_MAX) return EINVAL;
    out->device = makedev(s.stx_dev_major, s.stx_dev_minor); out->inode = s.stx_ino;
    out->birth_seconds = s.stx_btime.tv_sec; out->birth_nanos = s.stx_btime.tv_nsec;
    out->modified_seconds = s.stx_mtime.tv_sec; out->modified_nanos = s.stx_mtime.tv_nsec;
    out->bytes = (int64_t)s.stx_size; out->directory = S_ISDIR(s.stx_mode);
#elif defined(_WIN32)
    return fm_windows_object(path, out);
#else
    (void)path; (void)out; return ENOTSUP;
#endif
    return 0;
}

// The Files app can rename or replace a destination directory between a path
// check and the syscall. Pin and verify its real descriptor before publishing.
int fm_download_publish_in(const char *from, const char *directory, const char *name,
                           uint64_t device, uint64_t inode) {
#if defined(__APPLE__) || defined(__linux__)
    int fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) return errno;
    struct stat s;
    int code = 0;
    if (fstat(fd, &s) != 0) code = errno;
    else if (
#if defined(__APPLE__)
             (uint64_t)(uint32_t)s.st_dev != device ||
#else
             (uint64_t)s.st_dev != device ||
#endif
             (uint64_t)s.st_ino != inode) code = ESTALE;
#if defined(__APPLE__)
    else if (renameatx_np(AT_FDCWD, from, fd, name, RENAME_EXCL) != 0) code = errno;
#else
    else if (renameat2(AT_FDCWD, from, fd, name, RENAME_NOREPLACE) != 0) code = errno;
#endif
    else {
        while (fsync(fd) != 0) {
            if (errno == EINTR) continue;
#if defined(__APPLE__)
            if (errno == EINVAL || errno == ENOTSUP) break;
#endif
            code = errno; break;
        }
    }
    (void)close(fd);
    return code;
#elif defined(_WIN32)
    return fm_windows_publish_in(from, directory, name, device, inode);
#else
    (void)from; (void)directory; (void)name; (void)device; (void)inode; return ENOTSUP;
#endif
}
