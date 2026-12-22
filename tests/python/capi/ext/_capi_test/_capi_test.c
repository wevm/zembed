/* The C API bridge's test extension (MIT OR Apache-2.0). Every function exercises one part
   of the C API that a real extension uses, and builds the same against CPython, whose
   output the cases in tests/python/capi/cases record. */
#define PY_SSIZE_T_CLEAN
#include <Python.h>
#include <datetime.h>
#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static PyObject *CapiError;

/* The module's state: what each machine's copy of the module keeps apart. */
typedef struct {
    PyObject *held;
    long ticks;
    long freed;
} State;

static State *state_of(PyObject *module) {
    return (State *)PyModule_GetState(module);
}

/* Module functions, one per calling convention. */

static PyObject *version(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    return PyUnicode_FromString("capi-test 1");
}

static PyObject *double_it(PyObject *module, PyObject *arg) {
    (void)module;
    return PyNumber_Add(arg, arg);
}

static PyObject *add(PyObject *module, PyObject *args) {
    long a, b;
    (void)module;
    if (!PyArg_ParseTuple(args, "ll:add", &a, &b))
        return NULL;
    return PyLong_FromLong(a + b);
}

static PyObject *greet(PyObject *module, PyObject *args, PyObject *kwargs) {
    static char *keywords[] = {"name", "greeting", "times", NULL};
    const char *name;
    const char *greeting = "Hello";
    int times = 1;
    (void)module;
    if (!PyArg_ParseTupleAndKeywords(args, kwargs, "s|si:greet", keywords, &name, &greeting, &times))
        return NULL;
    PyObject *list = PyList_New(0);
    if (!list)
        return NULL;
    for (int i = 0; i < times; i++) {
        PyObject *line = PyUnicode_FromFormat("%s, %s! (%d)", greeting, name, i + 1);
        if (!line || PyList_Append(list, line) < 0) {
            Py_XDECREF(line);
            Py_DECREF(list);
            return NULL;
        }
        Py_DECREF(line);
    }
    return list;
}

static PyObject *sum_fast(PyObject *module, PyObject *const *args, Py_ssize_t nargs) {
    long long total = 0;
    (void)module;
    for (Py_ssize_t i = 0; i < nargs; i++) {
        long long v = PyLong_AsLongLong(args[i]);
        if (v == -1 && PyErr_Occurred())
            return NULL;
        total += v;
    }
    return PyLong_FromLongLong(total);
}

static PyObject *kw_fast(PyObject *module, PyObject *const *args, Py_ssize_t nargs, PyObject *kwnames) {
    (void)module;
    Py_ssize_t nkw = kwnames ? PyTuple_GET_SIZE(kwnames) : 0;
    PyObject *kw = PyDict_New();
    if (!kw)
        return NULL;
    for (Py_ssize_t i = 0; i < nkw; i++) {
        if (PyDict_SetItem(kw, PyTuple_GET_ITEM(kwnames, i), args[nargs + i]) < 0) {
            Py_DECREF(kw);
            return NULL;
        }
    }
    return Py_BuildValue("nN", nargs, kw);
}

/* Values in both directions. */

static PyObject *build(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    return Py_BuildValue("(iIs#y#dO{s:i,s:(ii)}[l,z,N])", -7, 7u, "hello", (Py_ssize_t)3, "abc",
                         (Py_ssize_t)2, 2.5, Py_None, "one", 1, "pair", 2, 3, 123456789L, NULL,
                         PyFloat_FromDouble(0.125));
}

static PyObject *parse_all(PyObject *module, PyObject *args) {
    int i;
    double d;
    const char *s;
    const char *y;
    Py_ssize_t ylen;
    PyObject *o;
    int flag = 0;
    (void)module;
    if (!PyArg_ParseTuple(args, "idsy#O|p:parse_all", &i, &d, &s, &y, &ylen, &o, &flag))
        return NULL;
    return Py_BuildValue("(idsy#Oi)", i * 2, d / 2, s, y, ylen, o, flag);
}

static PyObject *describe(PyObject *module, PyObject *arg) {
    (void)module;
    if (PyBool_Check(arg))
        return PyUnicode_FromFormat("bool %d", arg == Py_True);
    if (PyLong_Check(arg)) {
        int overflow = 0;
        long long v = PyLong_AsLongLongAndOverflow(arg, &overflow);
        if (overflow)
            return PyUnicode_FromFormat("int overflow %d", overflow);
        return PyUnicode_FromFormat("int %lld", v);
    }
    if (PyFloat_Check(arg)) {
        char buf[64];
        PyOS_snprintf(buf, sizeof buf, "%.3f", PyFloat_AsDouble(arg));
        return PyUnicode_FromFormat("float %s", buf);
    }
    if (PyUnicode_Check(arg)) {
        Py_ssize_t size;
        const char *utf8 = PyUnicode_AsUTF8AndSize(arg, &size);
        if (!utf8)
            return NULL;
        return PyUnicode_FromFormat("str %zd chars %zd bytes '%s'", PyUnicode_GetLength(arg), size, utf8);
    }
    if (PyBytes_Check(arg))
        return PyUnicode_FromFormat("bytes %zd '%s'", PyBytes_GET_SIZE(arg), PyBytes_AS_STRING(arg));
    if (PyTuple_Check(arg))
        return PyUnicode_FromFormat("tuple %zd first %R", PyTuple_GET_SIZE(arg),
                                    PyTuple_GET_SIZE(arg) ? PyTuple_GET_ITEM(arg, 0) : Py_None);
    if (PyList_Check(arg)) {
        if (PyList_Append(arg, Py_Ellipsis) < 0)
            return NULL;
        return PyUnicode_FromFormat("list now %zd last %R", PyList_GET_SIZE(arg),
                                    PyList_GET_ITEM(arg, PyList_GET_SIZE(arg) - 1));
    }
    if (PyDict_Check(arg)) {
        Py_ssize_t pos = 0;
        PyObject *key, *value;
        long total = 0;
        while (PyDict_Next(arg, &pos, &key, &value)) {
            long v = PyLong_AsLong(value);
            if (v == -1 && PyErr_Occurred())
                return NULL;
            total += v;
        }
        return PyUnicode_FromFormat("dict %zd total %ld", PyDict_Size(arg), total);
    }
    return PyUnicode_FromFormat("other %s", Py_TYPE(arg)->tp_name);
}

static PyObject *make_containers(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    PyObject *inner = Py_BuildValue("[i[i[i]]]", 1, 2, 3);
    if (!inner)
        return NULL;
    PyObject *nested = PyDict_New();
    if (!nested || PyDict_SetItemString(nested, "k", inner) < 0) {
        Py_DECREF(inner);
        Py_XDECREF(nested);
        return NULL;
    }
    Py_DECREF(inner);
    PyObject *t = PyTuple_New(3);
    if (!t) {
        Py_DECREF(nested);
        return NULL;
    }
    PyTuple_SET_ITEM(t, 0, PyLong_FromLong(1));
    PyTuple_SET_ITEM(t, 1, PyFloat_FromDouble(2.5));
    PyTuple_SET_ITEM(t, 2, PyUnicode_FromStringAndSize("x\xc3\xa9", 3));
    PyObject *l = PyList_New(3);
    PyList_SET_ITEM(l, 0, PyBytes_FromStringAndSize("ab", 2));
    PyList_SET_ITEM(l, 1, Py_NewRef(Py_None));
    PyList_SET_ITEM(l, 2, Py_NewRef(Py_True));
    return Py_BuildValue("{s:N,s:N,s:N,s:L}", "t", t, "l", l, "nested", nested, "big", 1LL << 40);
}

static PyObject *big_numbers(PyObject *module, PyObject *arg) {
    (void)module;
    unsigned long long low = PyLong_AsUnsignedLongLongMask(arg);
    PyObject *neg = PyNumber_Negative(arg);
    if (!neg)
        return NULL;
    PyObject *squared = PyNumber_Multiply(arg, arg);
    if (!squared) {
        Py_DECREF(neg);
        return NULL;
    }
    return Py_BuildValue("(KNN)", low, neg, squared);
}

/* Exceptions. */

static PyObject *raise_value(PyObject *module, PyObject *arg) {
    (void)module;
    const char *msg = PyUnicode_AsUTF8(arg);
    if (!msg)
        return NULL;
    PyErr_SetString(PyExc_ValueError, msg);
    return NULL;
}

static PyObject *raise_custom(PyObject *module, PyObject *arg) {
    (void)module;
    PyErr_Format(CapiError, "custom failure %S", arg);
    return NULL;
}

static PyObject *catch_call(PyObject *module, PyObject *callable) {
    (void)module;
    PyObject *result = PyObject_CallNoArgs(callable);
    if (result)
        return Py_BuildValue("(sN)", "returned", result);
    if (!PyErr_ExceptionMatches(PyExc_ArithmeticError))
        return NULL;
    PyObject *exc = PyErr_GetRaisedException();
    PyObject *text = PyObject_Str(exc);
    PyObject *out = Py_BuildValue("(ssN)", "caught", Py_TYPE(exc)->tp_name, text);
    Py_DECREF(exc);
    return out;
}

static PyObject *call_with(PyObject *module, PyObject *args) {
    PyObject *callable, *arg;
    (void)module;
    if (!PyArg_UnpackTuple(args, "call_with", 2, 2, &callable, &arg))
        return NULL;
    return PyObject_CallFunctionObjArgs(callable, arg, NULL);
}

/* Callbacks that allocate, and an object C holds across collections. */

static PyObject *map_calls(PyObject *module, PyObject *args) {
    PyObject *callable;
    Py_ssize_t n;
    (void)module;
    if (!PyArg_ParseTuple(args, "On", &callable, &n))
        return NULL;
    PyObject *out = PyList_New(0);
    if (!out)
        return NULL;
    for (Py_ssize_t i = 0; i < n; i++) {
        PyObject *r = PyObject_CallFunction(callable, "n", i);
        if (!r || PyList_Append(out, r) < 0) {
            Py_XDECREF(r);
            Py_DECREF(out);
            return NULL;
        }
        Py_DECREF(r);
    }
    return out;
}

static PyObject *hold(PyObject *module, PyObject *arg) {
    Py_XSETREF(state_of(module)->held, Py_NewRef(arg));
    Py_RETURN_NONE;
}

static PyObject *held(PyObject *module, PyObject *unused) {
    (void)unused;
    State *state = state_of(module);
    if (!state->held)
        Py_RETURN_NONE;
    return Py_NewRef(state->held);
}

/* A count of its own calls, so a caller sees a call the bridge repeated. */
static PyObject *tick(PyObject *module, PyObject *unused) {
    (void)unused;
    return PyLong_FromLong(++state_of(module)->ticks);
}

static PyObject *release(PyObject *module, PyObject *unused) {
    (void)unused;
    Py_CLEAR(state_of(module)->held);
    Py_RETURN_NONE;
}

/* Capsules: a pointer with a name and a context, and a destructor that counts its calls in
   the module state the context names. */
static const long capsule_values[] = {7, 11};

static void capsule_freed(PyObject *capsule) {
    State *state = PyCapsule_GetContext(capsule);
    if (state)
        state->freed++;
}

static PyObject *capsule(PyObject *module, PyObject *arg) {
    long which = PyLong_AsLong(arg);
    if (which == -1 && PyErr_Occurred())
        return NULL;
    PyObject *c = PyCapsule_New((void *)&capsule_values[which & 1], "_capi_test.value", capsule_freed);
    if (c && PyCapsule_SetContext(c, state_of(module)) < 0)
        Py_CLEAR(c);
    return c;
}

static PyObject *capsule_read(PyObject *module, PyObject *arg) {
    (void)module;
    const long *p = PyCapsule_GetPointer(arg, "_capi_test.value");
    if (!p)
        return NULL;
    return Py_BuildValue("(lsii)", *p, PyCapsule_GetName(arg), PyCapsule_IsValid(arg, "_capi_test.value"),
                         PyCapsule_IsValid(arg, "_capi_test.other"));
}

static PyObject *capsule_rename(PyObject *module, PyObject *arg) {
    (void)module;
    if (PyCapsule_SetPointer(arg, (void *)&capsule_values[1]) < 0 ||
        PyCapsule_SetName(arg, "_capi_test.other") < 0)
        return NULL;
    const long *p = PyCapsule_GetPointer(arg, "_capi_test.other");
    return p ? PyLong_FromLong(*p) : NULL;
}

static PyObject *capsule_import(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    const long *p = PyCapsule_Import("_capi_test.CAPSULE", 0);
    return p ? PyLong_FromLong(*p) : NULL;
}

static PyObject *freed(PyObject *module, PyObject *unused) {
    (void)unused;
    return PyLong_FromLong(state_of(module)->freed);
}

/* Number parsing as the C library would do it, and the constructors that call guest types. */
static PyObject *parse_int(PyObject *module, PyObject *args) {
    const char *text;
    int base;
    (void)module;
    if (!PyArg_ParseTuple(args, "si", &text, &base))
        return NULL;
    char *end;
    errno = 0;
    long value = PyOS_strtol(text, &end, base);
    int range = errno == ERANGE;
    errno = 0;
    unsigned long u = PyOS_strtoul(text, NULL, base);
    return Py_BuildValue("(lnik)", value, (Py_ssize_t)(end - text), range, u);
}

static PyObject *parse_float(PyObject *module, PyObject *args) {
    const char *text;
    int whole;
    (void)module;
    if (!PyArg_ParseTuple(args, "sp", &text, &whole))
        return NULL;
    char *end;
    double x = PyOS_string_to_double(text, whole ? NULL : &end, whole ? PyExc_OverflowError : NULL);
    if (x == -1.0 && PyErr_Occurred())
        return NULL;
    if (whole)
        return PyFloat_FromDouble(x);
    return Py_BuildValue("(dn)", x, (Py_ssize_t)(end - text));
}

static PyObject *numbers(PyObject *module, PyObject *arg) {
    (void)module;
    Py_complex c = PyComplex_AsCComplex(arg);
    if (c.real == -1.0 && PyErr_Occurred())
        return NULL;
    c.imag *= 2;
    PyObject *twice = PyComplex_FromCComplex(c);
    PyObject *sign = PyLong_Check(arg) ? PyLong_FromLong(_PyLong_Sign(arg)) : Py_NewRef(Py_None);
    PyObject *hash = PyFloat_Check(arg) ? PyLong_FromSsize_t(_Py_HashDouble(arg, PyFloat_AsDouble(arg)) ==
                                                             PyObject_Hash(arg))
                                        : Py_NewRef(Py_None);
    return Py_BuildValue("(NNN)", twice, sign, hash);
}

static PyObject *from_text(PyObject *module, PyObject *args) {
    PyObject *text;
    int base;
    (void)module;
    if (!PyArg_ParseTuple(args, "Ui", &text, &base))
        return NULL;
    return PyLong_FromUnicodeObject(text, base);
}

static PyObject *errno_error(PyObject *module, PyObject *arg) {
    (void)module;
    errno = (int)PyLong_AsLong(arg);
    return PyErr_SetFromErrno(PyExc_OSError);
}

static PyObject *wrap(PyObject *module, PyObject *args) {
    PyObject *func, *self, *origin, *params, *buffer;
    (void)module;
    if (!PyArg_ParseTuple(args, "OOOOO", &func, &self, &origin, &params, &buffer))
        return NULL;
    PyObject *method = PyMethod_New(func, self);
    PyObject *alias = Py_GenericAlias(origin, params);
    PyObject *view = PyMemoryView_FromObject(buffer);
    return Py_BuildValue("(NNN)", method, alias, view);
}

static PyObject *file_descriptor(PyObject *module, PyObject *arg) {
    (void)module;
    int fd = PyObject_AsFileDescriptor(arg);
    return fd < 0 ? NULL : PyLong_FromLong(fd);
}

/* Print through the C API, then flush the C stream so the order matches the guest's. */
static PyObject *print_object(PyObject *module, PyObject *args) {
    PyObject *o;
    int raw;
    (void)module;
    if (!PyArg_ParseTuple(args, "Op", &o, &raw))
        return NULL;
    int failed = PyObject_Print(o, stdout, raw ? Py_PRINT_RAW : 0);
    fflush(stdout);
    if (failed < 0)
        return NULL;
    Py_RETURN_NONE;
}

/* A context variable: its value before and after a set, and through a default. */
static PyObject *context_var(PyObject *module, PyObject *arg) {
    (void)module;
    PyObject *var = PyContextVar_New("_capi_test.var", NULL);
    if (!var)
        return NULL;
    PyObject *before, *fallback, *after;
    if (PyContextVar_Get(var, NULL, &before) < 0 || PyContextVar_Get(var, arg, &fallback) < 0) {
        Py_DECREF(var);
        return NULL;
    }
    PyObject *token = PyContextVar_Set(var, arg);
    if (!token || PyContextVar_Get(var, NULL, &after) < 0) {
        Py_XDECREF(token);
        Py_DECREF(var);
        return NULL;
    }
    Py_DECREF(token);
    Py_DECREF(var);
    return Py_BuildValue("(ONN)", before ? Py_True : Py_False, fallback, after);
}

/* The C runtime's host hooks: files, the standard streams, the clock and abort. */

/* A METH_NOARGS function declared with one parameter, as many extensions write them. Wasm
   calls it with the one parameter its type declares. */
static PyObject *noargs_one(PyObject *module) {
    (void)module;
    return PyUnicode_FromString("one parameter");
}

/* Writes, appends, overwrites one byte and reads back a file through stdio. */
static PyObject *file_round_trip(PyObject *module, PyObject *arg) {
    (void)module;
    const char *path = PyUnicode_AsUTF8(arg);
    if (!path)
        return NULL;
    FILE *f = fopen(path, "w");
    if (!f)
        return PyErr_SetFromErrno(PyExc_OSError);
    fprintf(f, "line %d\n", 1);
    fputs("line 2\n", f);
    fclose(f);
    f = fopen(path, "a");
    if (!f)
        return PyErr_SetFromErrno(PyExc_OSError);
    fputs("line 3\n", f);
    fclose(f);
    f = fopen(path, "r+");
    if (!f)
        return PyErr_SetFromErrno(PyExc_OSError);
    char buf[64] = {0};
    size_t n = fread(buf, 1, sizeof buf - 1, f);
    fseek(f, 5, SEEK_SET);
    fputc('X', f);
    fseek(f, -2, SEEK_END);
    long near_end = ftell(f);
    int last = fgetc(f);
    fclose(f);
    errno = 0;
    FILE *missing = fopen("no-such-dir/no-such-file", "r");
    int missing_errno = errno;
    if (missing)
        fclose(missing);
    return Py_BuildValue("(s#lci)", buf, (Py_ssize_t)n, near_end, last, missing_errno == ENOENT);
}

/* Prints a line on C's stdout. */
static PyObject *c_print(PyObject *module, PyObject *arg) {
    (void)module;
    const char *text = PyUnicode_AsUTF8(arg);
    if (!text)
        return NULL;
    printf("C says %s (%d)\n", text, (int)strlen(text));
    fflush(stdout);
    Py_RETURN_NONE;
}

/* Prints a line on C's stderr. */
static PyObject *c_warn(PyObject *module, PyObject *arg) {
    (void)module;
    const char *text = PyUnicode_AsUTF8(arg);
    if (!text)
        return NULL;
    fprintf(stderr, "C warns %s\n", text);
    fflush(stderr);
    Py_RETURN_NONE;
}

/* Reads at most n bytes of stdin through stdio. */
static PyObject *c_read_stdin(PyObject *module, PyObject *arg) {
    (void)module;
    char buf[256];
    long n = PyLong_AsLong(arg);
    if (n < 0 || n > (long)sizeof buf)
        n = sizeof buf;
    size_t got = fread(buf, 1, (size_t)n, stdin);
    return PyBytes_FromStringAndSize(buf, (Py_ssize_t)got);
}

/* Whether the wall clock reads a time after 2023, and the monotonic clock never goes back. */
static PyObject *c_clock(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    struct timespec first, second;
    time_t now = time(NULL);
    clock_gettime(CLOCK_MONOTONIC, &first);
    clock_gettime(CLOCK_MONOTONIC, &second);
    int forward = second.tv_sec > first.tv_sec ||
        (second.tv_sec == first.tv_sec && second.tv_nsec >= first.tv_nsec);
    return Py_BuildValue("(ii)", now > 1700000000, forward);
}

/* Calls abort(), which ends a CPython process. */
static PyObject *c_abort(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    abort();
}

/* Calls a callable, drops any error it raised, then calls abort(). */
static PyObject *c_abort_after(PyObject *module, PyObject *callable) {
    (void)module;
    PyObject *result = PyObject_CallNoArgs(callable);
    Py_XDECREF(result);
    PyErr_Clear();
    abort();
}

/* A text a constructor allocates as the extension loads, before any interpreter runs, as
   C++ globals do. */
static char *loaded;

__attribute__((constructor)) static void load_text(void) {
    loaded = malloc(8);
    if (loaded)
        memcpy(loaded, "loaded", 7);
}

static PyObject *loaded_text(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    if (!loaded)
        Py_RETURN_NONE;
    char *grown = realloc(loaded, 16);
    if (!grown)
        return PyErr_NoMemory();
    loaded = grown;
    strcat(loaded, " once");
    PyObject *text = PyUnicode_FromString(loaded);
    free(loaded);
    loaded = NULL;
    return text;
}

/* Values built through the datetime module's C API capsule, and its type checks. */
static PyObject *datetime_api(PyObject *module, PyObject *arg) {
    (void)module;
    PyDateTime_IMPORT;
    if (!PyDateTimeAPI)
        return NULL;
    PyObject *date = PyDate_FromDate(2024, 2, 29);
    PyObject *moment = PyDateTimeAPI->DateTime_FromDateAndTime(
        2024, 2, 29, 13, 45, 30, 250, PyDateTimeAPI->TimeZone_UTC, PyDateTimeAPI->DateTimeType);
    PyObject *delta = PyDelta_FromDSU(1, 30, 5);
    PyObject *clock = PyTime_FromTime(7, 8, 9, 10);
    if (!date || !moment || !delta || !clock)
        return NULL;
    PyObject *checks = Py_BuildValue("(iiiiii)", PyDate_Check(date), PyDate_Check(moment),
                                     PyDateTime_Check(date), PyDelta_Check(delta),
                                     PyTime_Check(clock), PyDate_Check(arg));
    return Py_BuildValue("(NNNNN)", date, moment, delta, clock, checks);
}

/* Which code points Py_UNICODE_ISSPACE counts as whitespace, inline for ASCII. */
static PyObject *is_space(PyObject *module, PyObject *arg) {
    (void)module;
    if (!PyUnicode_Check(arg))
        return PyErr_Format(PyExc_TypeError, "expected str");
    Py_ssize_t n = PyUnicode_GetLength(arg);
    PyObject *out = PyTuple_New(n);
    if (!out)
        return NULL;
    for (Py_ssize_t i = 0; i < n; i++)
        PyTuple_SET_ITEM(out, i, PyBool_FromLong(Py_UNICODE_ISSPACE(PyUnicode_READ_CHAR(arg, i))));
    return out;
}

/* The length of an object's buffer through a memoryview made in C. */
/* Stores a new dict in `owner`, keeps only the pointer the owner lends, then fills it, as a
   registry kept in a static does. */
static PyObject *registry(PyObject *module, PyObject *owner) {
    (void)module;
    PyObject *reg = PyDict_New();
    if (reg == NULL)
        return NULL;
    int err = PyDict_SetItemString(owner, "registry", reg);
    Py_DECREF(reg);
    if (err != 0)
        return NULL;
    for (int i = 0; i < 4; i++) {
        PyObject *name = PyUnicode_FromFormat("entry%d", i);
        if (name == NULL)
            return NULL;
        PyObject *found = PyDict_GetItem(reg, name);
        if (found == NULL && PyErr_Occurred()) {
            Py_DECREF(name);
            return NULL;
        }
        err = PyDict_SetItem(reg, name, name);
        Py_DECREF(name);
        if (err != 0)
            return NULL;
    }
    return PyBool_FromLong(PyErr_Occurred() == NULL);
}

/* The definition behind a builtin function or a descriptor, read from the object's struct
   as numpy's add_docstring does. */
static PyObject *method_def(PyObject *module, PyObject *callable) {
    (void)module;
    PyMethodDef *def = NULL;
    if (Py_TYPE(callable) == &PyCFunction_Type)
        def = ((PyCFunctionObject *)callable)->m_ml;
    else if (Py_TYPE(callable) == &PyMethodDescr_Type)
        def = ((PyMethodDescrObject *)callable)->d_method;
    else if (Py_TYPE(callable) == &PyGetSetDescr_Type) {
        PyGetSetDef *getset = ((PyGetSetDescrObject *)callable)->d_getset;
        return Py_BuildValue("(ssO)", "getset", getset->name, PyDescr_TYPE(callable));
    } else if (Py_TYPE(callable) == &PyMemberDescr_Type) {
        PyMemberDef *member = ((PyMemberDescrObject *)callable)->d_member;
        return Py_BuildValue("(ssi)", "member", member->name, member->type);
    } else
        Py_RETURN_NONE;
    if (def == NULL)
        return PyUnicode_FromString("no definition");
    return Py_BuildValue("(si)", def->ml_name, def->ml_flags & (METH_O | METH_NOARGS));
}

/* Whether the thread state names the main interpreter, as numpy's reload guard checks. */
static PyObject *main_interpreter(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    PyInterpreterState *main = PyInterpreterState_Main();
    return Py_BuildValue("(OO)", PyThreadState_Get()->interp == main ? Py_True : Py_False,
                         PyInterpreterState_Get() == main ? Py_True : Py_False);
}

/* Stores a new tuple through PyDict_SetDefaultRef with no result, keeps only its pointer,
   then reads it after other objects come and go, as numpy's dispatch cache does. */
static PyObject *kept_default(PyObject *module, PyObject *owner) {
    (void)module;
    PyObject *entry = Py_BuildValue("(si)", "entry", 7);
    if (entry == NULL)
        return NULL;
    int found = PyDict_SetDefaultRef(owner, Py_None, entry, NULL);
    Py_DECREF(entry);
    if (found < 0)
        return NULL;
    for (int i = 0; i < 4; i++) {
        PyObject *churn = Py_BuildValue("(ii)", i, i);
        if (churn == NULL)
            return NULL;
        Py_DECREF(churn);
    }
    return Py_NewRef(PyTuple_GET_ITEM(entry, 0));
}

static PyObject *view_len(PyObject *module, PyObject *arg) {
    (void)module;
    PyObject *view = PyMemoryView_FromObject(arg);
    if (!view)
        return NULL;
    Py_ssize_t len = PyMemoryView_GET_BUFFER(view)->len;
    Py_DECREF(view);
    return PyLong_FromSsize_t(len);
}

/* The length of a memoryview's buffer that Python passed to C. */
static PyObject *passed_view_len(PyObject *module, PyObject *arg) {
    (void)module;
    if (!PyMemoryView_Check(arg))
        return PyErr_Format(PyExc_TypeError, "expected memoryview");
    return PyLong_FromSsize_t(PyMemoryView_GET_BUFFER(arg)->len);
}

/* The sum of the bytes `arg` exports, as numpy's frombuffer reads them after the release. */
static PyObject *buffer_sum(PyObject *module, PyObject *arg) {
    (void)module;
    Py_buffer view;
    if (PyObject_GetBuffer(arg, &view, PyBUF_SIMPLE) < 0)
        return NULL;
    const unsigned char *data = view.buf;
    Py_ssize_t len = view.len;
    int readonly = view.readonly;
    PyBuffer_Release(&view);
    long sum = 0;
    for (Py_ssize_t i = 0; i < len; i++)
        sum += data[i];
    return Py_BuildValue("lni", sum, len, readonly);
}

/* A bytearray's first byte and size through the macros that read its struct. */
static PyObject *bytearray_head(PyObject *module, PyObject *arg) {
    (void)module;
    if (!PyByteArray_Check(arg))
        return PyErr_Format(PyExc_TypeError, "expected bytearray");
    Py_ssize_t n = PyByteArray_GET_SIZE(arg);
    int head = n ? (unsigned char)PyByteArray_AS_STRING(arg)[0] : -1;
    return Py_BuildValue("in", head, PyByteArray_Size(arg));
}

#include "fuzz.inc"
#include "cython.inc"
#include "datetimes.inc"

static PyMethodDef module_methods[] = {
    {"version", version, METH_NOARGS, "Return the extension's version."},
    {"double_it", double_it, METH_O, NULL},
    {"add", add, METH_VARARGS, NULL},
    {"greet", (PyCFunction)(void (*)(void))greet, METH_VARARGS | METH_KEYWORDS, NULL},
    {"sum_fast", (PyCFunction)(void (*)(void))sum_fast, METH_FASTCALL, NULL},
    {"kw_fast", (PyCFunction)(void (*)(void))kw_fast, METH_FASTCALL | METH_KEYWORDS, NULL},
    {"build", build, METH_NOARGS, NULL},
    {"parse_all", parse_all, METH_VARARGS, NULL},
    {"describe", describe, METH_O, NULL},
    {"make_containers", make_containers, METH_NOARGS, NULL},
    {"big_numbers", big_numbers, METH_O, NULL},
    {"raise_value", raise_value, METH_O, NULL},
    {"raise_custom", raise_custom, METH_O, NULL},
    {"catch_call", catch_call, METH_O, NULL},
    {"call_with", call_with, METH_VARARGS, NULL},
    {"map_calls", map_calls, METH_VARARGS, NULL},
    {"hold", hold, METH_O, NULL},
    {"held", held, METH_NOARGS, NULL},
    {"release", release, METH_NOARGS, NULL},
    {"tick", tick, METH_NOARGS, NULL},
    {"capsule", capsule, METH_O, NULL},
    {"capsule_read", capsule_read, METH_O, NULL},
    {"capsule_rename", capsule_rename, METH_O, NULL},
    {"capsule_import", capsule_import, METH_NOARGS, NULL},
    {"freed", freed, METH_NOARGS, NULL},
    {"parse_int", parse_int, METH_VARARGS, NULL},
    {"parse_float", parse_float, METH_VARARGS, NULL},
    {"numbers", numbers, METH_O, NULL},
    {"from_text", from_text, METH_VARARGS, NULL},
    {"errno_error", errno_error, METH_O, NULL},
    {"wrap", wrap, METH_VARARGS, NULL},
    {"file_descriptor", file_descriptor, METH_O, NULL},
    {"context_var", context_var, METH_O, NULL},
    {"print_object", print_object, METH_VARARGS, NULL},
    {"noargs_one", (PyCFunction)(void (*)(void))noargs_one, METH_NOARGS, NULL},
    {"file_round_trip", file_round_trip, METH_O, NULL},
    {"c_print", c_print, METH_O, NULL},
    {"c_warn", c_warn, METH_O, NULL},
    {"c_read_stdin", c_read_stdin, METH_O, NULL},
    {"c_clock", c_clock, METH_NOARGS, NULL},
    {"c_abort", c_abort, METH_NOARGS, NULL},
    {"c_abort_after", c_abort_after, METH_O, NULL},
    {"is_space", is_space, METH_O, NULL},
    {"datetime_api", datetime_api, METH_O, NULL},
    {"loaded_text", loaded_text, METH_NOARGS, NULL},
    {"registry", registry, METH_O, NULL},
    {"method_def", method_def, METH_O, NULL},
    {"main_interpreter", main_interpreter, METH_NOARGS, NULL},
    {"kept_default", kept_default, METH_O, NULL},
    {"view_len", view_len, METH_O, NULL},
    {"buffer_sum", buffer_sum, METH_O, NULL},
    CYTHON_METHODS
    DATETIME_METHODS
    {"bytearray_head", bytearray_head, METH_O, NULL},
    {"passed_view_len", passed_view_len, METH_O, NULL},
    {"fuzz", fuzz, METH_O, NULL},
    {NULL, NULL, 0, NULL},
};

#include "types.inc"

static struct PyModuleDef module_def = {
    PyModuleDef_HEAD_INIT, "_capi_test", "The C API bridge's test extension.", sizeof(State),
    module_methods,
    NULL, NULL, NULL, NULL,
};

/* Count the inits in `sys._capi_test_inits`, which an interpreter runs once, after a full
   collection, as an init that imports modules may run one. */
static int count_init(void) {
    PyObject *gc = PyImport_ImportModule("gc");
    if (!gc)
        return -1;
    PyObject *collected = PyObject_CallMethod(gc, "collect", NULL);
    Py_DECREF(gc);
    if (!collected)
        return -1;
    Py_DECREF(collected);
    PyObject *sys = PyImport_ImportModule("sys");
    if (!sys)
        return -1;
    long count = 1;
    PyObject *old = PyObject_GetAttrString(sys, "_capi_test_inits");
    if (old) {
        count += PyLong_AsLong(old);
        Py_DECREF(old);
    } else
        PyErr_Clear();
    PyObject *now = PyLong_FromLong(count);
    int status = now ? PyObject_SetAttrString(sys, "_capi_test_inits", now) : -1;
    Py_XDECREF(now);
    Py_DECREF(sys);
    return status;
}

PyMODINIT_FUNC PyInit__capi_test(void) {
    if (count_init() < 0)
        return NULL;
    PyObject *module = PyModule_Create(&module_def);
    if (!module)
        return NULL;
    CapiError = PyErr_NewException("_capi_test.Error", PyExc_RuntimeError, NULL);
    if (!CapiError || PyModule_AddObjectRef(module, "Error", CapiError) < 0)
        goto fail;
    if (add_types(module) < 0)
        goto fail;
    if (PyModule_Add(module, "CAPSULE", PyCapsule_New((void *)&capsule_values[0], "_capi_test.CAPSULE", NULL)) < 0)
        goto fail;
    if (PyModule_AddIntConstant(module, "ANSWER", 42) < 0)
        goto fail;
    if (PyModule_AddStringConstant(module, "NAME", "capi") < 0)
        goto fail;
    return module;
fail:
    Py_DECREF(module);
    return NULL;
}
