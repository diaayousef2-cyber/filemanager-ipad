// Windows equivalents of the few native calls, so the host checks run the real stores on this PC.
// The app never compiles this file's contents: iPadOS uses renamex_np, lstat and getattrlist.
#ifndef FM_WINDOWS_HOST_H
#define FM_WINDOWS_HOST_H
#if defined(_WIN32)
#include "CGuard.h"
int fm_windows_rename(const char *from, const char *to);
int fm_windows_exchange(const char *first, const char *second);
int fm_windows_object(const char *path, FMDownloadObject *out);
int64_t fm_windows_children(const char *path);
// Extended attributes as named streams, which copies and renames carry along here too.
int64_t fm_windows_attribute_read(const char *path, const char *name, void *value, size_t length);
int fm_windows_attribute_write(const char *path, const char *name, const void *value, size_t length);
int fm_windows_attribute_remove(const char *path, const char *name);
int fm_windows_publish_in(const char *from, const char *directory, const char *name, uint64_t device, uint64_t inode);
#endif
#endif
