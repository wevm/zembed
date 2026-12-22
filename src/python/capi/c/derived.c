/* C API functions that other C API functions express: number parsing, hashes, errors from
   errno, and constructors that call a guest type. Each follows CPython 3.13's documented
   behavior. PyOS_string_to_double parses with the C library's strtod in the C locale, as
   the bridge never sets another. */
#include "Python.h"
#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

Py_complex PyComplex_AsCComplex(PyObject *op) {
    Py_complex out = {-1.0, 0.0};
    if (PyComplex_Check(op)) {
        out.real = PyComplex_RealAsDouble(op);
        out.imag = PyComplex_ImagAsDouble(op);
        return out;
    }
    if (PyObject_HasAttrString((PyObject *)Py_TYPE(op), "__complex__")) {
        PyObject *c = PyObject_CallOneArg((PyObject *)&PyComplex_Type, op);
        if (!c)
            return out;
        out.real = PyComplex_RealAsDouble(c);
        out.imag = PyComplex_ImagAsDouble(c);
        Py_DECREF(c);
        return out;
    }
    out.real = PyFloat_AsDouble(op);
    return out;
}

PyObject *PyComplex_FromCComplex(Py_complex c) {
    return PyComplex_FromDoubles(c.real, c.imag);
}

static int digit_value(char c) {
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'z')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'Z')
        return c - 'A' + 10;
    return 99;
}

/* The base a prefix names, and where the digits start, or 0 for the error a bare "0x" is. */
static int strtoul_base(const char **at, int base) {
    const char *s = *at;
    if (s[0] != '0')
        return base == 0 ? 10 : base;
    char p = (char)tolower((unsigned char)s[1]);
    int named = p == 'x' ? 16 : p == 'o' ? 8 : p == 'b' ? 2 : 0;
    if (named && (base == 0 || base == named)) {
        if (digit_value(s[2]) >= named)
            return 0;
        *at = s + 2;
        return named;
    }
    return base == 0 ? -1 : base;
}

unsigned long PyOS_strtoul(const char *str, char **ptr, int base) {
    const char *s = str;
    while (isspace((unsigned char)*s))
        s++;
    const char *start = s;
    if (base != 0 && (base < 2 || base > 36)) {
        errno = EINVAL;
        if (ptr)
            *ptr = (char *)str;
        return 0;
    }
    base = strtoul_base(&s, base);
    if (base <= 0) {
        /* A bare prefix reads as its zero, and leading zeros in base 0 end the number. */
        if (base == -1)
            while (*s == '0')
                s++;
        if (ptr)
            *ptr = (char *)(base == 0 ? start + 1 : s);
        return 0;
    }
    if (digit_value(*s) >= base) {
        if (ptr)
            *ptr = (char *)str;
        return 0;
    }
    unsigned long result = 0;
    int overflow = 0;
    int d;
    while ((d = digit_value(*s)) < base) {
        if (result > (ULONG_MAX - (unsigned long)d) / (unsigned long)base)
            overflow = 1;
        result = result * (unsigned long)base + (unsigned long)d;
        s++;
    }
    if (ptr)
        *ptr = (char *)s;
    if (overflow) {
        errno = ERANGE;
        return ULONG_MAX;
    }
    return result;
}

long PyOS_strtol(const char *str, char **ptr, int base) {
    const char *s = str;
    while (isspace((unsigned char)*s))
        s++;
    int negative = *s == '-';
    if (*s == '-' || *s == '+')
        s++;
    char *end;
    int saved = errno;
    errno = 0;
    unsigned long u = PyOS_strtoul(s, &end, base);
    int range = errno == ERANGE;
    if (errno == 0)
        errno = saved;
    if (end == s) {
        if (ptr)
            *ptr = (char *)str;
        return 0;
    }
    if (ptr)
        *ptr = end;
    if (range || u > (unsigned long)LONG_MAX + (unsigned long)negative) {
        errno = ERANGE;
        return negative ? LONG_MIN : LONG_MAX;
    }
    return negative ? (long)(0 - u) : (long)u;
}

double PyOS_string_to_double(const char *s, char **endptr, PyObject *overflow_exception) {
    const char *digits = s + (*s == '-' || *s == '+');
    char *fail = (char *)s;
    double x = 0.0;
    errno = 0;
    if (isspace((unsigned char)*s)) {
        fail = (char *)s;
    } else if (digits[0] == '0' && (digits[1] == 'x' || digits[1] == 'X')) {
        /* CPython reads no hex float: the zero is the number. */
        x = *s == '-' ? -0.0 : 0.0;
        fail = (char *)digits + 1;
    } else {
        x = strtod(s, &fail);
    }
    double result = -1.0;
    if (fail == s || (!endptr && *fail != '\0'))
        PyErr_Format(PyExc_ValueError, "could not convert string to float: '%.200s'", s);
    else if (errno == ERANGE && fabs(x) >= 1.0 && overflow_exception)
        PyErr_Format(overflow_exception, "value too large to convert to float: '%.200s'", s);
    else
        result = x;
    if (endptr)
        *endptr = fail;
    return result;
}

/* A float's hash, which for a NaN is the hash of the object's address, as CPython makes it. */
Py_hash_t _Py_HashDouble(PyObject *inst, double v) {
    if (isnan(v)) {
        size_t y = (size_t)inst;
        y = (y >> 4) | (y << (8 * sizeof(void *) - 4));
        return (Py_hash_t)y == -1 ? -2 : (Py_hash_t)y;
    }
    PyObject *f = PyFloat_FromDouble(v);
    if (!f)
        return -1;
    Py_hash_t h = PyObject_Hash(f);
    Py_DECREF(f);
    return h;
}

int _PyLong_Sign(PyObject *v) {
    int overflow;
    long long x = PyLong_AsLongLongAndOverflow(v, &overflow);
    if (overflow)
        return overflow;
    return x < 0 ? -1 : x > 0;
}

PyObject *PyErr_SetFromErrno(PyObject *type) {
    int code = errno;
    PyObject *args = code ? Py_BuildValue("(is)", code, strerror(code)) : Py_BuildValue("(is)", 0, "Error");
    if (args) {
        PyErr_SetObject(type, args);
        Py_DECREF(args);
    }
    return NULL;
}

PyObject *PyLong_FromUnicodeObject(PyObject *u, int base) {
    return PyObject_CallFunction((PyObject *)&PyLong_Type, "Oi", u, base);
}

_Noreturn void zembed_rt_abort(const char *message);

PyObject *PyMemoryView_FromObject(PyObject *base) {
    return PyObject_CallOneArg((PyObject *)&PyMemoryView_Type, base);
}

/* The bridge's memoryview mirrors hold no Py_buffer, and the caller reads the one this
   returns at once, so the C call stops and raises SystemError (zembed_rt_abort). CPython
   returns the view's buffer. */
Py_buffer *_PyMemoryView_GetBuffer(PyObject *op) {
    (void)op;
    zembed_rt_abort("PyMemoryView_GET_BUFFER is not supported");
}

PyObject *PyMethod_New(PyObject *func, PyObject *self) {
    if (!self) {
        PyErr_BadInternalCall();
        return NULL;
    }
    return PyObject_CallFunctionObjArgs((PyObject *)&PyMethod_Type, func, self, NULL);
}

PyObject *Py_GenericAlias(PyObject *origin, PyObject *args) {
    return PyObject_CallFunctionObjArgs((PyObject *)&Py_GenericAliasType, origin, args, NULL);
}

int PyObject_AsFileDescriptor(PyObject *o) {
    if (!PyLong_Check(o) && !PyObject_HasAttrString(o, "fileno")) {
        PyErr_SetString(PyExc_TypeError, "argument must be an int, or have a fileno() method.");
        return -1;
    }
    PyObject *number = PyLong_Check(o) ? Py_NewRef(o) : PyObject_CallMethod(o, "fileno", NULL);
    if (!number)
        return -1;
    if (!PyLong_Check(number)) {
        PyErr_SetString(PyExc_TypeError, "fileno() returned a non-integer");
        Py_DECREF(number);
        return -1;
    }
    int fd = PyLong_AsInt(number);
    Py_DECREF(number);
    if (fd == -1 && PyErr_Occurred())
        return -1;
    if (fd < 0) {
        PyErr_Format(PyExc_ValueError, "file descriptor cannot be a negative integer (%i)", fd);
        return -1;
    }
    return fd;
}

PyObject *PyContextVar_New(const char *name, PyObject *def) {
    PyObject *module = PyImport_ImportModule("_contextvars");
    if (!module)
        return NULL;
    PyObject *cls = PyObject_GetAttrString(module, "ContextVar");
    Py_DECREF(module);
    if (!cls)
        return NULL;
    PyObject *var = NULL;
    PyObject *args = Py_BuildValue("(s)", name);
    PyObject *kwargs = def ? Py_BuildValue("{sO}", "default", def) : NULL;
    if (args && (kwargs || !def))
        var = PyObject_Call(cls, args, kwargs);
    Py_XDECREF(args);
    Py_XDECREF(kwargs);
    Py_DECREF(cls);
    return var;
}

/* Store the variable's value, or `default_value`, or the variable's own default, or NULL
   when it has none of them, in `value`. */
int PyContextVar_Get(PyObject *var, PyObject *default_value, PyObject **value) {
    *value = default_value ? PyObject_CallMethod(var, "get", "(O)", default_value)
                           : PyObject_CallMethod(var, "get", NULL);
    if (*value)
        return 0;
    if (!default_value && PyErr_ExceptionMatches(PyExc_LookupError)) {
        PyErr_Clear();
        return 0;
    }
    return -1;
}

PyObject *PyContextVar_Set(PyObject *var, PyObject *value) {
    return PyObject_CallMethod(var, "set", "(O)", value);
}

/* Write the repr of `op`, or its str with Py_PRINT_RAW, to the guest's sys.stdout or
   sys.stderr. The sandbox owns no host stream, so only those two FILEs name a target. */
int PyObject_Print(PyObject *op, FILE *fp, int flags) {
    const char *stream = fp == stdout ? "stdout" : fp == stderr ? "stderr" : NULL;
    if (!stream) {
        PyErr_SetString(PyExc_SystemError, "PyObject_Print writes only to stdout and stderr");
        return -1;
    }
    PyObject *text = !op                     ? PyUnicode_FromString("<nil>")
                     : (flags & Py_PRINT_RAW) ? PyObject_Str(op)
                                              : PyObject_Repr(op);
    if (!text)
        return -1;
    PyObject *file = PySys_GetObject(stream);
    PyObject *written = file ? PyObject_CallMethod(file, "write", "(O)", text) : NULL;
    if (!file)
        PyErr_Format(PyExc_RuntimeError, "lost sys.%s", stream);
    Py_DECREF(text);
    if (!written)
        return -1;
    Py_DECREF(written);
    return 0;
}

/* The tp_new of float and complex, which a C subclass calls as its base's, as numpy's
   scalar types do. The guest type builds the value, and a subclass instance copies the
   value's fields after the object header. */
static PyObject *value_new(PyTypeObject *builtin, PyTypeObject *type, PyObject *args,
                           PyObject *kwds) {
    PyObject *value = PyObject_Call((PyObject *)builtin, args, kwds);
    if (value == NULL || type == builtin)
        return value;
    PyObject *self = type->tp_alloc(type, 0);
    if (self != NULL)
        memcpy((char *)self + sizeof(PyObject), (char *)value + sizeof(PyObject),
               (size_t)builtin->tp_basicsize - sizeof(PyObject));
    Py_DECREF(value);
    return self;
}

PyObject *zembed_float_new(PyTypeObject *type, PyObject *args, PyObject *kwds) {
    return value_new(&PyFloat_Type, type, args, kwds);
}

PyObject *zembed_complex_new(PyTypeObject *type, PyObject *args, PyObject *kwds) {
    return value_new(&PyComplex_Type, type, args, kwds);
}
