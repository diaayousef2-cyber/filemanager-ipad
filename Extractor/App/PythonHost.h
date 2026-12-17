#ifndef PYTHON_HOST_H
#define PYTHON_HOST_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// What `Extractor/fm_extract.py` asks of the app (its `_fmhost` module). Every call arrives on the
/// thread that runs the job, with the interpreter released, so it may block. Returned texts are
/// allocated with `malloc` and freed here.
typedef struct {
    /// Sends one request. Returns a handle above zero and the answer's head, or zero and a reason.
    int64_t (*_Nonnull open)(int64_t job, const char *_Nonnull request, const void *_Nullable body, size_t length, char *_Nullable *_Nonnull text);
    /// Copies up to `length` body bytes. Zero at the end, below zero with a reason on failure.
    int64_t (*_Nonnull read)(int64_t handle, void *_Nonnull buffer, size_t length, char *_Nullable *_Nonnull text);
    void (*_Nonnull close)(int64_t handle);
    /// Runs JavaScript and returns what it logged, or NULL and a reason.
    char *_Nullable (*_Nonnull evaluate)(int64_t job, const char *_Nonnull code, char *_Nullable *_Nonnull text);
    void (*_Nonnull note)(int64_t job, const char *_Nonnull text);
    bool (*_Nonnull cancelled)(int64_t job);
} FMPythonHost;

/// Starts the interpreter once. `home` holds `lib/python3.x`; `executable` is the app's own binary
/// (extension modules are found beside it). Returns NULL, or the reason it did not start.
char *_Nullable fm_python_start(const char *_Nonnull home, const char *_Nonnull executable, const char *_Nonnull cache,
                                const char *_Nonnull const *_Nonnull paths, size_t count, FMPythonHost host);

/// Calls `fm_extract.call(name, job, text)`. Returns its JSON, or NULL and a reason.
char *_Nullable fm_python_call(const char *_Nonnull name, int64_t job, const char *_Nonnull text, char *_Nullable *_Nonnull failure);

#endif
