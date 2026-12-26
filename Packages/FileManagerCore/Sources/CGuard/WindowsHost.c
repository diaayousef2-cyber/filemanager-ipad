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
// The creation date is part of a file's identity here. Windows gives a file that takes a name used
// moments ago the creation date of the one that had it; put its own back.
static BOOL fm_times(const wchar_t *path, FILETIME *created, BOOL set) {
    HANDLE handle = CreateFileW(path, set ? FILE_WRITE_ATTRIBUTES : FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (handle == INVALID_HANDLE_VALUE) return FALSE;
    BOOL ok = set ? SetFileTime(handle, created, NULL, NULL) : GetFileTime(handle, created, NULL, NULL);
    CloseHandle(handle);
    return ok;
}
int fm_windows_rename(const char *from, const char *to) {
    wchar_t *a = fm_wide(from), *b = fm_wide(to);
    int code = EINVAL;
    if (a && b) {
        FILETIME created;
        BOOL known = fm_times(a, &created, FALSE);
        code = MoveFileExW(a, b, 0) ? 0 : fm_code(GetLastError(), b);
        if (!code && known) (void)fm_times(b, &created, TRUE);
    }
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
// The stream of an attribute, or NULL when the item itself does not exist.
static wchar_t *fm_stream(const char *path, const char *name) {
    size_t a = strlen(path), b = strlen(name);
    char *joined = malloc(a + b + 2);
    if (!joined) return NULL;
    memcpy(joined, path, a); joined[a] = 0;
    wchar_t *item = fm_wide(joined);
    BOOL exists = item && GetFileAttributesW(item) != INVALID_FILE_ATTRIBUTES;
    free(item);
    joined[a] = ':'; memcpy(joined + a + 1, name, b + 1);
    wchar_t *stream = exists ? fm_wide(joined) : NULL;
    free(joined);
    return stream;
}
int64_t fm_windows_attribute_read(const char *path, const char *name, void *value, size_t length) {
    wchar_t *stream = fm_stream(path, name);
    if (!stream) return -EIO;
    HANDLE handle = CreateFileW(stream, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, 0, NULL);
    DWORD error = GetLastError(), done = 0;
    free(stream);
    if (handle == INVALID_HANDLE_VALUE) return error == ERROR_FILE_NOT_FOUND ? -ENOENT : -EACCES;
    LARGE_INTEGER size;
    int64_t result = GetFileSizeEx(handle, &size) ? size.QuadPart : -EIO;
    if (value && result >= 0) {
        if ((uint64_t)result > length) result = -ERANGE;
        else if (!ReadFile(handle, value, (DWORD)result, &done, NULL) || (int64_t)done != result) result = -EIO;
    }
    CloseHandle(handle);
    return result;
}
// An attribute is not part of the contents: the modification date stays.
static int fm_attribute_change(const char *path, const char *name, const void *value, size_t length, BOOL remove) {
    wchar_t *item = fm_wide(path), *stream = fm_stream(path, name);
    int code = -EIO;
    if (item && stream) {
        HANDLE owner = CreateFileW(item, FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                   NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
        FILETIME created, used, modified;
        BOOL known = owner != INVALID_HANDLE_VALUE && GetFileTime(owner, &created, &used, &modified);
        if (remove) code = DeleteFileW(stream) ? 0 : GetLastError() == ERROR_FILE_NOT_FOUND ? -ENOENT : -EACCES;
        else {
            HANDLE handle = CreateFileW(stream, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, CREATE_ALWAYS, 0, NULL);
            DWORD done = 0;
            if (handle == INVALID_HANDLE_VALUE) code = -EACCES;
            else {
                code = (!length || WriteFile(handle, value, (DWORD)length, &done, NULL)) && done == length ? 0 : -EIO;
                CloseHandle(handle);
            }
        }
        if (known) (void)SetFileTime(owner, &created, &used, &modified);
        if (owner != INVALID_HANDLE_VALUE) CloseHandle(owner);
    }
    free(item); free(stream);
    return code;
}
int fm_windows_attribute_write(const char *path, const char *name, const void *value, size_t length) {
    return fm_attribute_change(path, name, value, length, FALSE);
}
int fm_windows_attribute_remove(const char *path, const char *name) { return fm_attribute_change(path, name, NULL, 0, TRUE); }
int64_t fm_windows_children(const char *path) {
    size_t length = strlen(path);
    char *pattern = malloc(length + 3);
    if (!pattern) return -1;
    memcpy(pattern, path, length); memcpy(pattern + length, "/*", 3);
    wchar_t *wide = fm_wide(pattern);
    free(pattern);
    if (!wide) return -1;
    WIN32_FIND_DATAW entry;
    HANDLE find = FindFirstFileW(wide, &entry);
    free(wide);
    if (find == INVALID_HANDLE_VALUE) return -1;
    int64_t count = 0;
    do { if (entry.cFileName[0] != L'.') ++count; } while (FindNextFileW(find, &entry));
    FindClose(find);
    return count;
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
