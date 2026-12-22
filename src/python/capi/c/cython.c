/* C API functions that Cython's generated modules call beyond numpy's core: imports
   through `sys.modules` and `__import__`, code that a traceback compiles, keyword checks,
   string helpers and locks. Each follows CPython 3.13's documented behavior, with the
   departures that its comment names. */
#include "Python.h"
#include <math.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

_Noreturn void zembed_rt_abort(const char *message);

/* Returns the builtin `name`, a new reference. */
static PyObject *builtin(const char *name) {
    PyObject *module = PyImport_ImportModule("builtins");
    if (!module)
        return NULL;
    PyObject *f = PyObject_GetAttrString(module, name);
    Py_DECREF(module);
    return f;
}

PyObject *PyImport_GetModuleDict(void) {
    PyObject *modules = PySys_GetObject("modules");
    if (!modules)
        PyErr_SetString(PyExc_RuntimeError, "unable to get sys.modules");
    return modules;
}

PyObject *PyImport_GetModule(PyObject *name) {
    PyObject *modules = PyImport_GetModuleDict();
    if (!modules)
        return NULL;
    PyObject *m = PyObject_GetItem(modules, name);
    if (!m && PyErr_ExceptionMatches(PyExc_KeyError))
        PyErr_Clear();
    return m;
}

PyObject *PyImport_AddModuleRef(const char *name) {
    PyObject *n = PyUnicode_FromString(name);
    if (!n)
        return NULL;
    PyObject *m = PyImport_GetModule(n);
    if (m || PyErr_Occurred()) {
        Py_DECREF(n);
        return m;
    }
    m = PyModule_NewObject(n);
    PyObject *modules = m ? PyImport_GetModuleDict() : NULL;
    if (modules && PyObject_SetItem(modules, n, m) < 0)
        Py_CLEAR(m);
    if (!modules)
        Py_CLEAR(m);
    Py_DECREF(n);
    return m;
}

PyObject *PyImport_ImportModuleLevelObject(PyObject *name, PyObject *globals, PyObject *locals,
                                           PyObject *fromlist, int level) {
    PyObject *import = builtin("__import__");
    if (!import)
        return NULL;
    PyObject *r = PyObject_CallFunction(import, "OOOOi", name, globals ? globals : Py_None,
                                        locals ? locals : Py_None,
                                        fromlist ? fromlist : Py_None, level);
    Py_DECREF(import);
    return r;
}

/* The one interpreter's ID. */
int64_t PyInterpreterState_GetID(PyInterpreterState *interp) {
    (void)interp;
    return 0;
}

/* Compiles through the builtin `compile`, which takes neither the flags nor the
   optimization level, as the interpreter has one of each. */
PyObject *Py_CompileStringExFlags(const char *str, const char *filename, int start,
                                  PyCompilerFlags *flags, int optimize) {
    (void)flags;
    (void)optimize;
    const char *mode = start == Py_eval_input ? "eval" : start == Py_single_input ? "single"
                                                                                  : "exec";
    PyObject *compile = builtin("compile");
    if (!compile)
        return NULL;
    PyObject *r = PyObject_CallFunction(compile, "sss", str, filename, mode);
    Py_DECREF(compile);
    return r;
}

PyObject *PyEval_EvalCode(PyObject *code, PyObject *globals, PyObject *locals) {
    PyObject *eval = builtin("eval");
    if (!eval)
        return NULL;
    PyObject *r = PyObject_CallFunctionObjArgs(eval, code, globals, locals ? locals : globals,
                                               NULL);
    Py_DECREF(eval);
    return r;
}

/* The guest's traceback records Python frames only, so a C frame adds no entry. */
int PyTraceBack_Here(PyFrameObject *frame) {
    (void)frame;
    return 0;
}

int PyArg_ValidateKeywordArguments(PyObject *kwargs) {
    if (!PyDict_Check(kwargs)) {
        PyErr_BadInternalCall();
        return 0;
    }
    Py_ssize_t pos = 0;
    PyObject *key, *value;
    while (PyDict_Next(kwargs, &pos, &key, &value)) {
        if (!PyUnicode_Check(key)) {
            PyErr_SetString(PyExc_TypeError, "keywords must be strings");
            return 0;
        }
    }
    return 1;
}

_Noreturn void _Py_FatalErrorFunc(const char *func, const char *message) {
    (void)func;
    zembed_rt_abort(message);
}

PyObject *PyUnicode_DecodeASCII(const char *s, Py_ssize_t size, const char *errors) {
    return PyUnicode_Decode(s, size, "ascii", errors);
}

Py_ssize_t PyUnicode_FindChar(PyObject *str, Py_UCS4 ch, Py_ssize_t start, Py_ssize_t end,
                              int direction) {
    Py_ssize_t n = PyUnicode_GetLength(str);
    if (n < 0)
        return -2;
    if (start < 0)
        start = start + n < 0 ? 0 : start + n;
    if (end > n)
        end = n;
    if (end < 0)
        end = end + n < 0 ? 0 : end + n;
    for (Py_ssize_t k = 0; k < end - start; k++) {
        Py_ssize_t i = direction > 0 ? start + k : end - 1 - k;
        Py_UCS4 c = PyUnicode_ReadChar(str, i);
        if (c == (Py_UCS4)-1 && PyErr_Occurred())
            return -2;
        if (c == ch)
            return i;
    }
    return -1;
}

PyObject *PyCFunction_GetSelf(PyObject *f) {
    if (!PyCFunction_Check(f)) {
        PyErr_BadInternalCall();
        return NULL;
    }
    return ((PyCFunctionObject *)f)->m_self;
}

PyCFunction PyCFunction_GetFunction(PyObject *f) {
    if (!PyCFunction_Check(f)) {
        PyErr_BadInternalCall();
        return NULL;
    }
    PyMethodDef *ml = ((PyCFunctionObject *)f)->m_ml;
    return ml ? ml->ml_meth : NULL;
}

/* Replaces the contents of the instance dict, which the twin keeps, by `value`'s. */
int PyObject_GenericSetDict(PyObject *o, PyObject *value, void *context) {
    if (!value) {
        PyErr_SetString(PyExc_TypeError, "cannot delete __dict__");
        return -1;
    }
    if (!PyDict_Check(value)) {
        PyErr_Format(PyExc_TypeError, "__dict__ must be set to a dictionary, not a '%.200s'",
                     Py_TYPE(value)->tp_name);
        return -1;
    }
    PyObject *d = PyObject_GenericGetDict(o, context);
    if (!d)
        return -1;
    PyDict_Clear(d);
    int r = PyDict_Update(d, value);
    Py_DECREF(d);
    return r;
}

/* A cell runs on one thread, so a lock is a flag that no other thread waits on. */
PyThread_type_lock PyThread_allocate_lock(void) {
    return calloc(1, sizeof(int));
}

void PyThread_free_lock(PyThread_type_lock lock) {
    free(lock);
}

int PyThread_acquire_lock(PyThread_type_lock lock, int waitflag) {
    (void)waitflag;
    int *held = lock;
    if (*held)
        return 0;
    *held = 1;
    return 1;
}

PyLockStatus PyThread_acquire_lock_timed(PyThread_type_lock lock, long long microseconds,
                                         int intr_flag) {
    (void)microseconds;
    (void)intr_flag;
    return PyThread_acquire_lock(lock, 0) ? PY_LOCK_ACQUIRED : PY_LOCK_FAILURE;
}

void PyThread_release_lock(PyThread_type_lock lock) {
    *(int *)lock = 0;
}

PyObject *PyException_GetArgs(PyObject *e) {
    return PyObject_GetAttrString(e, "args");
}

void PyException_SetArgs(PyObject *e, PyObject *args) {
    if (PyObject_SetAttrString(e, "args", args) < 0)
        PyErr_Clear();
}

/* Sets and frozensets through the guest's classes and methods, since their mirrors hold
   no hash table that C could read. */
static PyObject *new_set(PyTypeObject *type, PyObject *iterable) {
    if (!iterable)
        return PyObject_CallNoArgs((PyObject *)type);
    return PyObject_CallOneArg((PyObject *)type, iterable);
}

PyObject *PySet_New(PyObject *iterable) {
    return new_set(&PySet_Type, iterable);
}

PyObject *PyFrozenSet_New(PyObject *iterable) {
    return new_set(&PyFrozenSet_Type, iterable);
}

/* Calls `set.name(s, key)` and returns 0, or -1 with the error set. The format "(O)" keeps
   a tuple key one argument, where "O" would spread its items. */
static int set_call(PyObject *s, const char *name, PyObject *key) {
    PyObject *r = PyObject_CallMethod(s, name, "(O)", key);
    if (!r)
        return -1;
    Py_DECREF(r);
    return 0;
}

int zembed_frozenset_add(PyObject *s, PyObject *key);

/* A frozenset takes the key in place, since C fills a new one before it escapes. */
int PySet_Add(PyObject *s, PyObject *key) {
    if (PyObject_TypeCheck(s, &PyFrozenSet_Type))
        return zembed_frozenset_add(s, key);
    return set_call(s, "add", key);
}

int PySet_Contains(PyObject *s, PyObject *key) {
    return PySequence_Contains(s, key);
}

int PySet_Discard(PyObject *s, PyObject *key) {
    int found = PySequence_Contains(s, key);
    if (found <= 0)
        return found;
    return set_call(s, "discard", key) < 0 ? -1 : 1;
}

PyObject *PySet_Pop(PyObject *s) {
    return PyObject_CallMethod(s, "pop", NULL);
}

Py_ssize_t PySet_Size(PyObject *s) {
    return PyObject_Size(s);
}

/* Formats with the C library's printf in the C locale. Code 'r' is the shortest repr,
   which the guest's float computes. */
char *PyOS_double_to_string(double val, char format_code, int precision, int flags,
                            int *type) {
    if (type)
        *type = isnan(val) ? Py_DTST_NAN : isinf(val) ? Py_DTST_INFINITE : Py_DTST_FINITE;
    char buf[512];
    if (format_code == 'r') {
        PyObject *f = PyFloat_FromDouble(val);
        PyObject *r = f ? PyObject_Repr(f) : NULL;
        Py_XDECREF(f);
        const char *text = r ? PyUnicode_AsUTF8(r) : NULL;
        if (!text) {
            Py_XDECREF(r);
            return NULL;
        }
        snprintf(buf, sizeof buf, "%s%s", (flags & Py_DTSF_SIGN) && val >= 0 ? "+" : "", text);
        Py_DECREF(r);
    } else {
        char spec[16];
        snprintf(spec, sizeof spec, "%%%s%s.%d%c", (flags & Py_DTSF_SIGN) ? "+" : "",
                 (flags & Py_DTSF_ALT) ? "#" : "", precision, format_code);
        snprintf(buf, sizeof buf, spec, val);
        if ((flags & Py_DTSF_ADD_DOT_0) && isfinite(val) && !strpbrk(buf, ".eE"))
            strncat(buf, ".0", sizeof buf - strlen(buf) - 1);
    }
    size_t n = strlen(buf) + 1;
    char *out = PyMem_Malloc(n);
    if (!out) {
        PyErr_NoMemory();
        return NULL;
    }
    memcpy(out, buf, n);
    return out;
}

/* The module of `def` that `sys.modules` holds under its name, a borrowed reference that
   `sys.modules` keeps. */
PyObject *PyState_FindModule(PyModuleDef *def) {
    if (!def || !def->m_name)
        return NULL;
    PyObject *modules = PyImport_GetModuleDict();
    if (!modules)
        return NULL;
    PyObject *m = PyDict_GetItemString(modules, def->m_name);
    if (m && PyModule_GetDef(m) != def)
        return NULL;
    return m;
}

/* The locale's encoding is UTF-8 with surrogateescape, as the interpreter's file system
   encoding is. */
PyObject *PyUnicode_DecodeLocale(const char *str, const char *errors) {
    return PyUnicode_DecodeUTF8(str, (Py_ssize_t)strlen(str), errors ? errors : "surrogateescape");
}

PyObject *PyUnicode_EncodeLocale(PyObject *unicode, const char *errors) {
    return PyUnicode_AsEncodedString(unicode, "utf-8", errors ? errors : "surrogateescape");
}

Py_ssize_t PyUnicode_Find(PyObject *str, PyObject *substr, Py_ssize_t start, Py_ssize_t end,
                          int direction) {
    PyObject *r = PyObject_CallMethod(str, direction > 0 ? "find" : "rfind", "Onn", substr,
                                      start, end);
    if (!r)
        return -2;
    Py_ssize_t i = PyLong_AsSsize_t(r);
    Py_DECREF(r);
    return i == -1 && PyErr_Occurred() ? -2 : i;
}

PyObject *PyUnicode_FromWideChar(const wchar_t *w, Py_ssize_t size) {
    if (size == -1)
        size = (Py_ssize_t)wcslen(w);
    if (sizeof(wchar_t) == 4)
        return PyUnicode_FromKindAndData(PyUnicode_4BYTE_KIND, w, size);
    return PyUnicode_FromKindAndData(PyUnicode_2BYTE_KIND, w, size);
}

/* Weak references through the guest's `weakref.ref`. */
PyObject *PyWeakref_NewRef(PyObject *ob, PyObject *callback) {
    PyObject *module = PyImport_ImportModule("weakref");
    if (!module)
        return NULL;
    PyObject *ref = PyObject_GetAttrString(module, "ref");
    Py_DECREF(module);
    if (!ref)
        return NULL;
    PyObject *r = callback && callback != Py_None
                      ? PyObject_CallFunctionObjArgs(ref, ob, callback, NULL)
                      : PyObject_CallOneArg(ref, ob);
    Py_DECREF(ref);
    return r;
}

int PyWeakref_GetRef(PyObject *ref, PyObject **pobj) {
    PyObject *o = PyObject_CallNoArgs(ref);
    if (!o) {
        *pobj = NULL;
        return -1;
    }
    if (o == Py_None) {
        Py_DECREF(o);
        *pobj = NULL;
        return 0;
    }
    *pobj = o;
    return 1;
}

/* The sizes and offsets of a type's struct, which `__basicsize__`, `__itemsize__`,
   `__dictoffset__` and `__weaklistoffset__` report, as Cython's type checks read them. */
static PyObject *type_sizes(PyObject *self, PyObject *cls) {
    (void)self;
    if (!PyType_Check(cls)) {
        PyErr_SetString(PyExc_TypeError, "type_sizes needs a type");
        return NULL;
    }
    PyTypeObject *t = (PyTypeObject *)cls;
    Py_ssize_t dictoffset = t->tp_dictoffset;
    /* A class keeps its dict in `tp_dict`, which Cython reads through this offset. */
    if (dictoffset == 0 && PyType_IsSubtype(t, &PyType_Type))
        dictoffset = offsetof(PyTypeObject, tp_dict);
    return Py_BuildValue("nnnn", t->tp_basicsize, t->tp_itemsize, dictoffset,
                         t->tp_weaklistoffset);
}

/* The C functions the bridge's Python helpers call, which the bridge binds into their
   module when it starts. */
PyMethodDef zembed_helper_methods[] = {
    {"type_sizes", type_sizes, METH_O, NULL},
    {NULL, NULL, 0, NULL},
};
