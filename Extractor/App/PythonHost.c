#include "PythonHost.h"

#define PY_SSIZE_T_CLEAN
#include <Python/Python.h>
#include <dlfcn.h>
#include <string.h>

static FMPythonHost host;

static PyObject *raise_text(char *text, const char *fallback) {
    PyErr_SetString(PyExc_OSError, text ? text : fallback);
    free(text);
    return NULL;
}

static PyObject *text_object(char *text) {
    PyObject *value = PyUnicode_DecodeUTF8(text, (Py_ssize_t)strlen(text), "replace");
    free(text);
    return value;
}

static PyObject *host_open(PyObject *self, PyObject *arguments) {
    long long job;
    const char *request;
    Py_buffer body;
    if (!PyArg_ParseTuple(arguments, "Lsy*", &job, &request, &body)) return NULL;
    char *text = NULL;
    int64_t handle;
    Py_BEGIN_ALLOW_THREADS
    handle = host.open(job, request, body.buf, (size_t)body.len, &text);
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&body);
    if (handle <= 0 || !text) {
        if (handle > 0) host.close(handle);
        return raise_text(text, "The request could not be sent");
    }
    PyObject *answer = text_object(text);
    if (!answer) { host.close(handle); return NULL; }
    return Py_BuildValue("(LN)", (long long)handle, answer);
}

static PyObject *host_read(PyObject *self, PyObject *arguments) {
    long long handle;
    Py_ssize_t count;
    if (!PyArg_ParseTuple(arguments, "Ln", &handle, &count)) return NULL;
    if (count < 1) return PyBytes_FromStringAndSize("", 0);
    if (count > 4 * 1024 * 1024) count = 4 * 1024 * 1024;
    PyObject *data = PyBytes_FromStringAndSize(NULL, count);
    if (!data) return NULL;
    char *buffer = PyBytes_AS_STRING(data), *text = NULL;
    int64_t got;
    Py_BEGIN_ALLOW_THREADS
    got = host.read(handle, buffer, (size_t)count, &text);
    Py_END_ALLOW_THREADS
    if (got < 0) { Py_DECREF(data); return raise_text(text, "The connection was lost"); }
    free(text);
    if (got != count && _PyBytes_Resize(&data, (Py_ssize_t)got) < 0) return NULL;
    return data;
}

static PyObject *host_close(PyObject *self, PyObject *arguments) {
    long long handle;
    if (!PyArg_ParseTuple(arguments, "L", &handle)) return NULL;
    Py_BEGIN_ALLOW_THREADS
    host.close(handle);
    Py_END_ALLOW_THREADS
    Py_RETURN_NONE;
}

static PyObject *host_evaluate(PyObject *self, PyObject *arguments) {
    long long job;
    const char *code;
    if (!PyArg_ParseTuple(arguments, "Ls", &job, &code)) return NULL;
    char *text = NULL, *answer;
    Py_BEGIN_ALLOW_THREADS
    answer = host.evaluate(job, code, &text);
    Py_END_ALLOW_THREADS
    if (!answer) return raise_text(text, "The script could not run");
    free(text);
    return text_object(answer);
}

static PyObject *host_note(PyObject *self, PyObject *arguments) {
    long long job;
    const char *text;
    if (!PyArg_ParseTuple(arguments, "Ls", &job, &text)) return NULL;
    host.note(job, text);
    Py_RETURN_NONE;
}

static PyObject *host_cancelled(PyObject *self, PyObject *arguments) {
    long long job;
    if (!PyArg_ParseTuple(arguments, "L", &job)) return NULL;
    return PyBool_FromLong(host.cancelled(job));
}

static PyMethodDef methods[] = {
    {"open", host_open, METH_VARARGS, NULL},
    {"read", host_read, METH_VARARGS, NULL},
    {"close", host_close, METH_VARARGS, NULL},
    {"evaluate", host_evaluate, METH_VARARGS, NULL},
    {"note", host_note, METH_VARARGS, NULL},
    {"cancelled", host_cancelled, METH_VARARGS, NULL},
    {NULL, NULL, 0, NULL}};

static struct PyModuleDef module = {PyModuleDef_HEAD_INIT, "_fmhost", NULL, -1, methods, NULL, NULL, NULL, NULL};

static PyObject *make_module(void) { return PyModule_Create(&module); }

static char *status_text(PyStatus status) { return strdup(status.err_msg ? status.err_msg : "Python did not start"); }

char *fm_python_start(const char *home, const char *executable, const char *cache, const char *const *paths, size_t count, FMPythonHost functions) {
    // The framework is linked weakly: without it the app still runs, only this part does not.
    if (!dlsym(RTLD_DEFAULT, "Py_InitializeFromConfig")) return strdup("The Python framework is missing from this build");
    if (Py_IsInitialized()) return NULL;
    host = functions;
    PyPreConfig before;
    PyPreConfig_InitIsolatedConfig(&before);
    before.utf8_mode = 1;
    PyStatus status = Py_PreInitialize(&before);
    if (PyStatus_Exception(status)) return status_text(status);
    if (PyImport_AppendInittab("_fmhost", make_module) < 0) return strdup("The app's Python module could not be added");
    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.install_signal_handlers = 0;
    config.site_import = 0;
    config.buffered_stdio = 0;
    // Compiled modules are kept in Caches, so later launches start in a fraction of the time.
    config.write_bytecode = 1;
    config.module_search_paths_set = 1;
#define SET(field, value) \
    status = PyConfig_SetBytesString(&config, &config.field, value); \
    if (PyStatus_Exception(status)) goto failed
    SET(home, home);
    SET(executable, executable);
    SET(program_name, executable);
    SET(pycache_prefix, cache);
#undef SET
    for (size_t index = 0; index < count; index++) {
        wchar_t *path = Py_DecodeLocale(paths[index], NULL);
        if (!path) { status = PyStatus_NoMemory(); goto failed; }
        status = PyWideStringList_Append(&config.module_search_paths, path);
        PyMem_RawFree(path);
        if (PyStatus_Exception(status)) goto failed;
    }
    status = Py_InitializeFromConfig(&config);
    if (PyStatus_Exception(status)) goto failed;
    PyConfig_Clear(&config);
    // Jobs take the interpreter lock on their own threads.
    PyEval_SaveThread();
    return NULL;
failed:
    PyConfig_Clear(&config);
    return status_text(status);
}

/// The pending exception as text (clears it).
static char *take_error(void) {
    PyObject *error = PyErr_GetRaisedException();
    char *result = NULL;
    if (error) {
        PyObject *text = PyObject_Repr(error);
        const char *bytes = text ? PyUnicode_AsUTF8(text) : NULL;
        if (bytes) result = strdup(bytes);
        Py_XDECREF(text);
        Py_DECREF(error);
    }
    PyErr_Clear();
    return result ? result : strdup("Unknown error");
}

char *fm_python_call(const char *name, int64_t job, const char *text, char **failure) {
    *failure = NULL;
    PyGILState_STATE state = PyGILState_Ensure();
    char *result = NULL;
    PyObject *extract = PyImport_ImportModule("fm_extract");
    PyObject *answer = extract ? PyObject_CallMethod(extract, "call", "sLs", name, (long long)job, text) : NULL;
    const char *bytes = answer && PyUnicode_Check(answer) ? PyUnicode_AsUTF8(answer) : NULL;
    if (bytes) result = strdup(bytes); else *failure = take_error();
    Py_XDECREF(answer);
    Py_XDECREF(extract);
    PyGILState_Release(state);
    return result;
}
