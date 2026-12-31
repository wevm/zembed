/* The C API's core functions as C symbols, from src/python/capi/api.zig: reference counts, memory, the
 * error indicator, objects C allocates, modules and extension init. Every function charges one unit of
 * fuel (PY-001, Fuel). The protocols on numbers, sequences, mappings and strings live in the other
 * `api_*.c` files. */

/* The current bridge, after one unit of fuel for the call. */
static Bridge *enter(void) {
    Bridge *b = get();
    charge(b, 1);
    return b;
}

/* Raises `cls(msg)` into the error indicator, for a builtin class by its name. */
static void raise_msg(Bridge *b, const char *cls, const char *msg) {
    TEMPS(b);
    (void)GUEST(b, px_raise(VM(b), cls, msg));
}

__attribute__((format(printf, 3, 4))) static void raise_fmt(Bridge *b, const char *cls, const char *format, ...) {
    char text[513];
    va_list args;
    va_start(args, format);
    vsnprintf(text, sizeof text, format, args);
    va_end(args);
    raise_msg(b, cls, text);
}

/* Sets `out` to the guest value of `o` inside C, or returns false with the error indicator set. */
static bool guest_value(Bridge *b, Object *o, Value *out) { return GUEST(b, from_c(b, o, out)); }

/* Drops a reference a call returned and C ignores, and returns whether there was one. */
static bool done(Object *o) {
    if (o != NULL) decref(o);
    return o != NULL;
}


void Zembed_Charge(long n) { charge(get(), n > 0 ? (u64)n : 0); }

#undef _Py_Dealloc
#undef Py_IncRef
#undef Py_DecRef
void _Py_Dealloc(Object *o) { dealloc(o); }
void Py_IncRef(Object *o) { if (o != NULL) incref(o); }
void Py_DecRef(Object *o) { if (o != NULL) decref(o); }
void _Py_IncRef(Object *o) { incref(o); }
void _Py_DecRef(Object *o) { decref(o); }

/* The deallocator of mirrors and of objects C built. */
void zembed_mirror_dealloc(Object *o) { dealloc_mirror(get(), o); }

/* The deallocator a C type without its own takes: free the object through its type. */
void zembed_instance_dealloc(Object *o) {
    Type *ty = Py_TYPE(o);
    if (ty->tp_free != NULL) CALL_VOID1(ty->tp_free, o); else PyObject_Free(o);
    if ((ty->tp_flags & Py_TPFLAGS_HEAPTYPE) != 0) decref((Object *)ty);
}

static void *c_alloc(size_t n, bool zero) {
    Bridge *b = get();
    void *p = heap_alloc(&b->heap, n ? n : 1);
    if (p != NULL && zero) memset(p, 0, n);
    return p;
}

static void *c_realloc(void *p, size_t n) {
    if (p == NULL) return c_alloc(n, false);
    return heap_realloc(&get()->heap, p, n ? n : 1);
}

static void *c_calloc(size_t count, size_t size) {
    size_t n;
    return __builtin_mul_overflow(count, size, &n) ? NULL : c_alloc(n, true);
}

/* Free C memory. A C instance with a twin leaves the mirror table too (law X3). */
static void c_free(void *p) {
    if (p == NULL) return;
    Bridge *b = get();
    Header *hd = header(&b->heap, p);
    if (hd->kind == INSTANCE && hd->handle != 0) {
        free_handle(b, hd->handle);
        hd->handle = 0;
    }
    heap_free(&b->heap, p);
}

/* The heap of C that runs outside every machine: constructors of C++ globals, which a native host runs
 * as it loads and a wasm host as it instantiates, and their destructors at exit. It belongs to the
 * process, so a spin lock serializes it: a machine on another thread may free a global's block. */
#define PROCESS_SIZE (1u << 20)
static _Alignas(16) u8 process_buffer[PROCESS_SIZE];
static Heap process_heap;
static bool process_ready;
static bool process_lock;

static Heap *process_acquire(void) {
    while (__atomic_exchange_n(&process_lock, true, __ATOMIC_ACQUIRE)) {}
    if (!process_ready) heap_init(&process_heap, process_buffer, PROCESS_SIZE);
    process_ready = true;
    return &process_heap;
}

static void process_release(void) { __atomic_store_n(&process_lock, false, __ATOMIC_RELEASE); }

static bool process_owns(const void *p) {
    uintptr_t at = (uintptr_t)p, base = (uintptr_t)process_buffer;
    return at >= base && at < base + PROCESS_SIZE;
}

void *zembed_rt_alloc(size_t size, size_t alignment) {
    size_t n = size ? size : 1, a = alignment ? alignment : 1;
    Bridge *b = running();
    if (b != NULL) return alloc_aligned(&b->heap, n, a);
    void *p = alloc_aligned(process_acquire(), n, a);
    process_release();
    return p;
}

void *zembed_rt_realloc(void *p, size_t size) {
    if (p == NULL) return zembed_rt_alloc(size, 16);
    if (process_owns(p)) {
        void *q = heap_realloc(process_acquire(), p, size ? size : 1);
        process_release();
        return q;
    }
    return running() == NULL ? NULL : c_realloc(p, size);
}

/* Free a block of either heap. A machine's block freed outside its C calls, by a global's destructor
 * at exit, leaks with its machine's buffer. */
void zembed_rt_free(void *p) {
    if (p == NULL) return;
    if (process_owns(p)) {
        heap_free(process_acquire(), p);
        process_release();
        return;
    }
    if (running() != NULL) c_free(p);
}

void *PyMem_Malloc(size_t n) { return c_alloc(n, false); }
void *PyMem_Calloc(size_t count, size_t size) { return c_calloc(count, size); }
void *PyMem_Realloc(void *p, size_t n) { return c_realloc(p, n); }
void PyMem_Free(void *p) { c_free(p); }
void *PyMem_RawMalloc(size_t n) { return c_alloc(n, false); }
void *PyMem_RawCalloc(size_t count, size_t size) { return c_calloc(count, size); }
void *PyMem_RawRealloc(void *p, size_t n) { return c_realloc(p, n); }
void PyMem_RawFree(void *p) { c_free(p); }
void *PyObject_Malloc(size_t n) { return c_alloc(n, false); }
void *PyObject_Calloc(size_t count, size_t size) { return c_calloc(count, size); }
void *PyObject_Realloc(void *p, size_t n) { return c_realloc(p, n); }
void PyObject_Free(void *p) { c_free(p); }
void PyObject_GC_Del(void *p) { c_free(p); }
void PyObject_GC_Track(void *p) { (void)p; }
void PyObject_GC_UnTrack(void *p) { (void)p; }
int PyObject_GC_IsTracked(Object *p) { return (void)p, 0; }
int PyTraceMalloc_Track(unsigned domain, uintptr_t p, size_t size) { return (void)domain, (void)p, (void)size, 0; }
int PyTraceMalloc_Untrack(unsigned domain, uintptr_t p) { return (void)domain, (void)p, 0; }

/* Mark C memory as an instance of `ty`, whose twin the first crossing makes. */
static void init_object(Object *o, Type *ty) {
    o->ob_refcnt = 1;
    o->ob_type = ty;
    if ((ty->tp_flags & Py_TPFLAGS_HEAPTYPE) != 0) incref((Object *)ty);
    Bridge *b = get();
    if (!contains(&b->heap, o)) return;
    Header *hd = header(&b->heap, o);
    hd->kind = INSTANCE;
    hd->handle = 0;
}

Object *PyObject_Init(Object *o, Type *ty) {
    if (o == NULL) return PyErr_NoMemory();
    init_object(o, ty);
    return o;
}

PyVarObject *PyObject_InitVar(PyVarObject *o, Type *ty, Ssize n) {
    if (o == NULL) return (PyVarObject *)PyErr_NoMemory();
    init_object((Object *)o, ty);
    o->ob_size = n;
    return o;
}

Object *_PyObject_New(Type *ty) { return PyObject_Init(c_alloc((size_t)ty->tp_basicsize, false), ty); }
PyVarObject *_PyObject_NewVar(Type *ty, Ssize n) {
    return PyObject_InitVar(c_alloc((size_t)(ty->tp_basicsize + n * ty->tp_itemsize), false), ty, n);
}
Object *_PyObject_GC_New(Type *ty) { return _PyObject_New(ty); }
PyVarObject *_PyObject_GC_NewVar(Type *ty, Ssize n) { return _PyObject_NewVar(ty, n); }

Object *PyType_GenericAlloc(Type *ty, Ssize n) {
    Object *p = c_alloc((size_t)(ty->tp_basicsize + (n + 1) * ty->tp_itemsize), true);
    if (p == NULL) return PyErr_NoMemory();
    init_object(p, ty);
    if (ty->tp_itemsize != 0) ((PyVarObject *)p)->ob_size = n;
    return p;
}

Object *PyType_GenericNew(Type *ty, Object *args, Object *kwargs) {
    (void)args, (void)kwargs;
    if (ty->tp_alloc == NULL) return PyType_GenericAlloc(ty, 0);
    return (Object *)CALL2(ty->tp_alloc, ty, 0);
}

int PyType_Ready(Type *ty) { return ready(enter(), ty); }
unsigned long PyType_GetFlags(Type *ty) { return ty->tp_flags; }
void PyType_Modified(Type *ty) { (void)ty; }

int PyType_IsSubtype(Type *a, Type *t) {
    u32 steps = 0;
    for (Type *at = a; at != NULL && steps <= 64; at = at->tp_base, steps++) if (at == t) return 1;
    Bridge *b = get();
    Value x, y;
    if (!class_value(b, a, &x) || !class_value(b, t, &y)) return 0;
    return px_is_subclass(VM(b), x, y) != 0;
}

/* The error indicator. */

static Type *type_of_value(Bridge *b, Value v) {
    TEMPS(b);
    return type_of(b, px_class_of(VM(b), v));
}

static bool error_set(Bridge *b) { return value_of(b, ERROR_SLOT) != NONE; }

Object *PyErr_Occurred(void) {
    Bridge *b = get();
    if (!error_set(b)) return NULL;
    Type *ty = type_of_value(b, value_of(b, ERROR_SLOT));
    if (ty != NULL) return (Object *)ty;
    set_memory_error(b);
    return PyExc_MemoryError;
}

void PyErr_Clear(void) { set_error(get(), NONE); }

Object *PyErr_NoMemory(void) { return no_memory(get()); }

static void set_object(Bridge *b, Object *ty, Object *v);

void PyErr_SetString(Object *ty, const char *msg) {
    Bridge *b = enter();
    OWNED arg = PyUnicode_FromString(msg);
    if (arg != NULL) set_object(b, ty, arg);
}

void PyErr_SetObject(Object *ty, Object *v) { set_object(enter(), ty, v != NULL ? v : Py_None); }
void PyErr_SetNone(Object *ty) { set_object(enter(), ty, Py_None); }

/* Set the indicator to `ty(v)`, or to `ty(*v)` for a tuple, as CPython creates it, or to `v` when it
 * already is an instance of `ty`. */
static void set_object(Bridge *b, Object *ty, Object *v) {
    TEMPS(b);
    Value cls, inst, e;
    if (!guest_value(b, ty, &cls) || !guest_value(b, v, &inst)) return;
    if (px_is_class(VM(b), cls) && px_is_instance(VM(b), inst, cls)) return set_error(b, inst);
    Object *const *args = &v;
    size_t n = v == Py_None ? 0 : 1;
    if (contains(&b->heap, v) && shape_of(header(&b->heap, v)) == SHAPE_TUPLE) {
        args = tuple_items(v);
        n = tuple_len(v);
        for (size_t i = 0; i < n; i++) assert(args[i] != NULL);
    }
    OWNED made = call_python(b, ty, args, n, NULL);
    if (made == NULL || !guest_value(b, made, &e)) return;
    if (!px_is_exception(VM(b), e)) return raise_msg(b, "TypeError", "exceptions must derive from BaseException");
    set_error(b, e);
}

/* The indicator's exception as a new reference, cleared, or NULL when none is set. A C heap without room
 * for its mirror turns it into the MemoryError that the bridge holds. */
static Object *take_error(Bridge *b) {
    TEMPS(b);
    Value e = take_value(b, ERROR_SLOT);
    if (e == NONE) return NULL;
    Object *o = to_c(b, e);
    if (o != NULL) return o;
    set_error(b, NONE);
    incref(b->last_error);
    return b->last_error;
}

void PyErr_Fetch(Object **ty, Object **v, Object **tb) {
    Object *e = take_error(enter());
    *v = e;
    *tb = NULL;
    *ty = e == NULL ? NULL : (Object *)Py_TYPE(e);
    if (e != NULL) incref(*ty);
}

void PyErr_Restore(Object *ty, Object *v, Object *tb) {
    Bridge *b = enter();
    if (tb != NULL) decref(tb);
    if (ty == NULL) {
        if (v != NULL) decref(v);
        return PyErr_Clear();
    }
    set_object(b, ty, v != NULL ? v : Py_None);
    decref(ty);
    if (v != NULL) decref(v);
}

void PyErr_NormalizeException(Object **ty, Object **v, Object **tb) {
    (void)tb;
    Bridge *b = enter();
    TEMPS(b);
    Value e;
    if (*ty == NULL) return;
    if (*v != NULL && guest_value(b, *v, &e) && px_is_exception(VM(b), e)) return;
    Object *arg = *v != NULL ? *v : Py_None;
    Object *made = call_python(b, *ty, &arg, arg == Py_None ? 0 : 1, NULL);
    if (made == NULL) return;
    if (*v != NULL) decref(*v);
    *v = made;
}

Object *PyErr_GetRaisedException(void) { return take_error(enter()); }

void PyErr_SetRaisedException(Object *e) {
    Bridge *b = enter();
    TEMPS(b);
    if (e == NULL) return PyErr_Clear();
    Value v;
    if (guest_value(b, e, &v)) set_error(b, v);
    decref(e);
}

Object *PyErr_GetHandledException(void) {
    Bridge *b = enter();
    TEMPS(b);
    Value h = px_handled(VM(b));
    return h == NONE ? NULL : to_c(b, h);
}

/* Make `exc`, or none, the exception that `sys.exc_info` reports, as an `except` block does. The
 * guest's root holds the exception, so C keeps its reference. */
void PyErr_SetHandledException(Object *exc) {
    Bridge *b = enter();
    TEMPS(b);
    Value v = NONE;
    if (exc == NULL || guest_value(b, exc, &v)) px_set_handled(VM(b), v);
}

void PyErr_GetExcInfo(Object **ty, Object **v, Object **tb) {
    Object *e = PyErr_GetHandledException();
    *v = e;
    *ty = *tb = NULL;
    if (e == NULL) return;
    *ty = (Object *)Py_TYPE(e);
    incref(*ty);
    *tb = PyException_GetTraceback(e);
}

/* Set the handled exception from its value, as CPython 3.11 and later do. The type and traceback
 * follow from the value, and the call steals all three references. */
void PyErr_SetExcInfo(Object *ty, Object *v, Object *tb) {
    PyErr_SetHandledException(v);
    if (ty != NULL) decref(ty);
    if (v != NULL) decref(v);
    if (tb != NULL) decref(tb);
}

static Err traceback_here(Bridge *b, Object *frame) {
    TEMPS(b);
    Value e = value_of(b, ERROR_SLOT), f;
    if (e == NONE || !px_is_exception(VM(b), e) || !guest_value(b, frame, &f)) return OK;
    if (!is_ref(f) || px_kind(VM(b), f) != G_FRAME) return OK;
    return px_add_traceback(VM(b), e, f);
}

/* Prepend an entry for `frame` to the raised exception's traceback, as CPython does. Cython's limited
 * API passes the frame of its `_getframe()` code, named after the C function and its line. Its
 * `__Pyx_GetException` then reads the traceback and releases it unchecked. */
int PyTraceBack_Here(PyFrameObject *frame) {
    Bridge *b = enter();
    if (frame == NULL) return 0;
    return GUEST(b, traceback_here(b, (Object *)frame)) ? 0 : -1;
}

static Object *get_attr_string(Bridge *b, Object *o, const char *name) {
    OWNED n = PyUnicode_FromStringAndSize(name, (Ssize)strlen(name));
    return n == NULL ? NULL : HELPER(b, "getattr", o, n);
}

Object *PyException_GetTraceback(Object *e) {
    Object *tb = get_attr_string(enter(), e, "__traceback__");
    if (tb != Py_None) return tb;
    decref(tb);
    return NULL;
}

int PyErr_GivenExceptionMatches(Object *given, Object *exc) {
    Bridge *b = enter();
    TEMPS(b);
    Value g, e;
    if (given == NULL || exc == NULL || !guest_value(b, given, &g) || !guest_value(b, exc, &e)) return 0;
    return px_matches(VM(b), g, e) != 0;
}

int PyErr_ExceptionMatches(Object *exc) {
    Bridge *b = enter();
    TEMPS(b);
    Value e;
    if (!error_set(b) || exc == NULL || !guest_value(b, exc, &e)) return 0;
    return px_matches(VM(b), value_of(b, ERROR_SLOT), e) != 0;
}

#undef PyErr_BadInternalCall
void PyErr_BadInternalCall(void) { raise_msg(enter(), "SystemError", "bad argument to internal function"); }
void _PyErr_BadInternalCall(const char *file, int line) {
    raise_fmt(enter(), "SystemError", "%s:%d: bad argument to internal function", file, line);
}

int PyErr_BadArgument(void) {
    raise_msg(enter(), "TypeError", "bad argument type for built-in operation");
    return 0;
}

int PyErr_CheckSignals(void) { return enter()->fuel_out ? -1 : 0; }

Object *PyErr_NewException(const char *name, Object *base, Object *dict) {
    Bridge *b = enter();
    OWNED n = PyUnicode_FromString(name);
    if (n == NULL) return NULL;
    return HELPER(b, "new_exception", n, base != NULL ? base : PyExc_Exception, dict != NULL ? dict : Py_None);
}

Object *PyErr_NewExceptionWithDoc(const char *name, const char *doc, Object *base, Object *dict) {
    (void)doc;
    return PyErr_NewException(name, base, dict);
}

int PyErr_WarnEx(Object *category, const char *msg, Ssize level) {
    (void)level;
    Bridge *b = enter();
    OWNED m = PyUnicode_FromString(msg);
    if (m == NULL) return -1;
    return done(HELPER(b, "warn", m, category != NULL ? category : PyExc_RuntimeWarning)) ? 0 : -1;
}

void PyErr_Print(void) { PyErr_PrintEx(0); }

void PyErr_PrintEx(int set_sys) {
    (void)set_sys;
    Bridge *b = enter();
    OWNED e = take_error(b);
    if (e != NULL && !done(HELPER(b, "print_exception", e))) PyErr_Clear();
}

void PyErr_WriteUnraisable(Object *o) {
    Bridge *b = enter();
    OWNED e = take_error(b);
    if (e != NULL && !done(HELPER(b, "unraisable", e, o != NULL ? o : Py_None))) PyErr_Clear();
}

static void set_exc_field(Object *e, const char *attr, Object *v) {
    Bridge *b = enter();
    if (e == NULL) return;
    OWNED n = PyUnicode_FromStringAndSize(attr, (Ssize)strlen(attr));
    if (n != NULL && !done(HELPER(b, "setattr", e, n, v != NULL ? v : Py_None))) PyErr_Clear();
}

void PyException_SetCause(Object *e, Object *cause) {
    set_exc_field(e, "__cause__", cause);
    if (cause != NULL) decref(cause);
}

void PyException_SetContext(Object *e, Object *context) {
    set_exc_field(e, "__context__", context);
    if (context != NULL) decref(context);
}

int PyException_SetTraceback(Object *e, Object *tb) {
    set_exc_field(e, "__traceback__", tb);
    return 0;
}

/* Modules. */

/* The C state behind the init of extension `ext`: single-phase init returns its module, and
 * multi-phase init returns a definition that becomes a module here. */
static Object *init_module(Bridge *b, const struct zembed_rt_extension *ext) {
    if (ext->init == NULL) return NULL;
    Object *result = (Object *)CALL0(ext->init);
    if (result == NULL || Py_TYPE(result) != &PyModuleDef_Type) return result;
    PyModuleDef *def = (PyModuleDef *)result;
    OWNED name = PyUnicode_FromString(ext->name);
    if (name == NULL) return NULL;
    OWNED spec = HELPER(b, "spec", name);
    if (spec == NULL) return NULL;
    Object *m = PyModule_FromDefAndSpec2(def, spec, 1013);
    if (m == NULL) return NULL;
    if (PyModule_ExecDef(m, def) >= 0) return m;
    decref(m);
    return NULL;
}

Object *PyModuleDef_Init(PyModuleDef *def) {
    Object *o = (Object *)def;
    o->ob_type = &PyModuleDef_Type;
    o->ob_refcnt = _Py_IMMORTAL_REFCNT;
    return o;
}

/* A new module of `name` as an immortal mirror, with `def`'s state. */
static Object *make_module(Bridge *b, const char *name, PyModuleDef *def) {
    TEMPS(b);
    Value v;
    if (!GUEST(b, px_new_module(VM(b), name, def != NULL ? def->m_doc : NULL, &v))) return NULL;
    Object *m = to_c(b, v);
    if (m == NULL) return NULL;
    ModuleExtra *extra = module_extra(m);
    extra->def = def;
    if (def == NULL || def->m_size <= 0) return m;
    extra->state = PyMem_Calloc(1, (size_t)def->m_size);
    return extra->state != NULL ? m : PyErr_NoMemory();
}

Object *PyModule_New(const char *name) { return make_module(enter(), name, NULL); }

Object *PyModule_NewObject(Object *name) {
    Bridge *b = enter();
    const char *n = PyUnicode_AsUTF8(name);
    return n == NULL ? NULL : make_module(b, n, NULL);
}

static Object *module_of_def(Bridge *b, const char *name, PyModuleDef *def) {
    Object *m = make_module(b, name, def);
    if (m == NULL) return NULL;
    return def->m_methods != NULL && PyModule_AddFunctions(m, def->m_methods) < 0 ? NULL : m;
}

Object *PyModule_Create2(PyModuleDef *def, int api_version) {
    (void)api_version;
    Bridge *b = enter();
    PyModuleDef_Init(def);
    return module_of_def(b, def->m_name, def);
}

Object *PyModule_FromDefAndSpec2(PyModuleDef *def, Object *spec, int api_version) {
    (void)api_version;
    Bridge *b = enter();
    PyModuleDef_Init(def);
    for (PyModuleDef_Slot *s = def->m_slots; s != NULL && s->slot != 0; s++) {
        if (s->slot == Py_mod_create) return (Object *)CALL2(s->value, spec, def);
    }
    OWNED n = get_attr_string(b, spec, "name");
    const char *name = n == NULL ? NULL : PyUnicode_AsUTF8(n);
    return name == NULL ? NULL : module_of_def(b, name, def);
}

int PyModule_ExecDef(Object *m, PyModuleDef *def) {
    enter();
    for (PyModuleDef_Slot *s = def->m_slots; s != NULL && s->slot != 0; s++) {
        if (s->slot == Py_mod_exec && (int)CALL1(s->value, m) < 0) return -1;
    }
    return 0;
}

static Err module_function(Bridge *b, u32 index, const char *name, Object *module, Value *out) {
    Value m, key;
    TRY(from_c(b, module, &m));
    TRY(px_native_cell(VM(b), index, name, strlen(name), false, m, out));
    TRY(px_intern(VM(b), name, strlen(name), &key));
    return px_dict_set(VM(b), px_module_dict(VM(b), m), key, *out);
}

/* A function without a receiver passes None as its self, where CPython passes NULL. */
static Err bound_function(Bridge *b, u32 index, const char *name, Object *self, Value *out) {
    Value receiver = NONE;
    if (self != NULL) TRY(from_c(b, self, &receiver));
    return px_native_cell(VM(b), index, name, strlen(name), false, receiver, out);
}

static u32 method_callable(Bridge *b, PyMethodDef *ml) {
    return add_callable(b, (Callable){.kind = C_FUNCTION, .flags = ml->ml_flags, .func = (void *)ml->ml_meth,
        .def = ml, .name = ml->ml_name});
}

/* A builtin function of the definition `ml` bound to `self`, whose `__module__` names `module`. A
 * class for METH_METHOD has no effect, since the bridge passes none. */
Object *PyCMethod_New(PyMethodDef *ml, Object *self, Object *module, Type *cls) {
    (void)cls;
    Bridge *b = enter();
    TEMPS(b);
    if (ml->ml_name == NULL) {
        raise_msg(b, "SystemError", "PyCMethod_New needs a named definition");
        return NULL;
    }
    u32 index = method_callable(b, ml);
    if (index == UINT32_MAX) return PyErr_NoMemory();
    Value v;
    if (!GUEST(b, bound_function(b, index, ml->ml_name, self, &v))) return NULL;
    Object *f = to_c(b, v);
    if (f == NULL || module == NULL) return f;
    if (done(HELPER(b, "set_builtin_module", f, module))) return f;
    decref(f);
    return NULL;
}

#undef PyCFunction_NewEx
Object *PyCFunction_NewEx(PyMethodDef *ml, Object *self, Object *module) {
    return PyCMethod_New(ml, self, module, NULL);
}

/* Adds the function `def` to the module `m`. A C function names its module in `__module__`, as
 * CPython's `m_module` does. */
static bool add_function(Bridge *b, Object *m, const char *module, Object *module_name, PyMethodDef *def) {
    TEMPS(b);
    u32 index = method_callable(b, def);
    if (index == UINT32_MAX) {
        PyErr_NoMemory();
        return false;
    }
    Value v;
    if (!GUEST(b, module_function(b, index, def->ml_name, m, &v))) return false;
    OWNED f = to_c(b, v);
    if (f == NULL || !done(HELPER(b, "set_builtin_module", f, module_name))) return false;
    return def->ml_doc == NULL || register_doc(b, module, def->ml_name, def->ml_doc) >= 0;
}

int PyModule_AddFunctions(Object *m, PyMethodDef *methods) {
    Bridge *b = enter();
    const char *module = PyModule_GetName(m);
    if (module == NULL) return -1;
    OWNED module_name = PyModule_GetNameObject(m);
    if (module_name == NULL) return -1;
    for (PyMethodDef *d = methods; d->ml_name != NULL; d++) if (!add_function(b, m, module, module_name, d)) return -1;
    return 0;
}

/* Record the doc of a C callable under `owner.name` in the builtin doc table, which answers `__doc__`
 * for native functions. Returns -1 with the error indicator set. */
static int register_doc(Bridge *b, const char *owner, const char *name, const char *doc) {
    char key[513];
    int n = snprintf(key, sizeof key, "%s.%s", owner, name);
    if (n > 512) return 0;
    OWNED k = PyUnicode_FromStringAndSize(key, n);
    if (k == NULL) return -1;
    OWNED d = PyUnicode_FromString(doc);
    if (d == NULL) return -1;
    return done(HELPER(b, "register_doc", k, d)) ? 0 : -1;
}

/* Hold `item` for as long as the immortal or container `owner`, for a borrowed result. */
static bool keep_borrowed(Bridge *b, Object *owner, Object *item) {
    if (!contains(&b->heap, owner) || (header(&b->heap, owner)->flags & IMMORTAL) == 0) return lend(b, owner, item);
    if (contains(&b->heap, item)) {
        Header *hd = header(&b->heap, item);
        if ((hd->flags & BORROWED) == 0) {
            hd->flags |= BORROWED;
            return true;
        }
    }
    decref(item);
    return true;
}

static Object *borrow_from(Bridge *b, Object *owner, Object *item) {
    return keep_borrowed(b, owner, item) ? item : PyErr_NoMemory();
}

/* The module holds its dict, so the result is borrowed: the module's mirror keeps it. */
Object *PyModule_GetDict(Object *m) {
    Bridge *b = enter();
    TEMPS(b);
    Value v;
    if (!guest_value(b, m, &v)) return NULL;
    if (!is_ref(v) || px_kind(VM(b), v) != G_MODULE) {
        raise_msg(b, "SystemError", "PyModule_GetDict needs a module");
        return NULL;
    }
    Object *d = to_c(b, px_module_dict(VM(b), v));
    return d == NULL || !keep_borrowed(b, m, d) ? NULL : d;
}

static bool is_module_mirror(Bridge *b, Object *m) {
    return contains(&b->heap, m) && shape_of(header(&b->heap, m)) == SHAPE_MODULE;
}
void *PyModule_GetState(Object *m) { return is_module_mirror(get(), m) ? module_extra(m)->state : NULL; }
PyModuleDef *PyModule_GetDef(Object *m) { return is_module_mirror(get(), m) ? module_extra(m)->def : NULL; }

Object *PyModule_GetNameObject(Object *m) { return get_attr_string(enter(), m, "__name__"); }

/* The module's dict keeps its name alive. */
const char *PyModule_GetName(Object *m) {
    Bridge *b = enter();
    Object *n = get_attr_string(b, m, "__name__");
    if (n == NULL) return NULL;
    const char *out = PyUnicode_AsUTF8(n);
    keep_borrowed(b, m, n);
    return out;
}

int PyModule_AddObjectRef(Object *m, const char *name, Object *v) {
    Bridge *b = enter();
    if (v == NULL) {
        if (!error_set(b)) raise_msg(b, "SystemError", "PyModule_AddObjectRef() needs a value");
        return -1;
    }
    OWNED n = PyUnicode_FromString(name);
    if (n == NULL) return -1;
    return done(HELPER(b, "setattr", m, n, v)) ? 0 : -1;
}

int PyModule_AddObject(Object *m, const char *name, Object *v) {
    int r = PyModule_AddObjectRef(m, name, v);
    if (r == 0 && v != NULL) decref(v);
    return r;
}

int PyModule_Add(Object *m, const char *name, Object *v) {
    int r = PyModule_AddObjectRef(m, name, v);
    if (v != NULL) decref(v);
    return r;
}

int PyModule_AddIntConstant(Object *m, const char *name, long v) { return PyModule_Add(m, name, PyLong_FromLong(v)); }
int PyModule_AddStringConstant(Object *m, const char *name, const char *v) {
    return PyModule_Add(m, name, PyUnicode_FromString(v));
}

int PyModule_AddType(Object *m, Type *ty) {
    Bridge *b = enter();
    Value cls;
    if (!class_value(b, ty, &cls) && ready(b, ty) < 0) return -1;
    const char *name = short_name(ty->tp_name);
    OWNED n = PyUnicode_FromStringAndSize(name, (Ssize)strlen(name));
    if (n == NULL) return -1;
    return done(HELPER(b, "setattr", m, n, (Object *)ty)) ? 0 : -1;
}

Object *PyImport_ImportModule(const char *name) {
    Bridge *b = enter();
    OWNED n = PyUnicode_FromString(name);
    return n == NULL ? NULL : HELPER(b, "import_module", n);
}

Object *PyImport_Import(Object *name) { return HELPER(enter(), "import_module", name); }

/* Members of C instances, which the member callables read and write. */

#define FIELD(T, o, m) (*(T *)((char *)(o) + (m)->offset))

static Object *member_get(Bridge *b, Object *o, const PyMemberDef *m) {
    Object *v;
    switch (m->type) {
    case T_SHORT: return PyLong_FromLong(FIELD(short, o, m));
    case T_INT: return PyLong_FromLong(FIELD(int, o, m));
    case T_LONG: return PyLong_FromLong(FIELD(long, o, m));
    case T_LONGLONG: return PyLong_FromLongLong(FIELD(long long, o, m));
    case T_PYSSIZET: return PyLong_FromSsize_t(FIELD(Ssize, o, m));
    case T_USHORT: return PyLong_FromLong(FIELD(unsigned short, o, m));
    case T_UINT: return PyLong_FromLongLong(FIELD(unsigned, o, m));
    case T_ULONG: return PyLong_FromUnsignedLong(FIELD(unsigned long, o, m));
    case T_ULONGLONG: return PyLong_FromUnsignedLongLong(FIELD(unsigned long long, o, m));
    case T_BYTE: return PyLong_FromLong(FIELD(signed char, o, m));
    case T_UBYTE: return PyLong_FromLong(FIELD(u8, o, m));
    case T_BOOL: return PyBool_FromLong(FIELD(u8, o, m));
    case T_FLOAT: return PyFloat_FromDouble(FIELD(float, o, m));
    case T_DOUBLE: return PyFloat_FromDouble(FIELD(double, o, m));
    case T_CHAR: return PyUnicode_FromStringAndSize(&FIELD(char, o, m), 1);
    case T_STRING: return FIELD(char *, o, m) != NULL ? PyUnicode_FromString(FIELD(char *, o, m)) : Py_None;
    case T_STRING_INPLACE: return PyUnicode_FromString(&FIELD(char, o, m));
    case T_NONE: return Py_None;
    case T_OBJECT:
    case T_OBJECT_EX:
        v = FIELD(Object *, o, m);
        if (v != NULL) return incref(v), v;
        if (m->type == T_OBJECT) return Py_None;
        raise_fmt(b, "AttributeError", "'%s' object has no attribute '%s'", Py_TYPE(o)->tp_name, m->name);
        return NULL;
    default:
        raise_msg(b, "SystemError", "a member has a type the bridge does not support");
        return NULL;
    }
}

static int refuse(Bridge *b, const char *cls, const char *msg) {
    raise_msg(b, cls, msg);
    return -1;
}

static int member_set(Bridge *b, Object *o, const PyMemberDef *m, Object *v) {
    if ((m->flags & Py_READONLY) != 0) return refuse(b, "AttributeError", "readonly attribute");
    if (m->type == T_OBJECT || m->type == T_OBJECT_EX) {
        Object *old = FIELD(Object *, o, m);
        if (v != NULL) incref(v);
        FIELD(Object *, o, m) = v;
        if (old != NULL) decref(old);
        return 0;
    }
    if (v == NULL) return refuse(b, "TypeError", "can't delete numeric/char attribute");
    if (m->type == T_DOUBLE || m->type == T_FLOAT) {
        double x = PyFloat_AsDouble(v);
        if (x == -1 && PyErr_Occurred() != NULL) return -1;
        if (m->type == T_DOUBLE) FIELD(double, o, m) = x; else FIELD(float, o, m) = (float)x;
        return 0;
    }
    if (m->type == T_BOOL) {
        FIELD(u8, o, m) = v == Py_True;
        return 0;
    }
    long long x = PyLong_AsLongLong(v);
    if (x == -1 && PyErr_Occurred() != NULL) return -1;
    switch (m->type) {
    case T_SHORT:
    case T_USHORT: FIELD(short, o, m) = (short)x; break;
    case T_INT:
    case T_UINT: FIELD(int, o, m) = (int)x; break;
    case T_LONG:
    case T_ULONG: FIELD(long, o, m) = (long)x; break;
    case T_LONGLONG:
    case T_ULONGLONG: FIELD(long long, o, m) = x; break;
    case T_PYSSIZET: FIELD(Ssize, o, m) = (Ssize)x; break;
    case T_BYTE:
    case T_UBYTE: FIELD(signed char, o, m) = (signed char)x; break;
    default: return refuse(b, "SystemError", "a member has a type the bridge does not support");
    }
    return 0;
}

/* The twin with identity `twin` died: drop its reference and its entry, so the next crossing makes a
 * new twin (law X3). */
static void drop_twin(Bridge *b, Object *o, u32 twin) {
    assert(twin != 0);
    table_remove(&b->mirrors, twin);
    if (contains(&b->heap, o)) {
        Header *hd = header(&b->heap, o);
        if (hd->kind == INSTANCE && hd->handle != 0) {
            /* A collection can queue a twin's finalizer after C returned its instance again, which then
             * took a new twin. The instance keeps the handle of the new one. */
            TEMPS(b);
            u32 kind;
            Value t = px_field(VM(b), value_of(b, hd->handle), 0);
            if (!is_ref(t) || px_identity(VM(b), t, &kind) == twin) {
                free_handle(b, hd->handle);
                hd->handle = 0;
            }
        }
    }
    decref(o);
}
