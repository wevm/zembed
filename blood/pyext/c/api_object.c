/* The object protocol of the C API, from src/python/capi/api_object.zig: attributes, calls, comparison,
 * items and iteration. Each function runs the operation in the guest through a helper of `helpers.py`,
 * so C sees the same semantics as Python code. */

static Object *helper(const char *name, Object *const *args, u32 n) { return call_helper(enter(), name, args, n); }

/* The truth of a helper's result: 1, 0, or -1 with the error indicator set. */
static int helper_bool(const char *name, Object *const *args, u32 n) {
    OWNED r = helper(name, args, n);
    return r == NULL ? -1 : r == Py_True;
}

/* A helper called for its effect: 0, or -1 with the error indicator set. */
static int helper_void(const char *name, Object *const *args, u32 n) { return done(helper(name, args, n)) ? 0 : -1; }

/* A test whose error reads as false, as CPython's `Check` functions report it. */
static int quiet(int r) {
    if (r >= 0) return r;
    PyErr_Clear();
    return 0;
}

Object *PyObject_GetAttr(Object *o, Object *name) { return HELP("getattr", o, name); }

Object *PyObject_GetAttrString(Object *o, const char *name) {
    OWNED n = PyUnicode_FromString(name);
    return n == NULL ? NULL : PyObject_GetAttr(o, n);
}

int PyObject_SetAttr(Object *o, Object *name, Object *v) {
    return v == NULL ? HELP_VOID("delattr", o, name) : HELP_VOID("setattr", o, name, v);
}

int PyObject_SetAttrString(Object *o, const char *name, Object *v) {
    OWNED n = PyUnicode_FromString(name);
    return n == NULL ? -1 : PyObject_SetAttr(o, n, v);
}

#undef PyObject_DelAttr
#undef PyObject_DelAttrString
int PyObject_DelAttr(Object *o, Object *name) { return PyObject_SetAttr(o, name, NULL); }
int PyObject_DelAttrString(Object *o, const char *name) { return PyObject_SetAttrString(o, name, NULL); }

int PyObject_HasAttr(Object *o, Object *name) { return quiet(HELP_BOOL("hasattr", o, name)); }

int PyObject_HasAttrString(Object *o, const char *name) {
    OWNED n = PyUnicode_FromString(name);
    if (n != NULL) return PyObject_HasAttr(o, n);
    PyErr_Clear();
    return 0;
}

int PyObject_HasAttrWithError(Object *o, Object *name) { return HELP_BOOL("hasattr", o, name); }

/* 1 and the attribute, 0 and NULL when it is missing, or -1 with the indicator set. */
int PyObject_GetOptionalAttr(Object *o, Object *name, Object **result) {
    *result = PyObject_GetAttr(o, name);
    if (*result != NULL) return 1;
    Bridge *b = get();
    TEMPS(b);
    Value cls;
    if (!class_value(b, (Type *)PyExc_AttributeError, &cls)) return -1;
    if (!px_is_instance(VM(b), value_of(b, ERROR_SLOT), cls)) return -1;
    PyErr_Clear();
    return 0;
}

int PyObject_GetOptionalAttrString(Object *o, const char *name, Object **result) {
    OWNED n = PyUnicode_FromString(name);
    return n == NULL ? -1 : PyObject_GetOptionalAttr(o, n, result);
}

Object *PyObject_GenericGetAttr(Object *o, Object *name) { return HELP("generic_getattr", o, name); }

int PyObject_GenericSetAttr(Object *o, Object *name, Object *v) {
    return v == NULL ? HELP_VOID("generic_delattr", o, name) : HELP_VOID("generic_setattr", o, name, v);
}

static Err instance_dict(Bridge *b, Object *o, Value *out) {
    Value v;
    TRY(from_c(b, o, &v));
    return px_ensure_dict(VM(b), v, out);
}

/* The instance dict of `o`, created on first read. It reads the guest twin's dict without a lookup,
 * since a type's `__dict__` getset that calls this would otherwise call itself. */
Object *PyObject_GenericGetDict(Object *o, void *context) {
    (void)context;
    Bridge *b = enter();
    TEMPS(b);
    Value d;
    return GUEST(b, instance_dict(b, o, &d)) ? to_c(b, d) : NULL;
}

Object *PyObject_Repr(Object *o) { return HELP("repr", o); }
Object *PyObject_Str(Object *o) { return HELP("str", o); }
Object *PyObject_ASCII(Object *o) { return HELP("ascii", o); }
Object *PyObject_Bytes(Object *o) { return HELP("bytes", o); }
Object *PyObject_Format(Object *o, Object *spec) { return spec == NULL ? HELP("format", o) : HELP("format", o, spec); }

/* The guest hashes in 64 bits. A 32-bit `Py_hash_t` keeps the low half, so every hash C reads fits it,
 * and -1 stays the error value. */
Py_hash_t PyObject_Hash(Object *o) {
    OWNED r = HELP("hash", o);
    if (r == NULL) return -1;
    long long full = PyLong_AsLongLong(r);
    if (full == -1 && PyErr_Occurred() != NULL) return -1;
    return (Py_hash_t)full == -1 ? -2 : (Py_hash_t)full;
}

Py_hash_t PyObject_HashNotImplemented(Object *o) {
    raise_fmt(enter(), "TypeError", "unhashable type: '%s'", Py_TYPE(o)->tp_name);
    return -1;
}

int PyObject_IsTrue(Object *o) {
    if (o == Py_True) return 1;
    if (o == Py_False || o == Py_None) return 0;
    return HELP_BOOL("truth", o);
}

int PyObject_Not(Object *o) {
    int t = PyObject_IsTrue(o);
    return t < 0 ? t : 1 - t;
}

Object *PyObject_RichCompare(Object *a, Object *b, int op) {
    OWNED o = PyLong_FromLong(op);
    return o == NULL ? NULL : HELP("compare", a, b, o);
}

/* Identity implies equality, as CPython assumes. */
int PyObject_RichCompareBool(Object *a, Object *b, int op) {
    if (a == b && (op == Py_EQ || op == Py_NE)) return op == Py_EQ;
    OWNED r = PyObject_RichCompare(a, b, op);
    return r == NULL ? -1 : PyObject_IsTrue(r);
}

Object *PyObject_Call(Object *callable, Object *args, Object *kwargs) {
    Bridge *b = enter();
    return call_python(b, callable, args == NULL ? NULL : tuple_items(args), args == NULL ? 0 : tuple_len(args), kwargs);
}

Object *PyObject_CallObject(Object *callable, Object *args) { return PyObject_Call(callable, args, NULL); }
Object *PyObject_CallNoArgs(Object *callable) { return call_python(enter(), callable, NULL, 0, NULL); }
Object *PyObject_CallOneArg(Object *callable, Object *arg) { return call_python(enter(), callable, &arg, 1, NULL); }

/* Sets `out` to the keyword arguments of a vectorcall as a new dict, or to NULL when it has none.
 * Returns false with the error indicator set. */
static bool vector_kwargs(Object *const *args, size_t n, Object *names, Object **out) {
    *out = NULL;
    if (names == NULL) return true;
    Object *d = PyDict_New();
    if (d == NULL) return false;
    for (size_t i = 0; i < tuple_len(names); i++) {
        if (PyDict_SetItem(d, tuple_items(names)[i], args[n + i]) >= 0) continue;
        decref(d);
        return false;
    }
    *out = d;
    return true;
}

static size_t vector_count(size_t nargsf) { return nargsf & ~PY_VECTORCALL_ARGUMENTS_OFFSET; }

Object *PyObject_Vectorcall(Object *callable, Object *const *args, size_t nargsf, Object *kwnames) {
    Bridge *b = enter();
    size_t n = vector_count(nargsf);
    OWNED kw = NULL;
    return vector_kwargs(args, n, kwnames, &kw) ? call_python(b, callable, args, n, kw) : NULL;
}

Object *PyObject_VectorcallDict(Object *callable, Object *const *args, size_t nargsf, Object *kwargs) {
    return call_python(enter(), callable, args, vector_count(nargsf), kwargs);
}

Object *PyObject_VectorcallMethod(Object *name, Object *const *args, size_t nargsf, Object *kwnames) {
    size_t n = vector_count(nargsf);
    assert(n >= 1);
    OWNED method = PyObject_GetAttr(args[0], name);
    return method == NULL ? NULL : PyObject_Vectorcall(method, args + 1, n - 1, kwnames);
}

/* The widest call `PyVectorcall_Call` passes, positional and keyword arguments together. */
#define MAX_VECTOR_ARGS 64

/* Call the vectorcall function that `callable` stores at its type's offset, with the arguments of a
 * tuple and a dict. A type's `tp_call` is often this function, so it must not call the object again
 * through Python. */
Object *PyVectorcall_Call(Object *callable, Object *tuple, Object *kwargs) {
    Bridge *b = enter();
    Ssize offset = Py_TYPE(callable)->tp_vectorcall_offset;
    void *f = offset > 0 ? *(void **)((char *)callable + offset) : NULL;
    if (f == NULL) {
        raise_msg(b, "TypeError", "the object does not support vectorcall");
        return NULL;
    }
    size_t n = (size_t)PyTuple_Size(tuple), keywords = kwargs == NULL ? 0 : (size_t)PyDict_Size(kwargs);
    if (n + keywords > MAX_VECTOR_ARGS) {
        raise_msg(b, "SystemError", "a vectorcall passes too many arguments");
        return NULL;
    }
    Object *argv[MAX_VECTOR_ARGS], *k, *v;
    for (size_t i = 0; i < n; i++) if ((argv[i] = PyTuple_GetItem(tuple, (Ssize)i)) == NULL) return NULL;
    if (keywords == 0) return (Object *)CALL4(f, callable, argv, n, NULL);
    OWNED names = PyTuple_New((Ssize)keywords);
    if (names == NULL) return NULL;
    Ssize pos = 0;
    size_t i = 0;
    for (; i < keywords && PyDict_Next(kwargs, &pos, &k, &v) != 0; i++) {
        incref(k);
        PyTuple_SetItem(names, (Ssize)i, k);
        argv[n + i] = v;
    }
    assert(i == keywords);
    return (Object *)CALL4(f, callable, argv, n, names);
}

Object *PyObject_Type(Object *o) {
    Object *t = (Object *)Py_TYPE(o);
    incref(t);
    return t;
}

Ssize PyObject_Size(Object *o) {
    OWNED r = HELP("len", o);
    return r == NULL ? -1 : PyLong_AsSsize_t(r);
}

#undef PyObject_Length
Ssize PyObject_Length(Object *o) { return PyObject_Size(o); }

Ssize PyObject_LengthHint(Object *o, Ssize fallback) {
    OWNED d = PyLong_FromSsize_t(fallback);
    if (d == NULL) return -1;
    OWNED r = HELP("length_hint", o, d);
    return r == NULL ? -1 : PyLong_AsSsize_t(r);
}

Object *PyObject_GetItem(Object *o, Object *key) { return HELP("getitem", o, key); }
int PyObject_SetItem(Object *o, Object *key, Object *v) { return HELP_VOID("setitem", o, key, v); }
int PyObject_DelItem(Object *o, Object *key) { return HELP_VOID("delitem", o, key); }

Object *PyMapping_GetItemString(Object *o, const char *key) {
    OWNED k = PyUnicode_FromString(key);
    return k == NULL ? NULL : PyObject_GetItem(o, k);
}

Object *PyObject_GetIter(Object *o) { return HELP("iter", o); }

Object *PyObject_SelfIter(Object *o) {
    incref(o);
    return o;
}

/* Whether `o` is the marker the helpers return for a missing item, or -1 with an exception set. */
static int is_missing(Bridge *b, Object *o) {
    TEMPS(b);
    Value missing, v;
    if (!GUEST(b, helper_value(b, "missing", &missing)) || !guest_value(b, o, &v)) return -1;
    return px_same(VM(b), v, missing) != 0;
}

/* The next item, or NULL with no exception set at the end of the iteration. */
Object *PyIter_Next(Object *it) {
    Bridge *b = enter();
    Object *r = HELP("next_or_missing", it);
    if (r == NULL) return NULL;
    if (is_missing(b, r) == 0) return r;
    decref(r);
    return NULL;
}

int PyIter_Check(Object *o) { return Py_TYPE(o) != NULL && Py_TYPE(o)->tp_iternext != NULL; }
int PyObject_IsInstance(Object *o, Object *cls) { return HELP_BOOL("isinstance", o, cls); }
int PyObject_IsSubclass(Object *o, Object *cls) { return HELP_BOOL("issubclass", o, cls); }
int PyCallable_Check(Object *o) { return quiet(HELP_BOOL("callable", o)); }
Object *PyObject_Dir(Object *o) { return o == NULL ? NULL : HELP("dir", o); }
void PyObject_ClearWeakRefs(Object *o) { (void)o; }

/* The builtins live as long as the machine, so the borrowed result stays valid. */
Object *PyEval_GetBuiltins(void) {
    Bridge *b = enter();
    Object *d = call_helper(b, "builtins", NULL, 0);
    if (d == NULL) return NULL;
    if (contains(&b->heap, d) && (header(&b->heap, d)->flags & IMMORTAL) == 0) {
        header(&b->heap, d)->flags |= IMMORTAL;
        return d;
    }
    decref(d);
    return d;
}

/* `sys` keeps its attributes, and the mirror table keeps one mirror per object, so the borrowed result
 * stays valid while `sys` holds it. */
Object *PySys_GetObject(const char *name) {
    OWNED n = PyUnicode_FromString(name);
    if (n == NULL) return NULL;
    Object *r = HELP("sys_get", n);
    if (r == NULL || r == Py_None) return NULL;
    Bridge *b = get();
    if (contains(&b->heap, r) && (header(&b->heap, r)->flags & BORROWED) == 0) {
        header(&b->heap, r)->flags |= BORROWED;
        return r;
    }
    decref(r);
    return r;
}

/* The one interpreter and its one thread, whose lock C always holds. */

#undef Py_EnterRecursiveCall
#undef Py_LeaveRecursiveCall
int Py_EnterRecursiveCall(const char *where) { return (void)where, 0; }
void Py_LeaveRecursiveCall(void) {}
int Py_IsInitialized(void) { return 1; }
PyGILState_STATE PyGILState_Ensure(void) { return (PyGILState_STATE)1; }
void PyGILState_Release(PyGILState_STATE state) { (void)state; }
int PyGILState_Check(void) { return 1; }

/* The one interpreter's state, which C compares by address only. */
static uintptr_t interp_state[64];
#define INTERP ((PyInterpreterState *)interp_state)

/* The one thread's state. C reads `interp` from it, as `PyThreadState_Get()->interp`, and expects the
 * main interpreter there. */
static struct { void *prev, *next, *interp; uintptr_t rest[61]; } thread_state = {.interp = interp_state};
#define THREAD ((PyThreadState *)&thread_state)
_Static_assert(offsetof(PyThreadState, interp) == 2 * sizeof(void *), "`interp` is the third word");

PyThreadState *PyEval_SaveThread(void) { return THREAD; }
void PyEval_RestoreThread(PyThreadState *state) { (void)state; }
#undef PyThreadState_Get
PyThreadState *PyThreadState_Get(void) { return THREAD; }
PyInterpreterState *PyInterpreterState_Get(void) { return INTERP; }
PyInterpreterState *PyInterpreterState_Main(void) { return INTERP; }
#undef PyMutex_Lock
#undef PyMutex_Unlock
void PyMutex_Lock(PyMutex *m) { *(u8 *)m = 1; }
void PyMutex_Unlock(PyMutex *m) { *(u8 *)m = 0; }
