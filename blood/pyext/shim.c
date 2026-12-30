/* The C half of src/python/capi at 540b43a6: the mirrors that `PyObject *` names, their counts, and
   the C API over the `px_*` exports of pyext.blood.

   A mirror is a CPython object in this file's heap. Its block names a handle of the guest value, so
   nothing here holds a guest address, and a collection moves nothing that C sees. An object that C
   built has no handle until it first crosses.

   C calls Python in `finish`: a nested run that asks for a C function returns here, this file calls
   the function, and the run goes on. No Blood frame lies between two C frames that a `longjmp` may
   join. */
#include "Python.h"
#include "structmember.h"
#include <setjmp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint32_t kind, id, cls, len, chars, negative;
    int64_t bits;
} Shape;
enum { OTHER, INT, BIG, FLOAT, STR, BYTES, TUPLE, LIST, DICT, CLASS, MODULE, NATIVE, NONE, TRUE_, FALSE_, ELLIPSIS, NOTIMPL };
enum { RETURNED, RAISED, FUEL, MEMORY, ASKING };
#define EXT_INIT 0x40000000u

void px_shape(uint64_t, uint32_t, Shape *);
void px_bytes(uint64_t, uint32_t, uint8_t *, size_t);
void px_digits(uint64_t, uint32_t, uint32_t *, size_t);
void px_items(uint64_t, uint32_t, uint32_t *, size_t);
void px_free(uint64_t, uint32_t);
uint32_t px_dup(uint64_t, uint32_t);
int32_t px_make(uint64_t, uint32_t kind, uint32_t negative, const uint8_t *, size_t, uint32_t *);
int32_t px_gather(uint64_t, uint32_t kind, const uint32_t *, size_t, uint32_t *);
uint32_t px_find(uint64_t, uint32_t, const uint8_t *, size_t);
uint32_t px_root(uint64_t, uint32_t);
int32_t px_module(uint64_t, const uint8_t *, size_t, uint32_t *);
int32_t px_function(uint64_t, uint32_t owner, const uint8_t *, size_t, uint32_t *);
int32_t px_call(uint64_t, uint32_t f, const uint32_t *, size_t, uint32_t kwargs, uint32_t helper, uint32_t *);
int32_t px_resume(uint64_t, uint32_t *);
int32_t px_source(uint64_t, const uint8_t *, size_t, uint32_t *);
int32_t px_asked(uint64_t, uint32_t *index, uint32_t *args);
void px_answer(uint64_t, uint32_t, uint32_t failed);
uint32_t px_spend(uint64_t, uint64_t);
int32_t px_error(uint64_t, uint32_t cls, const uint8_t *, size_t, uint32_t *);

struct zembed_binding { PyTypeObject *type; const char *bind; };
extern const struct zembed_binding zembed_types[], zembed_exceptions[];
extern PyTypeObject PyModuleDef_Type;
struct zembed_rt_extension { const char *name; PyObject *(*init)(void); };
extern const struct zembed_rt_extension zembed_rt_extensions[];

static const char helpers_source[] = {
#embed "include/helpers.py"
    , 0
};
/* What each binding of `zembed_types` names. */
static const char bind_source[] =
    "_none = type(None)\n"
    "_twin = object.__new__\n"
    "class _C:\n    x = property()\n    def f(self): pass\n"
    "def _g(): yield\n"
    "async def _a(): pass\n"
    "async def _b(): yield\n"
    "_c = _a(); _c.close()\n"
    "_bind = {'type': type, 'object': object, 'int': int, 'bool': bool, 'float': float,\n"
    " 'complex': complex, 'str': str, 'bytes': bytes, 'bytearray': bytearray,\n"
    " 'memoryview': memoryview, 'tuple': tuple, 'list': list, 'dict': dict, 'set': set,\n"
    " 'frozenset': frozenset, 'slice': slice, 'range': range, 'module': type(_sys),\n"
    " 'property': property, 'builtin_function': type(len), 'method': type(_C().f),\n"
    " 'method_descriptor': type(str.join), 'getset_descriptor': type(type.__dict__['__doc__']) if '__doc__' in type.__dict__ else property,\n"
    " 'generator': type(_g()), 'coroutine': type(_c), 'async_generator': type(_b()),\n"
    " 'staticmethod': staticmethod, 'classmethod': classmethod, 'function': type(_g),\n"
    " 'code': type(_g.__code__), 'super': super, 'enumerate': enumerate, 'none_type': _none,\n"
    " 'ellipsis': type(...), 'not_implemented_type': type(NotImplemented), 'helper:mappingproxy': mappingproxy,\n"
    " 'helper:callable_iterator': callable_iterator, 'helper:wrapper_descriptor': wrapper_descriptor,\n"
    " 'helper:classmethod_descriptor': classmethod_descriptor, 'helper:GenericAlias': GenericAlias}\n"
    "_c0, _c1, _c2, _c3, _c4 = None, True, False, ..., NotImplemented\n";

/* The C heap: size classes over one region, so an address tells whether a block is ours. */
typedef struct {
    size_t size;
    uint32_t handle, id;
    uint32_t mirror;   /* The guest owns the value, and `handle` names it. */
    uint32_t cls;      /* 1 for a type that stands for a guest class. */
    uint64_t pad;
} Block;
typedef struct Slot { uint64_t key; void *value; } Slot;
typedef struct { PyMethodDef *def; } Function;
typedef struct { PyModuleDef *def; void *state; } Extra;

static _Thread_local struct {
    uint64_t vm;
    char *base, *top, *end;
    void *free[40];
    size_t used;
    Slot *mirrors; size_t cap, len;      /* Identities to mirrors and types. */
    uint32_t types[128], exceptions[128];  /* Handles of the static types' classes. */
    uint32_t constants[5];
    uint32_t helpers;
    Function *functions; uint32_t count, room;
    uint32_t error;
    PyObject *error_mirror;
    uint64_t spent;
    int over, started, depth;
    jmp_buf *guard;
    PyObject *modules[8];
    struct { PyTypeObject *type; uint32_t handle; } ready[64]; /* The types an extension defines. */
    uint32_t readied;
    PyObject **loans; size_t lent, lending; /* What C borrows until its function returns. */
} B;

#define BLOCK(o) ((Block *)(o) - 1)
static int ours(const void *o) { return (char *)o >= B.base && (char *)o < B.top; }

static int class_of(size_t n) { int c = 5; while (((size_t)1 << c) < n) c++; return c; }
static void *block(size_t n) {
    if (n > (size_t)1 << 30) return NULL;
    int c = class_of(n + sizeof(Block));
    Block *b = B.free[c];
    if (b) B.free[c] = *(void **)(b + 1);
    else {
        if ((size_t)(B.end - B.top) < (size_t)1 << c) return NULL;
        b = (Block *)B.top;
        B.top += (size_t)1 << c;
    }
    *b = (Block){.size = n};
    B.used += (size_t)1 << c;
    return b + 1;
}
static void unblock(void *p) {
    Block *b = BLOCK(p);
    int c = class_of(b->size + sizeof(Block));
    B.used -= (size_t)1 << c;
    *(void **)p = B.free[c];
    B.free[c] = b;
}
void *PyMem_Malloc(size_t n) { return block(n ? n : 1); }
void PyMem_Free(void *p) { if (p) unblock(p); }
void *PyMem_Realloc(void *p, size_t n) {
    if (!p) return PyMem_Malloc(n);
    void *q = PyMem_Malloc(n);
    if (!q) return NULL;
    memcpy(q, p, BLOCK(p)->size < n ? BLOCK(p)->size : n);
    unblock(p);
    return q;
}
void *PyObject_Malloc(size_t n) { return PyMem_Malloc(n); }
void *PyObject_Calloc(size_t n, size_t m) { void *p = PyMem_Malloc(n * m); if (p) memset(p, 0, n * m); return p; }
void PyObject_Free(void *p) { PyMem_Free(p); }

/* Identities to mirrors, as src/python/capi/table.zig. Id 0 is none. */
static size_t home(uint64_t k) { return (k * 0x9E3779B97F4A7C15u >> 32) & (B.cap - 1); }
static void *known(uint32_t id) {
    if (!B.cap || !id) return NULL;
    for (size_t i = home(id);; i = (i + 1) & (B.cap - 1)) {
        if (B.mirrors[i].key == id) return B.mirrors[i].value;
        if (!B.mirrors[i].key) return NULL;
    }
}
static void learn(uint32_t id, void *o) {
    if (!id) return;
    if ((B.len + 1) * 4 > B.cap * 3) {
        Slot *old = B.mirrors; size_t n = B.cap;
        B.cap = n ? n * 2 : 1024; B.len = 0;
        B.mirrors = calloc(B.cap, sizeof(Slot));
        for (size_t i = 0; i < n; i++) if (old[i].key) learn(old[i].key, old[i].value);
        free(old);
    }
    size_t i = home(id);
    while (B.mirrors[i].key && B.mirrors[i].key != id) i = (i + 1) & (B.cap - 1);
    if (!B.mirrors[i].key) B.len++;
    B.mirrors[i] = (Slot){id, o};
}
static void unlearn(uint32_t id) {
    size_t mask = B.cap - 1, i = home(id);
    while (B.mirrors[i].key != id) { if (!B.mirrors[i].key) return; i = (i + 1) & mask; }
    B.len--;
    for (size_t j = (i + 1) & mask; B.mirrors[j].key; j = (j + 1) & mask) {
        if (((j - home(B.mirrors[j].key)) & mask) >= ((j - i) & mask)) { B.mirrors[i] = B.mirrors[j]; i = j; }
    }
    B.mirrors[i].key = 0;
}

static void charge(uint64_t n) { B.spent += n; }
static void settle(void) { if (B.spent) { if (!px_spend(B.vm, B.spent)) B.over = 1; B.spent = 0; } }

/* The error indicator, a handle of the exception. */
void PyErr_Clear(void) {
    if (B.error) px_free(B.vm, B.error);
    PyObject *m = B.error_mirror;
    B.error = 0; B.error_mirror = NULL;
    Py_XDECREF(m);
}
static void set_error(uint32_t h) { PyErr_Clear(); B.error = h; }
PyObject *PyErr_NoMemory(void) { set_error(px_root(B.vm, 2)); return NULL; }

static uint32_t handle_of(PyObject *o);
static PyObject *mirror_of(uint32_t h);
static uint32_t static_handle(const void *p);

/* Values in: the mirror of a guest value. Each function takes the handle over. */
static PyObject *object(size_t n, PyTypeObject *t) {
    PyObject *o = block(n);
    if (!o) return PyErr_NoMemory();
    memset(o, 0, n);
    Py_SET_REFCNT(o, 1);
    o->ob_type = t;
    return o;
}
static PyTypeObject *type_of(uint32_t cls_id);

static PyObject *text_object(const uint8_t *u, size_t n) {
    uint32_t max = 0, c; size_t chars = 0;
    for (size_t i = 0; i < n; chars++) {
        uint8_t b = u[i];
        int k = b < 0x80 ? 1 : b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4;
        c = k == 1 ? b : b & (0x7F >> k);
        for (int j = 1; j < k; j++) c = c << 6 | (u[i + j] & 0x3F);
        if (c > max) max = c;
        i += k;
    }
    int ascii = max < 0x80, kind = max < 0x100 ? 1 : max < 0x10000 ? 2 : 4;
    size_t head = ascii ? sizeof(PyASCIIObject) : sizeof(PyCompactUnicodeObject);
    PyObject *o = object(head + (chars + 1) * kind + (ascii ? 0 : n + 1), &PyUnicode_Type);
    if (!o) return NULL;
    PyASCIIObject *a = (PyASCIIObject *)o;
    a->length = chars; a->hash = -1;
    a->state.kind = kind; a->state.compact = 1; a->state.ascii = ascii;
    uint8_t *data = (uint8_t *)o + head;
    if (ascii) { memcpy(data, u, n); return o; }
    PyCompactUnicodeObject *w = (PyCompactUnicodeObject *)o;
    w->utf8 = (char *)data + (chars + 1) * kind; w->utf8_length = n;
    memcpy(w->utf8, u, n);
    for (size_t i = 0, at = 0; i < n; at++) {
        uint8_t b = u[i];
        int k = b < 0x80 ? 1 : b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4;
        c = k == 1 ? b : b & (0x7F >> k);
        for (int j = 1; j < k; j++) c = c << 6 | (u[i + j] & 0x3F);
        if (kind == 1) data[at] = c; else if (kind == 2) ((uint16_t *)data)[at] = c; else ((uint32_t *)data)[at] = c;
        i += k;
    }
    return o;
}
static PyObject *int_object(int negative, const uint32_t *digits, size_t n) {
    PyObject *o = object(offsetof(PyLongObject, long_value.ob_digit) + 4 * (n ? n : 1), &PyLong_Type);
    if (!o) return NULL;
    PyLongObject *l = (PyLongObject *)o;
    l->long_value.lv_tag = n << _PyLong_NON_SIZE_BITS | (n == 0 ? 1 : negative ? 2 : 0);
    memcpy(l->long_value.ob_digit, digits, n * 4);
    return o;
}
static PyObject *int_u64(int negative, uint64_t m) {
    uint32_t d[3]; size_t n = 0;
    for (; m; m >>= 30) d[n++] = m & 0x3FFFFFFF;
    return int_object(negative, d, n);
}
static PyObject *list_object(size_t n) {
    PyListObject *l = (PyListObject *)object(sizeof(PyListObject), &PyList_Type);
    if (!l) return NULL;
    Py_SET_SIZE(l, n); l->allocated = n;
    if (n) { l->ob_item = PyObject_Calloc(n, sizeof(PyObject *)); if (!l->ob_item) return PyErr_NoMemory(); }
    return (PyObject *)l;
}
static PyObject *tuple_object(size_t n) {
    PyObject *o = object(offsetof(PyTupleObject, ob_item) + (n ? n : 1) * sizeof(PyObject *), &PyTuple_Type);
    if (o) Py_SET_SIZE(o, n);
    return o;
}
/* Reads a container's items into mirrors. */
static int fill(PyObject **to, uint32_t h, size_t n) {
    uint32_t *hs = malloc(4 * (n + 1)); int ok = 1;
    px_items(B.vm, h, hs, n);
    for (size_t i = 0; i < n; i++) if (!(to[i] = mirror_of(hs[i]))) ok = 0;
    free(hs);
    return ok;
}
static int sync_list(PyObject *o) {
    PyListObject *l = (PyListObject *)o;
    Shape s; px_shape(B.vm, BLOCK(o)->handle, &s);
    PyObject **old = l->ob_item; size_t n = Py_SIZE(l);
    l->ob_item = s.len ? PyObject_Calloc(s.len, sizeof(PyObject *)) : NULL;
    Py_SET_SIZE(l, s.len); l->allocated = s.len;
    int ok = fill(l->ob_item, BLOCK(o)->handle, s.len);
    for (size_t i = 0; i < n; i++) Py_XDECREF(old[i]);
    PyMem_Free(old);
    return ok;
}
static PyObject *mirror_of(uint32_t h) {
    Shape s; px_shape(B.vm, h, &s);
    PyObject *o = NULL;
    switch (s.kind) {
    case NONE: px_free(B.vm, h); return Py_None;
    case TRUE_: px_free(B.vm, h); return Py_True;
    case FALSE_: px_free(B.vm, h); return Py_False;
    case ELLIPSIS: px_free(B.vm, h); return Py_Ellipsis;
    case NOTIMPL: px_free(B.vm, h); return Py_NotImplemented;
    case INT:
        o = int_u64(s.bits < 0, s.bits < 0 ? -(uint64_t)s.bits : s.bits);
        if (o) { BLOCK(o)->handle = h; BLOCK(o)->mirror = 1; }
        return o;
    case FLOAT:
        o = object(sizeof(PyFloatObject), &PyFloat_Type);
        if (o) { memcpy(&((PyFloatObject *)o)->ob_fval, &s.bits, 8); BLOCK(o)->handle = h; BLOCK(o)->mirror = 1; }
        return o;
    }
    if ((o = known(s.id))) {
        px_free(B.vm, h);
        if (s.kind == LIST && !sync_list(o)) return NULL;
        return Py_NewRef(o);
    }
    if (s.kind == CLASS) {
        o = (PyObject *)type_of(s.id);
        if (ours(o) && !BLOCK(o)->handle) BLOCK(o)->handle = h; else px_free(B.vm, h);
        return Py_NewRef(o);
    }
    PyTypeObject *t = type_of(s.cls);
    switch (s.kind) {
    case STR: { uint8_t *u = malloc(s.len + 1); px_bytes(B.vm, h, u, s.len); o = text_object(u, s.len); free(u); break; }
    case BYTES:
        if (!(o = object(offsetof(PyBytesObject, ob_sval) + s.len + 1, t))) return NULL;
        Py_SET_SIZE(o, s.len); px_bytes(B.vm, h, (uint8_t *)PyBytes_AS_STRING(o), s.len);
        break;
    case BIG: { uint32_t *d = malloc(4 * s.len); px_digits(B.vm, h, d, s.len); o = int_object(s.negative, d, s.len); free(d); break; }
    case TUPLE: o = tuple_object(s.len); break;
    case LIST: o = list_object(0); break;
    case DICT: o = object(sizeof(PyDictObject) + sizeof(PyObject *), t); if (o) ((PyDictObject *)o)->ma_used = s.len; break;
    case MODULE: o = object(sizeof(PyObject) + sizeof(Extra), t); break;
    default: o = object(sizeof(PyObject) + 6 * sizeof(void *), t);
    }
    if (!o) return NULL;
    o->ob_type = t;
    BLOCK(o)->handle = h; BLOCK(o)->mirror = 1; BLOCK(o)->id = s.id;
    learn(s.id, o);
    if (s.kind == MODULE) Py_SET_REFCNT(o, _Py_IMMORTAL_REFCNT);
    if (s.kind == TUPLE && !fill(((PyTupleObject *)o)->ob_item, h, s.len)) return NULL;
    if (s.kind == LIST && !sync_list(o)) return NULL;
    return o;
}

/* The type of a guest class: a static type, or one made here for a class C has not seen. */
static PyTypeObject *type_of(uint32_t id) {
    PyTypeObject *t = known(id);
    if (t) return t;
    t = (PyTypeObject *)object(sizeof(PyHeapTypeObject), &PyType_Type);
    Py_SET_REFCNT(t, _Py_IMMORTAL_REFCNT);
    t->tp_name = "object"; t->tp_basicsize = sizeof(PyObject);
    t->tp_base = &PyBaseObject_Type; t->tp_dealloc = PyBaseObject_Type.tp_dealloc;
    t->tp_free = PyObject_Free; t->tp_flags = Py_TPFLAGS_READY;
    BLOCK(t)->id = id; BLOCK(t)->cls = 1;
    learn(id, t);
    return t;
}

void zembed_mirror_dealloc(PyObject *o) {
    if (!ours(o)) return;
    Block *b = BLOCK(o);
    if (b->id && b->mirror) unlearn(b->id);
    if (b->handle) px_free(B.vm, b->handle);
    if (Py_TYPE(o) == &PyTuple_Type) for (Py_ssize_t i = 0; i < Py_SIZE(o); i++) Py_XDECREF(((PyTupleObject *)o)->ob_item[i]);
    if (Py_TYPE(o) == &PyList_Type) {
        PyListObject *l = (PyListObject *)o;
        for (Py_ssize_t i = 0; i < Py_SIZE(o); i++) Py_XDECREF(l->ob_item[i]);
        PyMem_Free(l->ob_item);
    }
    unblock(o);
}
void _Py_Dealloc(PyObject *o) { Py_TYPE(o)->tp_dealloc(o); }

/* Values out: a handle of the guest value of `o`, which stays with `o`. */
static uint32_t twin_of(PyObject *o);
static uint32_t convert(PyObject *o);
static uint32_t handle_of(PyObject *o) {
    uint32_t h = ours(o) ? convert(o) : static_handle(o);
    if (!h && !B.error) PyErr_Format(PyExc_SystemError, "a '%s' object of C has no Python value", Py_TYPE(o)->tp_name);
    return h;
}
static uint32_t convert(PyObject *o) {
    Block *b = BLOCK(o);
    if (b->handle) return b->handle;
    PyTypeObject *t = Py_TYPE(o);
    uint32_t h = 0; int32_t status = 1;
    if (t == &PyLong_Type) {
        PyLongObject *l = (PyLongObject *)o;
        size_t n = l->long_value.lv_tag >> _PyLong_NON_SIZE_BITS; int neg = (l->long_value.lv_tag & 3) == 2;
        if (n <= 1) { int64_t v = n ? l->long_value.ob_digit[0] : 0; if (neg) v = -v; status = px_make(B.vm, INT, 0, (uint8_t *)&v, 8, &h); }
        else status = px_make(B.vm, BIG, neg, (uint8_t *)l->long_value.ob_digit, 4 * n, &h);
    } else if (t == &PyFloat_Type) status = px_make(B.vm, FLOAT, 0, (uint8_t *)&((PyFloatObject *)o)->ob_fval, 8, &h);
    else if (t == &PyUnicode_Type) { Py_ssize_t n; const char *u = PyUnicode_AsUTF8AndSize(o, &n); status = px_make(B.vm, STR, 0, (uint8_t *)u, n, &h); }
    else if (t == &PyBytes_Type) status = px_make(B.vm, BYTES, 0, (uint8_t *)PyBytes_AS_STRING(o), Py_SIZE(o), &h);
    else if (t == &PyTuple_Type || t == &PyList_Type) {
        size_t n = Py_SIZE(o); PyObject **items = t == &PyTuple_Type ? ((PyTupleObject *)o)->ob_item : ((PyListObject *)o)->ob_item;
        uint32_t *hs = malloc(4 * (n + 1)); status = 0;
        for (size_t i = 0; i < n; i++) if (!items[i] || !(hs[i] = handle_of(items[i]))) status = -1;
        if (!status) status = px_gather(B.vm, t == &PyTuple_Type ? TUPLE : LIST, hs, n, &h);
        free(hs);
        if (status < 0) return 0;
    } else return twin_of(o);
    if (status == 1) { if (h) set_error(h); return 0; }
    b->handle = h; b->mirror = 1;
    Shape s; px_shape(B.vm, h, &s);
    if (s.id && !known(s.id)) { b->id = s.id; learn(s.id, o); }
    return h;
}

/* Runs C behind the question that a nested run asked, until the run ends. */
static void serve(void);
static PyObject *finish(int32_t status, uint32_t h) {
    while (status == ASKING) { serve(); status = px_resume(B.vm, &h); }
    if (status == RETURNED) return mirror_of(h);
    if (status == RAISED) set_error(h);
    else { B.over = 1; set_error(px_root(B.vm, 2)); }
    return NULL;
}
static uint32_t helper(const char *name) { return px_find(B.vm, B.helpers, (const uint8_t *)name, strlen(name)); }
static PyObject *call_handles(uint32_t f, const uint32_t *args, size_t n, uint32_t kwargs) {
    settle();
    uint32_t h = 0, via = helper("call");
    int32_t status = px_call(B.vm, f, args, n, kwargs, via, &h);
    px_free(B.vm, via);
    return finish(status, h);
}
static PyObject *help(const char *name, int n, ...) {
    uint32_t hs[8]; va_list ap; va_start(ap, n);
    for (int i = 0; i < n; i++) if (!(hs[i] = handle_of(va_arg(ap, PyObject *)))) { va_end(ap); return NULL; }
    va_end(ap);
    charge(1);
    uint32_t f = helper(name);
    PyObject *r = call_handles(f, hs, n, 0);
    px_free(B.vm, f);
    return r;
}
/* Makes the guest object of an instance that C built. The guest's reference to `o` is never given
   back, since the slice has no twin pass (law X3). */
static uint32_t twin_of(PyObject *o) {
    uint32_t cls = PyType_Check(o) ? 0 : handle_of((PyObject *)Py_TYPE(o)), h = 0;
    if (!cls) return 0;
    uint32_t f = px_find(B.vm, B.helpers, (const uint8_t *)"_twin", 5), via = helper("call");
    settle();
    int32_t status = px_call(B.vm, f, &cls, 1, 0, via, &h);
    while (status == ASKING) { serve(); status = px_resume(B.vm, &h); }
    px_free(B.vm, f); px_free(B.vm, via);
    if (status != RETURNED) { if (status == RAISED) set_error(h); return 0; }
    Shape s; px_shape(B.vm, h, &s);
    BLOCK(o)->handle = h; BLOCK(o)->id = s.id;
    learn(s.id, Py_NewRef(o));
    return h;
}
static int done(PyObject *r) { if (!r) return -1; Py_DECREF(r); return 0; }
/* Keeps `r`, which C borrows, until the C function that asked for it returns. */
static PyObject *borrow(PyObject *r) {
    if (!r) return NULL;
    if (B.lent == B.lending) B.loans = realloc(B.loans, (B.lending = B.lending ? 2 * B.lending : 64) * sizeof(PyObject *));
    return B.loans[B.lent++] = r;
}
static int truth(PyObject *r) { if (!r) return -1; int t = r == Py_True; Py_DECREF(r); return t; }

/* Serves the C function that the machine asks for (`invoke.zig`). */
static PyObject *invoke(PyMethodDef *def, PyObject *self, PyObject *args, uint32_t names, uint32_t kw) {
    int kind = def->ml_flags & (METH_VARARGS | METH_KEYWORDS | METH_NOARGS | METH_O | METH_FASTCALL);
    Py_ssize_t n = PyTuple_GET_SIZE(args);
    PyObject **items = ((PyTupleObject *)args)->ob_item, *r;
    PyObject *keys = names ? mirror_of(names) : NULL, *values = kw ? mirror_of(kw) : NULL;
    Py_ssize_t k = keys ? PyTuple_GET_SIZE(keys) : 0;
    if (k && !(def->ml_flags & METH_KEYWORDS)) return PyErr_Format(PyExc_TypeError, "_capi_test.%s() takes no keyword arguments", def->ml_name);
    if (kind == METH_NOARGS || kind == METH_O) {
        if (n != (kind == METH_O))
            return kind == METH_O
                ? PyErr_Format(PyExc_TypeError, "_capi_test.%s() takes exactly one argument (%zd given)", def->ml_name, n)
                : PyErr_Format(PyExc_TypeError, "_capi_test.%s() takes no arguments (%zd given)", def->ml_name, n);
        return def->ml_meth(self, n ? items[0] : NULL);
    }
    if (kind == METH_VARARGS) return def->ml_meth(self, args);
    if (kind == METH_FASTCALL) return ((PyObject * (*)(PyObject *, PyObject *const *, Py_ssize_t)) def->ml_meth)(self, items, n);
    if (kind == (METH_FASTCALL | METH_KEYWORDS)) {
        PyObject **all = PyMem_Malloc((n + k) * sizeof(PyObject *));
        memcpy(all, items, n * sizeof(PyObject *));
        if (k) memcpy(all + n, ((PyTupleObject *)values)->ob_item, k * sizeof(PyObject *));
        r = ((PyObject * (*)(PyObject *, PyObject *const *, Py_ssize_t, PyObject *)) def->ml_meth)(self, all, n, keys);
        PyMem_Free(all);
    } else {
        PyObject *d = k ? PyDict_New() : NULL;
        for (Py_ssize_t i = 0; i < k; i++) PyDict_SetItem(d, PyTuple_GET_ITEM(keys, i), PyTuple_GET_ITEM(values, i));
        r = ((PyCFunctionWithKeywords)def->ml_meth)(self, args, d);
        Py_XDECREF(d);
    }
    Py_XDECREF(keys); Py_XDECREF(values);
    return r;
}
static int start(void);
static PyObject *run_asked(uint32_t index, uint32_t call) {
    if (index >= EXT_INIT) {
        index -= EXT_INIT;
        if (!start()) return NULL;
        if (!B.modules[index]) B.modules[index] = zembed_rt_extensions[index].init();
        return Py_XNewRef(B.modules[index]);
    }
    uint32_t part[4];
    px_items(B.vm, call, part, 4);
    PyObject *self = mirror_of(part[0]), *args = mirror_of(part[1]), *r = NULL;
    Shape s; px_shape(B.vm, part[2], &s);
    if (s.kind == NONE) { px_free(B.vm, part[2]); px_free(B.vm, part[3]); part[2] = part[3] = 0; }
    if (self && args) r = invoke(B.functions[index].def, self, args, part[2], part[3]);
    Py_XDECREF(self); Py_XDECREF(args);
    return r;
}
static void serve(void) {
    uint32_t index, call, h = 0;
    if (!px_asked(B.vm, &index, &call)) abort(); /* A question of the host, which the slice leaves out. */
    jmp_buf env, *outer = B.guard;
    volatile int depth = B.depth;
    volatile size_t lent = B.lent;
    PyObject *volatile r = NULL;
    B.guard = &env; B.depth++;
    if (!setjmp(env)) r = run_asked(index, call);
    B.guard = outer; B.depth = depth;
    settle();
    px_free(B.vm, call);
    if (r && B.error) { Py_DECREF(r); r = NULL; }
    if (r && (h = handle_of(r))) h = px_dup(B.vm, h);
    if (r) Py_DECREF(r);
    while (B.lent > lent) Py_DECREF(B.loans[--B.lent]);
    if (!h && !B.error) PyErr_SetString(PyExc_SystemError, "a C function returned NULL without setting an exception");
    if (!h) { h = B.error; B.error = 0; PyErr_Clear(); px_answer(B.vm, h, 1); } else px_answer(B.vm, h, 0);
}
_Noreturn void zembed_rt_abort(const char *message) {
    PyErr_SetString(PyExc_SystemError, message);
    longjmp(*B.guard, 1);
}
_Noreturn void pc_unported(const char *name) {
    PyErr_Format(PyExc_SystemError, "%s is not ported", name);
    longjmp(*B.guard, 1);
}

/* The exports pyext.blood calls. */
uint32_t pc_open(uint64_t vm) {
    memset(&B, 0, sizeof B);
    B.vm = vm;
    B.base = B.top = malloc(64 << 20); B.end = B.base + (64 << 20);
    uint32_t n = 0;
    while (zembed_rt_extensions[n].name) n++;
    return n;
}
uint64_t pc_name(uint32_t i, uint8_t *out, size_t room) {
    size_t n = strlen(zembed_rt_extensions[i].name);
    memcpy(out, zembed_rt_extensions[i].name, n);
    return n;
}
void pc_serve(uint64_t vm) { B.vm = vm; serve(); }
void pc_close(uint64_t vm) { free(B.base); free(B.mirrors); free(B.functions); free(B.loans); memset(&B, 0, sizeof B); }

static void bind(PyTypeObject *t, uint32_t h, uint32_t *slot) {
    if (!h) return;
    Shape s; px_shape(B.vm, h, &s);
    if (!known(s.id)) learn(s.id, t);
    *slot = h;
}
static uint32_t static_handle(const void *p) {
    PyObject *const constants[] = {Py_None, Py_True, Py_False, Py_Ellipsis, Py_NotImplemented};
    for (int i = 0; i < 5; i++) if (p == constants[i]) return B.constants[i];
    for (int i = 0; zembed_types[i].type; i++) if (p == zembed_types[i].type) return B.types[i];
    for (int i = 0; zembed_exceptions[i].type; i++) if (p == zembed_exceptions[i].type) return B.exceptions[i];
    for (uint32_t i = 0; i < B.readied; i++) if (p == B.ready[i].type) return B.ready[i].handle;
    return 0;
}
static int run_source(const char *text, size_t n) {
    int32_t status = px_source(B.vm, (const uint8_t *)text, n, &B.helpers);
    uint32_t h = 0;
    while (status == ASKING) { serve(); status = px_resume(B.vm, &h); }
    if (h) px_free(B.vm, h);
    return status == RETURNED;
}
static int start(void) {
    if (B.started) return 1;
    size_t a = sizeof helpers_source - 1, b = sizeof bind_source - 1;
    char *text = malloc(a + b);
    memcpy(text, helpers_source, a); memcpy(text + a, bind_source, b);
    int ok = run_source(text, a + b);
    free(text);
    if (!ok) abort();
    uint32_t table = helper("_bind"), builtins = px_root(B.vm, 0);
    for (int i = 0; zembed_types[i].type; i++)
        bind(zembed_types[i].type, px_find(B.vm, table, zembed_types[i].bind, strlen(zembed_types[i].bind)), &B.types[i]);
    for (int i = 0; zembed_exceptions[i].type; i++)
        bind(zembed_exceptions[i].type, px_find(B.vm, builtins, zembed_exceptions[i].bind, strlen(zembed_exceptions[i].bind)), &B.exceptions[i]);
    px_free(B.vm, table);
    px_free(B.vm, builtins);
    const char *names[] = {"_c0", "_c1", "_c2", "_c3", "_c4"};
    for (int i = 0; i < 5; i++) B.constants[i] = helper(names[i]);
    B.started = 1;
    return 1;
}

/* The C API, from api.zig and its siblings. */
PyObject *PyErr_Occurred(void) {
    if (!B.error) return NULL;
    Shape s; px_shape(B.vm, B.error, &s);
    return (PyObject *)type_of(s.cls);
}
void PyErr_SetObject(PyObject *type, PyObject *value) {
    PyObject *e = !value || value == Py_None ? PyObject_CallNoArgs(type)
        : PyTuple_Check(value) ? PyObject_Call(type, value, NULL) : PyObject_CallOneArg(type, value);
    if (e) { set_error(px_dup(B.vm, handle_of(e))); Py_DECREF(e); }
}
void PyErr_SetString(PyObject *type, const char *m) {
    charge(1);
    uint32_t h = 0;
    px_error(B.vm, handle_of(type), (const uint8_t *)m, strlen(m), &h);
    set_error(h);
}
int PyErr_ExceptionMatches(PyObject *type) {
    PyObject *cls = PyErr_Occurred();
    if (!cls) return 0;
    uint32_t e = B.error; B.error = 0;
    uint32_t hs[2] = {e, handle_of(type)}, f = helper("isinstance");
    int r = truth(call_handles(f, hs, 2, 0));
    px_free(B.vm, f);
    B.error = e;
    return r > 0;
}
PyObject *PyErr_GetRaisedException(void) {
    uint32_t e = B.error; B.error = 0;
    return e ? mirror_of(e) : NULL;
}
PyObject *PyErr_NewException(const char *name, PyObject *base, PyObject *dict) {
    PyObject *n = PyUnicode_FromString(name), *r = help("new_exception", 3, n, base ? base : PyExc_Exception, dict ? dict : Py_None);
    Py_DECREF(n);
    return r;
}
void _PyErr_BadInternalCall(const char *f, int l) { PyErr_SetString(PyExc_SystemError, "bad argument to internal function"); }

PyObject *PyLong_FromLongLong(long long v) { charge(1); return int_u64(v < 0, v < 0 ? -(uint64_t)v : v); }
PyObject *PyLong_FromLong(long v) { return PyLong_FromLongLong(v); }
PyObject *PyLong_FromSsize_t(Py_ssize_t v) { return PyLong_FromLongLong(v); }
PyObject *PyLong_FromUnsignedLongLong(unsigned long long v) { charge(1); return int_u64(0, v); }
PyObject *PyLong_FromUnsignedLong(unsigned long v) { return PyLong_FromUnsignedLongLong(v); }
PyObject *PyBool_FromLong(long v) { return v ? Py_True : Py_False; }
PyObject *PyNumber_Index(PyObject *o) { return PyLong_Check(o) ? Py_NewRef(o) : help("index", 1, o); }
long long PyLong_AsLongLongAndOverflow(PyObject *o, int *over) {
    charge(1);
    *over = 0;
    PyObject *i = PyNumber_Index(o);
    if (!i) return -1;
    PyLongObject *l = (PyLongObject *)i;
    size_t n = l->long_value.lv_tag >> _PyLong_NON_SIZE_BITS; int neg = (l->long_value.lv_tag & 3) == 2;
    unsigned __int128 m = 0;
    if (n > 3) *over = neg ? -1 : 1;
    else for (size_t k = n; k--;) m = m << 30 | l->long_value.ob_digit[k];
    if (m > (unsigned __int128)INT64_MAX + neg) *over = neg ? -1 : 1;
    Py_DECREF(i);
    return *over ? -1 : neg ? (long long)-(uint64_t)m : (long long)m;
}
long long PyLong_AsLongLong(PyObject *o) {
    int over; long long v = PyLong_AsLongLongAndOverflow(o, &over);
    if (over) PyErr_SetString(PyExc_OverflowError, "Python int too large to convert to C long");
    return v;
}
unsigned long long PyLong_AsUnsignedLongLongMask(PyObject *o) {
    charge(1);
    PyObject *i = PyNumber_Index(o);
    if (!i) return -1;
    PyLongObject *l = (PyLongObject *)i;
    size_t n = l->long_value.lv_tag >> _PyLong_NON_SIZE_BITS; int neg = (l->long_value.lv_tag & 3) == 2;
    unsigned long long m = 0;
    for (size_t k = n > 3 ? 3 : n; k--;) m = m << 30 | l->long_value.ob_digit[k];
    Py_DECREF(i);
    return neg ? -m : m;
}
long PyLong_AsLong(PyObject *o) { return PyLong_AsLongLong(o); }
Py_ssize_t PyLong_AsSsize_t(PyObject *o) { return PyLong_AsLongLong(o); }
int PyLong_AsInt(PyObject *o) {
    long v = PyLong_AsLong(o);
    if (v != (int)v) { PyErr_SetString(PyExc_OverflowError, "Python int too large to convert to C int"); return -1; }
    return v;
}
PyObject *PyFloat_FromDouble(double v) {
    charge(1);
    PyObject *o = object(sizeof(PyFloatObject), &PyFloat_Type);
    if (o) ((PyFloatObject *)o)->ob_fval = v;
    return o;
}
double PyFloat_AsDouble(PyObject *o) {
    charge(1);
    if (PyFloat_Check(o)) return ((PyFloatObject *)o)->ob_fval;
    PyObject *f = help("as_double", 1, o);
    if (!f) return -1;
    double v = ((PyFloatObject *)f)->ob_fval;
    Py_DECREF(f);
    return v;
}
PyObject *PyUnicode_FromStringAndSize(const char *u, Py_ssize_t n) { charge(1); return text_object((const uint8_t *)u, n); }
PyObject *PyUnicode_FromString(const char *u) { return PyUnicode_FromStringAndSize(u, strlen(u)); }
PyObject *PyUnicode_DecodeUTF8(const char *u, Py_ssize_t n, const char *e) { return PyUnicode_FromStringAndSize(u, n); }
const char *PyUnicode_AsUTF8AndSize(PyObject *o, Py_ssize_t *n) {
    charge(1);
    if (!PyUnicode_Check(o)) { PyErr_SetString(PyExc_TypeError, "bad argument type for built-in operation"); return NULL; }
    PyASCIIObject *a = (PyASCIIObject *)o;
    if (a->state.ascii) { if (n) *n = a->length; return (char *)(a + 1); }
    if (n) *n = ((PyCompactUnicodeObject *)o)->utf8_length;
    return ((PyCompactUnicodeObject *)o)->utf8;
}
const char *PyUnicode_AsUTF8(PyObject *o) { return PyUnicode_AsUTF8AndSize(o, NULL); }
Py_ssize_t PyUnicode_GetLength(PyObject *o) { charge(1); return ((PyASCIIObject *)o)->length; }
PyObject *_PyObject_New(PyTypeObject *t) { charge(1); return object(t->tp_basicsize, t); }
PyObject *PyBytes_FromStringAndSize(const char *p, Py_ssize_t n) {
    charge(1);
    PyObject *o = object(offsetof(PyBytesObject, ob_sval) + n + 1, &PyBytes_Type);
    if (!o) return NULL;
    Py_SET_SIZE(o, n);
    if (p) memcpy(PyBytes_AS_STRING(o), p, n);
    return o;
}
int PyBytes_AsStringAndSize(PyObject *o, char **p, Py_ssize_t *n) {
    if (!PyBytes_Check(o)) { PyErr_Format(PyExc_TypeError, "expected bytes, %s found", Py_TYPE(o)->tp_name); return -1; }
    *p = PyBytes_AS_STRING(o); if (n) *n = Py_SIZE(o);
    return 0;
}
PyObject *PyTuple_New(Py_ssize_t n) { charge(1); return tuple_object(n); }
PyObject *PyList_New(Py_ssize_t n) { charge(1); return list_object(n); }
PyObject *PyList_AsTuple(PyObject *l) {
    PyObject *t = PyTuple_New(Py_SIZE(l));
    if (t) for (Py_ssize_t i = 0; i < Py_SIZE(l); i++) ((PyTupleObject *)t)->ob_item[i] = Py_XNewRef(((PyListObject *)l)->ob_item[i]);
    return t;
}
int PyList_Append(PyObject *l, PyObject *v) {
    if (!handle_of(l) || done(help("list_append", 2, l, v)) < 0) return -1;
    return sync_list(l) ? 0 : -1;
}
PyObject *PyDict_New(void) {
    charge(1);
    uint32_t h; if (px_gather(B.vm, DICT, NULL, 0, &h)) { set_error(h); return NULL; }
    return mirror_of(h);
}
int PyDict_SetItem(PyObject *d, PyObject *k, PyObject *v) { return done(help("setitem", 3, d, k, v)); }
int PyDict_SetItemString(PyObject *d, const char *k, PyObject *v) {
    PyObject *s = PyUnicode_FromString(k); int r = PyDict_SetItem(d, s, v); Py_DECREF(s); return r;
}
Py_ssize_t PyDict_Size(PyObject *d) { Shape s; charge(1); px_shape(B.vm, handle_of(d), &s); return s.len; }
/* The items stay with a list in the mirror until its next walk. */
int PyDict_Next(PyObject *d, Py_ssize_t *pos, PyObject **k, PyObject **v) {
    charge(1);
    PyObject **kept = (PyObject **)((PyDictObject *)d + 1);
    Py_ssize_t n = PyDict_Size(d);
    if (*pos == 0) {
        Py_XDECREF(*kept);
        if (!(*kept = list_object(2 * n)) || !fill(((PyListObject *)*kept)->ob_item, BLOCK(d)->handle, 2 * n)) return 0;
    }
    if (2 * *pos >= Py_SIZE(*kept)) return 0;
    if (k) *k = PyList_GET_ITEM(*kept, 2 * *pos);
    if (v) *v = PyList_GET_ITEM(*kept, 2 * *pos + 1);
    ++*pos;
    return 1;
}
PyObject *PyDict_GetItem(PyObject *d, PyObject *k) {
    PyObject *s = help("dict_get", 2, d, k), *none = mirror_of(helper("missing"));
    Py_DECREF(none);
    if (s == none) { Py_DECREF(s); return NULL; }
    return borrow(s);
}
PyObject *PyDict_GetItemString(PyObject *d, const char *k) {
    PyObject *s = PyUnicode_FromString(k), *r = s ? PyDict_GetItem(d, s) : NULL;
    Py_XDECREF(s);
    return r;
}

PyObject *PyObject_Call(PyObject *f, PyObject *args, PyObject *kw) {
    charge(1);
    size_t n = PyTuple_GET_SIZE(args); uint32_t hs[64];
    if (n > 64) pc_unported("a call of more than 64 arguments");
    for (size_t i = 0; i < n; i++) if (!(hs[i] = handle_of(PyTuple_GET_ITEM(args, i)))) return NULL;
    return call_handles(handle_of(f), hs, n, kw && PyDict_Size(kw) ? handle_of(kw) : 0);
}
PyObject *PyObject_CallNoArgs(PyObject *f) { charge(1); return call_handles(handle_of(f), NULL, 0, 0); }
PyObject *PyObject_CallOneArg(PyObject *f, PyObject *a) {
    charge(1);
    uint32_t h = handle_of(a);
    return h ? call_handles(handle_of(f), &h, 1, 0) : NULL;
}
PyObject *PyObject_GetAttr(PyObject *o, PyObject *n) { return help("getattr", 2, o, n); }
PyObject *PyObject_GetAttrString(PyObject *o, const char *n) {
    PyObject *s = PyUnicode_FromString(n), *r = PyObject_GetAttr(o, s); Py_DECREF(s); return r;
}
int PyObject_SetAttr(PyObject *o, PyObject *n, PyObject *v) { return done(help("setattr", 3, o, n, v)); }
int PyObject_SetAttrString(PyObject *o, const char *n, PyObject *v) {
    PyObject *s = PyUnicode_FromString(n); int r = PyObject_SetAttr(o, s, v); Py_DECREF(s); return r;
}
PyObject *PyObject_Str(PyObject *o) { return help("str", 1, o); }
PyObject *PyObject_Repr(PyObject *o) { return help("repr", 1, o); }
PyObject *PyObject_ASCII(PyObject *o) { return help("ascii", 1, o); }
int PyObject_IsTrue(PyObject *o) { return o == Py_True ? 1 : o == Py_False || o == Py_None ? 0 : truth(help("truth", 1, o)); }
PyObject *PyObject_GetItem(PyObject *o, PyObject *k) { return help("getitem", 2, o, k); }
int PyObject_SetItem(PyObject *o, PyObject *k, PyObject *v) { return done(help("setitem", 3, o, k, v)); }
PyObject *PyNumber_Add(PyObject *a, PyObject *b) { return help("add", 2, a, b); }
PyObject *PyNumber_Multiply(PyObject *a, PyObject *b) { return help("mul", 2, a, b); }
PyObject *PyNumber_Negative(PyObject *a) { return help("neg", 1, a); }
int PyType_IsSubtype(PyTypeObject *a, PyTypeObject *b) {
    if (a == b) return 1;
    if (!handle_of((PyObject *)a) || !handle_of((PyObject *)b)) return 0;
    return truth(help("issubclass", 2, a, b)) > 0;
}
PyObject *PyImport_ImportModule(const char *n) {
    PyObject *s = PyUnicode_FromString(n), *r = help("import_module", 1, s); Py_DECREF(s); return r;
}

/* Gives a C type its guest class. The slots stay unported in this slice, so an instance holds none of
   its C struct and only the class's identity, name and bases cross. */
int PyType_Ready(PyTypeObject *t) {
    /* The flag may come from an earlier machine, whose classes are gone. */
    if (ours(t) ? t->tp_flags & Py_TPFLAGS_READY : static_handle(t)) return 0;
    if (!t->tp_base) t->tp_base = &PyBaseObject_Type;
    const char *dot = strrchr(t->tp_name, '.');
    PyObject *name = PyUnicode_FromString(dot ? dot + 1 : t->tp_name), *dict = PyDict_New();
    if (dot) { PyObject *m = PyUnicode_FromStringAndSize(t->tp_name, dot - t->tp_name); PyDict_SetItemString(dict, "__module__", m); Py_DECREF(m); }
    uint32_t hs[4] = {handle_of(name), handle_of((PyObject *)t->tp_base), handle_of(dict), handle_of(Py_None)}, h = 0;
    uint32_t f = helper("make_class"), via = helper("call");
    settle();
    int32_t status = px_call(B.vm, f, hs, 4, 0, via, &h);
    while (status == ASKING) { serve(); status = px_resume(B.vm, &h); }
    px_free(B.vm, f); px_free(B.vm, via);
    Py_DECREF(name); Py_DECREF(dict);
    if (status != RETURNED) { if (status == RAISED) set_error(h); return -1; }
    B.ready[B.readied].type = t;
    bind(t, h, &B.ready[B.readied++].handle);
    if (ours(t)) BLOCK(t)->handle = h; else Py_SET_REFCNT(t, _Py_IMMORTAL_REFCNT);
    if (!Py_TYPE(t)) t->ob_base.ob_base.ob_type = &PyType_Type;
    if (!t->tp_dealloc) t->tp_dealloc = zembed_mirror_dealloc;
    t->tp_flags |= Py_TPFLAGS_READY;
    return 0;
}

static Extra *extra(PyObject *m) { return (Extra *)(m + 1); }
int PyModule_AddFunctions(PyObject *m, PyMethodDef *f) {
    const char *module = extra(m)->def->m_name;
    PyObject *owner = PyUnicode_FromString(module);
    int ok = owner != NULL;
    for (; ok && f && f->ml_name; f++) {
        if (B.count == B.room) B.functions = realloc(B.functions, (B.room = B.room ? 2 * B.room : 256) * sizeof(Function));
        B.functions[B.count++] = (Function){f};
        charge(1);
        uint32_t h;
        if (px_function(B.vm, BLOCK(m)->handle, (const uint8_t *)f->ml_name, strlen(f->ml_name), &h)) { set_error(h); ok = 0; break; }
        PyObject *o = mirror_of(h);
        if (!o) { ok = 0; break; }
        *(PyMethodDef **)(o + 1) = f;
        ok = done(help("set_builtin_module", 2, o, owner)) == 0 && PyObject_SetAttrString(m, f->ml_name, o) == 0;
        if (ok && f->ml_doc) {
            PyObject *key = PyUnicode_FromFormat("%s.%s", module, f->ml_name), *doc = PyUnicode_FromString(f->ml_doc);
            ok = key && doc && done(help("register_doc", 2, key, doc)) == 0;
            Py_XDECREF(key); Py_XDECREF(doc);
        }
        Py_DECREF(o);
    }
    Py_XDECREF(owner);
    return ok ? 0 : -1;
}
PyObject *PyModule_Create2(PyModuleDef *def, int version) {
    charge(1);
    uint32_t h;
    if (px_module(B.vm, (const uint8_t *)def->m_name, strlen(def->m_name), &h)) { set_error(h); return NULL; }
    PyObject *m = mirror_of(h);
    extra(m)->def = def;
    if (def->m_size > 0) extra(m)->state = PyObject_Calloc(1, def->m_size);
    if (def->m_doc) { PyObject *d = PyUnicode_FromString(def->m_doc); PyObject_SetAttrString(m, "__doc__", d); Py_DECREF(d); }
    return PyModule_AddFunctions(m, def->m_methods) < 0 ? NULL : m;
}
void *PyModule_GetState(PyObject *m) { return extra(m)->state; }
PyModuleDef *PyModule_GetDef(PyObject *m) { return extra(m)->def; }
int PyModule_AddObjectRef(PyObject *m, const char *n, PyObject *v) { return v ? PyObject_SetAttrString(m, n, v) : -1; }
int PyModule_Add(PyObject *m, const char *n, PyObject *v) { int r = PyModule_AddObjectRef(m, n, v); Py_XDECREF(v); return r; }
int PyModule_AddIntConstant(PyObject *m, const char *n, long v) { return PyModule_Add(m, n, PyLong_FromLong(v)); }
int PyModule_AddStringConstant(PyObject *m, const char *n, const char *v) { return PyModule_Add(m, n, PyUnicode_FromString(v)); }
