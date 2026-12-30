/* Calls from guest native cells into C, from src/python/capi/invoke.zig: the callable kinds
 * (`PyMethodDef` conventions, getsets, members, type slots), the conversion of a call's arguments into
 * mirrors before C runs, the call itself, and the conversion of its result after. `call` orders the
 * three so a rerun of the instruction never calls C twice (law X4). */

static bool failed(Ret r) { return r.err || (!r.is_int && r.obj == NULL); }

/* Positional argument `i`, counting the receiver as the first. */
static Value arg_at(Bridge *b, Args a, size_t i) {
    assert(i < a.count);
    return px_temp(VM(b), a.base + (u32)i);
}

/* The name and the value of keyword `i`. */
static Value name_at(Bridge *b, Args a, u32 i) { return px_temp(VM(b), a.base + a.count + i); }
static Value keyword_at(Bridge *b, Args a, u32 i) { return px_temp(VM(b), a.base + a.count + a.names + i); }

__attribute__((format(printf, 2, 3))) static Err type_error(Bridge *b, const char *format, ...) {
    char text[512];
    va_list args;
    va_start(args, format);
    vsnprintf(text, sizeof text, format, args);
    va_end(args);
    return px_raise(VM(b), "TypeError", text);
}

static Object *own(Frame *f, Object *o) {
    assert(f->owned_len < MAX_OWNED);
    f->owned[f->owned_len] = o;
    f->owned_len += 1;
    return o;
}

static Object **vector(Frame *f) { return f->heap_vec != NULL ? f->heap_vec : f->vec; }

/* Throw the error the indicator holds after a C heap failure. */
static Err fail_c(Bridge *b) {
    TEMPS(b);
    Value e = take_value(b, ERROR_SLOT);
    return px_throw(VM(b), e == NONE ? px_memory_error(VM(b)) : e);
}

static Err mirror(Bridge *b, Frame *f, Value v, Object **out) {
    Object *o = to_c(b, v);
    if (o == NULL) return fail_c(b);
    *out = own(f, o);
    return OK;
}

/* The keyword arguments as a new guest dict, or None. */
static Err kwargs_dict(Bridge *b, Args a, Value *out) {
    *out = NONE;
    if (a.names == 0) return OK;
    TRY(px_new_dict(VM(b), a.names, out));
    for (u32 i = 0; i < a.names; i++) TRY(px_dict_set(VM(b), *out, name_at(b, a, i), keyword_at(b, a, i)));
    return OK;
}

/* The positional arguments from `first` on as a tuple C holds. */
static Err args_tuple(Bridge *b, Frame *f, Args a, u32 first) {
    u32 n = a.count - first;
    Object *t = new_tuple(b, n, &PyTuple_Type, PENDING);
    if (t == NULL) return fail_c(b);
    f->args = own(f, t);
    for (u32 i = 0; i < n; i++) {
        tuple_items(t)[i] = to_c(b, arg_at(b, a, first + i));
        if (tuple_items(t)[i] == NULL) return fail_c(b);
    }
    return OK;
}

/* The receiver, the other arguments as a tuple and the keywords as a dict. */
static Err call_args(Bridge *b, Args a, Frame *f) {
    Value kw;
    TRY(kwargs_dict(b, a, &kw));
    TRY(mirror(b, f, arg_at(b, a, 0), &f->self));
    TRY(args_tuple(b, f, a, 1));
    return kw == NONE ? OK : mirror(b, f, kw, &f->kwargs);
}

/* The name CPython's arity errors print: the type's short name or the module's name, a dot, and the
 * callable's name. */
static const char *qual_name(Bridge *b, const Callable *c, Args a, char *buf, size_t size) {
    TEMPS(b);
    char module[200];
    const char *prefix = module;
    if (c->ty != NULL) {
        prefix = short_name(c->ty->tp_name);
    } else {
        u32 n = a.count == 0 ? 0 : px_module_name(VM(b), arg_at(b, a, 0), (u8 *)module, sizeof module - 1);
        if (n == 0) return c->name;
        module[n] = 0;
    }
    size_t need = strlen(prefix) + strlen(c->name) + 2;
    if (need > size) return c->name;
    snprintf(buf, size, "%s.%s", prefix, c->name);
    return buf;
}

/* The positional and keyword values of a fastcall in one vector, and the keyword names. */
static Err fast_args(Bridge *b, Args a, u32 first, Frame *f) {
    u32 n = a.count - first, total = n + a.names;
    if (total > INLINE_ARGS) {
        f->heap_vec = heap_alloc(&b->heap, total * sizeof(Object *));
        if (f->heap_vec == NULL) return fail_c(b);
        memset(f->heap_vec, 0, total * sizeof(Object *));
    }
    Object **vec = vector(f);
    f->nargs = n;
    for (u32 i = 0; i < n; i++) if ((vec[i] = to_c(b, arg_at(b, a, first + i))) == NULL) return fail_c(b);
    if (a.names == 0) return OK;
    /* The names come before the values, so `invoke_release` counts the values. */
    Object *names = new_tuple(b, a.names, &PyTuple_Type, PENDING);
    if (names == NULL) return fail_c(b);
    f->kwnames = own(f, names);
    for (u32 i = 0; i < a.names; i++) if ((vec[n + i] = to_c(b, keyword_at(b, a, i))) == NULL) return fail_c(b);
    for (u32 i = 0; i < a.names; i++) if ((tuple_items(names)[i] = to_c(b, name_at(b, a, i))) == NULL) return fail_c(b);
    return OK;
}

#define CONVENTION (METH_VARARGS | METH_FASTCALL | METH_NOARGS | METH_O | METH_KEYWORDS)

static Err prepare_function(Bridge *b, const Callable *c, Args a, Frame *f) {
    char buf[256];
    bool is_static = (c->flags & METH_STATIC) != 0;
    if (!is_static && a.count == 0) return type_error(b, "%s() needs an argument", c->name);
    u32 first = is_static ? 0 : 1, n = a.count - first;
    int conv = c->flags & CONVENTION;
    if (a.names > 0 && (c->flags & METH_KEYWORDS) == 0) return type_error(b, "%s() takes no keyword arguments", c->name);
    Value kw = NONE;
    if (conv == (METH_VARARGS | METH_KEYWORDS)) TRY(kwargs_dict(b, a, &kw));
    if (!is_static) TRY(mirror(b, f, arg_at(b, a, 0), &f->self));
    switch (conv) {
    case METH_NOARGS:
        if (n != 0) return type_error(b, "%s() takes no arguments (%u given)", qual_name(b, c, a, buf, sizeof buf), n);
        return OK;
    case METH_O:
        if (n != 1) return type_error(b, "%s() takes exactly one argument (%u given)", qual_name(b, c, a, buf, sizeof buf), n);
        return mirror(b, f, arg_at(b, a, first), &f->args);
    case METH_VARARGS:
    case METH_VARARGS | METH_KEYWORDS:
        TRY(args_tuple(b, f, a, first));
        return kw == NONE ? OK : mirror(b, f, kw, &f->kwargs);
    case METH_FASTCALL:
    case METH_FASTCALL | METH_KEYWORDS: return fast_args(b, a, first, f);
    default: return px_raise(VM(b), "SystemError", "a C method has flags the bridge does not support");
    }
}

/* The count of arguments after the receiver each slot takes, as a range. */
static void slot_arity(u8 slot, u32 range[2]) {
    range[0] = range[1] = 1;
    switch (slot) {
    case S_UNARY: case S_NEXT: case S_HASH: case S_LENGTH: case S_INQUIRY: range[0] = range[1] = 0; break;
    case S_CALL: range[0] = 0; range[1] = UINT32_MAX; break;
    case S_SETITEM: case S_SET_SEQ_ITEM: case S_SETATTR: case S_DESCR_SET: range[0] = range[1] = 2; break;
    case S_TERNARY: case S_TERNARY_R: case S_DESCR_GET: range[1] = 2; break;
    }
}

static Err prepare_slot(Bridge *b, const Callable *c, Args a, Frame *f) {
    if (a.count == 0) return type_error(b, "%s needs an argument", c->name);
    u32 n = a.count - 1, arity[2];
    slot_arity(c->slot, arity);
    if (n < arity[0] || n > arity[1]) {
        return type_error(b, "expected %u argument%s, got %u", arity[0], arity[0] == 1 ? "" : "s", n);
    }
    if (c->slot == S_CALL) return call_args(b, a, f);
    if (c->slot == S_ITEM || c->slot == S_SET_SEQ_ITEM || c->slot == S_DEL_SEQ_ITEM) {
        Value v = arg_at(b, a, 1);
        i64 i;
        if (!px_to_i64(VM(b), v, &i)) {
            char type[200];
            u32 len = px_type_name(VM(b), v, (u8 *)type, sizeof type);
            return type_error(b, "sequence index must be integer, not '%.*s'", (int)len, type);
        }
        f->index = (Ssize)i;
        if (f->index != i) return px_raise(VM(b), "IndexError", "cannot fit 'int' into an index-sized integer");
    }
    TRY(mirror(b, f, arg_at(b, a, 0), &f->self));
    if (n >= 1) TRY(mirror(b, f, arg_at(b, a, 1), &f->args));
    if (n >= 2) TRY(mirror(b, f, arg_at(b, a, 2), &f->extra));
    return OK;
}

/* Convert a call's arguments to mirrors. Guest allocations come first, so a collection they need
 * happens before C runs. Wrong arguments raise here, before C runs. */
static Err invoke_prepare(Bridge *b, const Callable *c, Args a, Frame *f) {
    TEMPS(b);
    u32 kind;
    Value v;
    switch (c->kind) {
    case C_FUNCTION: return prepare_function(b, c, a, f);
    case C_SLOT: return prepare_slot(b, c, a, f);
    case C_GETTER:
    case C_MEMBER_GET:
        if (a.count != 1) return type_error(b, "%s expects one object", c->name);
        return mirror(b, f, arg_at(b, a, 0), &f->self);
    case C_SETTER:
    case C_MEMBER_SET:
        if (a.count < 1 || a.count > 2) return type_error(b, "%s expects an object and a value", c->name);
        TRY(mirror(b, f, arg_at(b, a, 0), &f->self));
        return a.count == 2 ? mirror(b, f, arg_at(b, a, 1), &f->extra) : OK;
    case C_NEW:
    case C_INIT:
        if (a.count < 1) return type_error(b, "%s needs an argument", c->name);
        return call_args(b, a, f);
    case C_FINALIZE:
        if (a.count != 1) return type_error(b, "%s expects one object", c->name);
        /* The twin's own entry in the mirror table names the instance it holds. A twin without one
         * holds no reference, and a new mirror would give C a struct that lacks the instance's
         * fields. */
        v = arg_at(b, a, 0);
        if (!is_ref(v)) return OK;
        f->twin = px_identity(VM(b), v, &kind);
        f->self = (Object *)(uintptr_t)table_get(&b->mirrors, f->twin);
        if (f->self == NULL) return OK;
        /* `drop_twin` takes the entry away, and the cell is a twin no longer. */
        px_twin(VM(b), v, false);
        incref(f->self);
        own(f, f->self);
        return OK;
    }
    unreachable();
}

static void invoke_release(Bridge *b, Frame *f) {
    /* The keyword names are among the owned objects, so their count comes first. */
    size_t count = f->nargs + (f->kwnames != NULL ? tuple_len(f->kwnames) : 0);
    for (u32 i = 0; i < f->owned_len; i++) decref(f->owned[i]);
    drop_items(vector(f), count);
    if (f->heap_vec != NULL) heap_free(&b->heap, f->heap_vec);
    *f = (Frame){0};
}

Object *zembed_buffer_export(Object *exporter, Object *flags);
Object *zembed_buffer_release(Object *exporter, Object *view);

static Object *or_null(Object *o) { return o == Py_None ? NULL : o; }
static Ret obj(Word w) { return (Ret){.obj = (Object *)w}; }
static Ret int_result(Word w) { return (Ret){.integer = (int)w, .is_int = true, .err = (int)w < 0}; }

/* The tp_new that makes an instance of `sub`: its solid base's, the nearest type in its chain of bases
 * that no Python class mirrors. CPython's type call takes the tp_new a class inherits from that base,
 * whichever C base's `__new__` comes first in its MRO. pandas' MultiIndexUIntEngine lists
 * BaseMultiIndexCodesEngine first and takes UInt64Engine's layout, whose tp_new alone sets the vtable
 * that its `__init__` calls through. */
static void *new_of(Bridge *b, const Callable *c, Object *sub) {
    Type *meta = Py_TYPE(sub);
    if (meta == NULL || (meta->tp_flags & Py_TPFLAGS_TYPE_SUBCLASS) == 0) return c->func;
    Type *t = (Type *)sub;
    for (u32 steps = 0; contains(&b->heap, t) && header(&b->heap, t)->kind == MIRROR; steps++) {
        assert(steps < 1024);
        t = t->tp_base;
        if (t == NULL) return c->func;
    }
    if (t == &PyBaseObject_Type || t->tp_new == NULL) return c->func;
    return (void *)t->tp_new;
}

static Ret run_function(const Callable *c, Frame *f) {
    Object **vec = vector(f);
    switch (c->flags & CONVENTION) {
    case METH_NOARGS:
    case METH_O:
    case METH_VARARGS: return obj(CALL2(c->func, f->self, f->args));
    case METH_VARARGS | METH_KEYWORDS: return obj(CALL3(c->func, f->self, f->args, f->kwargs));
    case METH_FASTCALL: return obj(CALL3(c->func, f->self, vec, f->nargs));
    case METH_FASTCALL | METH_KEYWORDS: return obj(CALL4(c->func, f->self, vec, f->nargs, f->kwnames));
    }
    unreachable();
}

static Ret run_slot(const Callable *c, Frame *f) {
    void *fn = c->func;
    Object *none = Py_None;
    Ssize n;
    switch ((enum SlotKind)c->slot) {
    case S_UNARY:
    case S_NEXT: return obj(CALL1(fn, f->self));
    case S_HASH:
        n = (Ssize)CALL1(fn, f->self);
        return (Ret){.integer = n, .is_int = true, .err = n == -1};
    case S_LENGTH:
        n = (Ssize)CALL1(fn, f->self);
        return (Ret){.integer = n, .is_int = true, .err = n < 0};
    case S_CALL: return obj(CALL3(fn, f->self, f->args, f->kwargs));
    case S_RICHCOMPARE: return obj(CALL3(fn, f->self, f->args, c->op));
    case S_BINARY: return obj(CALL2(fn, f->self, f->args));
    case S_BINARY_R: return obj(CALL2(fn, f->args, f->self));
    case S_TERNARY: return obj(CALL3(fn, f->self, f->args, f->extra ? f->extra : none));
    case S_TERNARY_R: return obj(CALL3(fn, f->args, f->self, f->extra ? f->extra : none));
    case S_ITEM:
        if (f->index < 0 && c->aux != NULL) {
            n = (Ssize)CALL1(c->aux, f->self);
            if (n < 0) return (Ret){.err = true};
            f->index += n;
        }
        return obj(CALL2(fn, f->self, f->index));
    case S_SETITEM:
    case S_SETATTR:
    case S_DESCR_SET: return int_result(CALL3(fn, f->self, f->args, f->extra));
    case S_DELITEM:
    case S_DELATTR:
    case S_DESCR_DELETE: return int_result(CALL3(fn, f->self, f->args, NULL));
    case S_SET_SEQ_ITEM: return int_result(CALL3(fn, f->self, f->index, f->extra));
    case S_DEL_SEQ_ITEM: return int_result(CALL3(fn, f->self, f->index, NULL));
    case S_CONTAINS: return int_result(CALL2(fn, f->self, f->args));
    case S_INQUIRY: return int_result(CALL1(fn, f->self));
    /* `__get__` passes None as NULL, as CPython's wrapper does for `tp_descr_get`. */
    case S_DESCR_GET: return obj(CALL3(fn, f->self, or_null(f->args), f->extra ? or_null(f->extra) : NULL));
    case S_BUFFER: return (Ret){.obj = zembed_buffer_export(f->self, f->args)};
    case S_RELEASE_BUFFER: return (Ret){.obj = zembed_buffer_release(f->self, f->args)};
    }
    unreachable();
}

/* Call C once with the prepared frame. */
static Ret invoke_run(Bridge *b, const Callable *c, Frame *f) {
    int status;
    switch (c->kind) {
    case C_FUNCTION: return run_function(c, f);
    case C_GETTER: return obj(CALL2(c->func, f->self, c->data));
    case C_SETTER: return int_result(CALL3(c->func, f->self, f->extra, c->data));
    case C_MEMBER_GET: return (Ret){.obj = member_get(b, f->self, c->data)};
    case C_MEMBER_SET:
        status = member_set(b, f->self, c->data, f->extra);
        return (Ret){.integer = status, .is_int = true, .err = status < 0};
    case C_NEW: return obj(CALL3(new_of(b, c, f->self), f->self, f->args, f->kwargs));
    case C_INIT: return int_result(CALL3(c->func, f->self, f->args, f->kwargs));
    case C_FINALIZE:
        if (f->self != NULL) drop_twin(b, f->self, f->twin);
        return (Ret){.obj = Py_None};
    case C_SLOT: return run_slot(c, f);
    }
    unreachable();
}

/* The guest value of a C call's result, for the callable `k` (an extension's init when `k` is past the
 * callables). */
static Err to_guest(Bridge *b, u32 k, Ret r, Value *out) {
    if (k < b->callable_len) {
        const Callable *c = &b->callables[k];
        switch (c->kind) {
        case C_SETTER:
        case C_MEMBER_SET:
        case C_INIT:
        case C_FINALIZE: return *out = NONE, OK;
        case C_SLOT:
            if (c->slot == S_HASH || c->slot == S_LENGTH) return px_from_i64(VM(b), r.integer, out);
            if (c->slot == S_CONTAINS || c->slot == S_INQUIRY) return *out = boolean_value(r.integer != 0), OK;
            if (r.is_int) return *out = NONE, OK;
        }
    }
    return from_c(b, r.obj, out);
}
