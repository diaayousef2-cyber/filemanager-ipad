#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include "WindowsHost.h"

static wchar_t *fm_wide(const char *path) {
    int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (count <= 0) return NULL;
    wchar_t *wide = malloc((size_t)count * sizeof(wchar_t));
    if (wide && MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, count) != count) { free(wide); return NULL; }
    return wide;
}
static int fm_code(DWORD error, const wchar_t *target) {
    switch (error) {
    case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: return ENOENT;
    case ERROR_ALREADY_EXISTS: case ERROR_FILE_EXISTS: return EEXIST;
    case ERROR_NOT_SAME_DEVICE: return EXDEV;
    case ERROR_DISK_FULL: return ENOSPC;
    default: return target && GetFileAttributesW(target) != INVALID_FILE_ATTRIBUTES ? EEXIST : EACCES;
    }
}
int fm_windows_rename(const char *from, const char *to) {
    wchar_t *a = fm_wide(from), *b = fm_wide(to);
    int code = a && b ? (MoveFileExW(a, b, 0) ? 0 : fm_code(GetLastError(), b)) : EINVAL;
    free(a); free(b);
    return code;
}
// Three renames: enough for the checks, which never stop inside it.
int fm_windows_exchange(const char *first, const char *second) {
    size_t length = strlen(first);
    char *spare = malloc(length + 10);
    if (!spare) return ENOMEM;
    memcpy(spare, first, length); memcpy(spare + length, ".exchange", 10);
    int code = fm_windows_rename(first, spare);
    if (!code) {
        code = fm_windows_rename(second, first);
        if (code) (void)fm_windows_rename(spare, first);
        else code = fm_windows_rename(spare, second);
    }
    free(spare);
    return code;
}
int fm_windows_object(const char *path, FMDownloadObject *out) {
    wchar_t *wide = fm_wide(path);
    if (!wide) return EINVAL;
    HANDLE handle = CreateFileW(wide, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                                OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    DWORD error = GetLastError();
    free(wide);
    if (handle == INVALID_HANDLE_VALUE) return fm_code(error, NULL);
    BY_HANDLE_FILE_INFORMATION info;
    BOOL ok = GetFileInformationByHandle(handle, &info);
    CloseHandle(handle);
    if (!ok || (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) return EINVAL;
    uint64_t ticks = ((uint64_t)info.ftCreationTime.dwHighDateTime << 32) | info.ftCreationTime.dwLowDateTime;
    out->device = info.dwVolumeSerialNumber;
    out->inode = ((uint64_t)info.nFileIndexHigh << 32) | info.nFileIndexLow;
    out->birth_seconds = (int64_t)(ticks / 10000000) - INT64_C(11644473600);
    out->birth_nanos = (uint32_t)(ticks % 10000000) * 100;
    out->bytes = (int64_t)(((uint64_t)info.nFileSizeHigh << 32) | info.nFileSizeLow);
    out->directory = (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
    return 0;
}
int fm_windows_publish_in(const char *from, const char *directory, const char *name, uint64_t device, uint64_t inode) {
    FMDownloadObject parent;
    int code = fm_windows_object(directory, &parent);
    if (code) return code;
    if (!parent.directory || parent.device != device || parent.inode != inode) return EINVAL;
    size_t a = strlen(directory), b = strlen(name);
    char *target = malloc(a + b + 2);
    if (!target) return ENOMEM;
    memcpy(target, directory, a); target[a] = '/'; memcpy(target + a + 1, name, b + 1);
    code = fm_windows_rename(from, target);
    free(target);
    return code;
}
#else
typedef int fm_windows_host_unused; // An empty translation unit is not valid C.
#endif
