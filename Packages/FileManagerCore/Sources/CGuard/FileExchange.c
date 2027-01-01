#if defined(__linux__)
#define _GNU_SOURCE
#endif
#include "CGuard.h"
#include <errno.h>
#include <stdio.h>
#if defined(__linux__)
#include <fcntl.h>
#endif
#if defined(_WIN32)
#include "WindowsHost.h"
#endif

int fm_file_exchange(const char *first, const char *second) {
#if defined(__APPLE__)
    return renamex_np(first, second, RENAME_SWAP) == 0 ? 0 : errno;
#elif defined(__linux__)
    return renameat2(AT_FDCWD, first, AT_FDCWD, second, RENAME_EXCHANGE) == 0 ? 0 : errno;
#elif defined(_WIN32)
    return fm_windows_exchange(first, second);
#else
    (void)first; (void)second; return ENOTSUP;
#endif
}
