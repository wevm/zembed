/* Types across the bridge, from src/python/capi/types.zig. The static types of `c/statics.c` bind to
 * the guest's builtin classes when the bridge starts. A guest class C meets gets a type mirror whose
 * slots forward to the abstract API. A C type becomes a guest class in `ready`, whose methods, getsets,
 * members and slots are native cells that call C through `call`. */

typedef struct { Type *ty; const char *bind; } Binding;

extern const Binding zembed_types[], zembed_exceptions[];
Object *zembed_float_new(Type *ty, Object *args, Object *kwds);
Object *zembed_complex_new(Type *ty, Object *args, Object *kwds);
Object *zembed_str_new(Type *ty, Object *args, Object *kwds);
extern PyNumberMethods zembed_number;
extern PySequenceMethods zembed_sequence;
extern PyMappingMethods zembed_mapping;
extern void *zembed_slots[9];
void zembed_mirror_dealloc(Object *o);
void zembed_instance_dealloc(Object *o);
extern Type _PyNone_Type;

/* Foreign handles with this bit name the class of a C type, which `ready` made. */
#define CTYPE_BIT (1ull << 33)

/* The most static types the bridge binds, which sizes the process's slot tables. */
#define MAX_STATIC 160

/* Slot tables of the static types, shared by every machine in the process. Each holds the forwarders
 * of the methods its guest class defines, the same in every machine. */
static PyNumberMethods static_numbers[MAX_STATIC];
static PySequenceMethods static_sequences[MAX_STATIC];
static PyMappingMethods static_mappings[MAX_STATIC];

/* The last part of a dotted name. */
static const char *short_name(const char *full) {
    const char *dot = strrchr(full, '.');
    return dot == NULL ? full : dot + 1;
}

static Err binding_class(Bridge *b, const char *name, Value *out) {
    *out = EMPTY;
    if (name[0] == 0) return OK;
    if (strncmp(name, "helper:", 7) == 0) return helper_value(b, name + 7, out);
    return px_binding(VM(b), name, strlen(name), out);
}

static Err bind_static(Bridge *b, Type *ty, Value cls) {
    u64 addr = (uintptr_t)ty;
    if (table_get(&b->foreign, addr) == 0) {
        u32 h = new_handle(b, cls);
        if (h == 0 || !table_put(&b->foreign, &b->heap, addr, h)) return memory_error(b);
    }
    u32 kind, id = px_identity(VM(b), cls, &kind);
    if (table_get(&b->mirrors, id) == 0 && !table_put(&b->mirrors, &b->heap, id, addr)) return memory_error(b);
    return OK;
}

/* Whether the class `cls` or a base defines `name`, read without allocating. */
static bool has_dunder(Bridge *b, Value cls, const char *name) {
    return px_has_dunder(VM(b), cls, name, strlen(name)) != 0;
}

static const struct { const char *dunder; size_t offset; } number_entries[] = {
#define N(dunder, field) {"__" #dunder "__", offsetof(PyNumberMethods, nb_##field)}
    N(add, add), N(sub, subtract), N(mul, multiply), N(mod, remainder), N(divmod, divmod), N(pow, power),
    N(neg, negative), N(pos, positive), N(abs, absolute), N(bool, bool), N(invert, invert),
    N(lshift, lshift), N(rshift, rshift), N(and, and), N(xor, xor), N(or, or), N(int, int),
    N(float, float), N(floordiv, floor_divide), N(truediv, true_divide), N(index, index),
    N(matmul, matrix_multiply),
#undef N
};

static void **slot_at(void *table, size_t offset) { return (void **)((char *)table + offset); }

/* Sets the forwarders of the number methods `cls` defines, and returns whether it has any. */
static bool fill_numbers(Bridge *b, PyNumberMethods *n, Value cls) {
    bool any = false;
    for (size_t i = 0; i < sizeof number_entries / sizeof *number_entries; i++) {
        if (!has_dunder(b, cls, number_entries[i].dunder)) continue;
        *slot_at(n, number_entries[i].offset) = *slot_at(&zembed_number, number_entries[i].offset);
        any = true;
    }
    return any;
}

/* Sets the forwarders of the container methods `cls` defines, and returns whether it has a length or
 * items. */
static bool fill_containers(Bridge *b, PySequenceMethods *q, PyMappingMethods *m, Value cls) {
    bool length = has_dunder(b, cls, "__len__"), item = has_dunder(b, cls, "__getitem__");
    if (length) q->sq_length = zembed_sequence.sq_length;
    if (length) m->mp_length = zembed_mapping.mp_length;
    if (item) q->sq_item = zembed_sequence.sq_item;
    if (item) m->mp_subscript = zembed_mapping.mp_subscript;
    if (has_dunder(b, cls, "__setitem__")) m->mp_ass_subscript = zembed_mapping.mp_ass_subscript;
    if (has_dunder(b, cls, "__contains__")) q->sq_contains = zembed_sequence.sq_contains;
    return length || item;
}

/* The type-level slots that forward to the abstract API, for each method `cls` defines. */
static void fill_generic(Bridge *b, Type *ty, Value cls) {
    static const struct { const char *name; size_t offset; } generic[] = {
        {"__repr__", offsetof(Type, tp_repr)}, {"__str__", offsetof(Type, tp_str)},
        {"__hash__", offsetof(Type, tp_hash)}, {"__call__", offsetof(Type, tp_call)},
        {"__eq__", offsetof(Type, tp_richcompare)}, {"__iter__", offsetof(Type, tp_iter)},
        {"__next__", offsetof(Type, tp_iternext)},
    };
    for (size_t i = 0; i < 7; i++) {
        if (has_dunder(b, cls, generic[i].name)) *slot_at(ty, generic[i].offset) = zembed_slots[i];
    }
}

/* Point the static type `ty` at forwarders for the methods its class `cls` defines. */
static void fill_static(Bridge *b, Type *ty, Value cls, u32 at) {
    if (fill_numbers(b, &static_numbers[at], cls)) ty->tp_as_number = &static_numbers[at];
    bool length = has_dunder(b, cls, "__len__"), item = has_dunder(b, cls, "__getitem__");
    if (length || item) {
        fill_containers(b, &static_sequences[at], &static_mappings[at], cls);
        ty->tp_as_sequence = &static_sequences[at];
        ty->tp_as_mapping = &static_mappings[at];
    }
    fill_generic(b, ty, cls);
}

/* Bind each static type and exception type to its guest class. Repeating it is harmless. */
static Err types_start(Bridge *b) {
    const Binding *const lists[2] = {zembed_types, zembed_exceptions};
    u32 at = 0;
    for (u32 k = 0; k < 2; k++) {
        for (const Binding *e = lists[k]; e->ty != NULL; e++) {
            TEMPS(b);
            Value cls;
            TRY(binding_class(b, e->bind, &cls));
            if (cls == EMPTY) continue;
            TRY(bind_static(b, e->ty, cls));
            assert(at < MAX_STATIC);
            fill_static(b, e->ty, cls, at);
            at += 1;
        }
    }
    /* A C subclass of float or complex calls its base's `tp_new`. */
    PyFloat_Type.tp_new = zembed_float_new;
    PyComplex_Type.tp_new = zembed_complex_new;
    PyUnicode_Type.tp_new = zembed_str_new;
    /* Bases after every binding, so each base type is known. */
    for (u32 k = 0; k < 2; k++) {
        for (const Binding *e = lists[k]; e->ty != NULL; e++) {
            TEMPS(b);
            Value cls, base;
            if (!class_value(b, e->ty, &cls)) continue;
            Value bases = px_field(VM(b), cls, K_BASES);
            if (px_len(VM(b), bases) == 0) continue;
            px_items(VM(b), bases, 0, &base, 1);
            e->ty->tp_base = type_of(b, base);
        }
    }
    return OK;
}

/* Sets `out` to the guest class of the type `ty`, without allocating, or returns false for a type the
 * bridge does not know. */
static bool class_value(Bridge *b, Type *ty, Value *out) {
    if (contains(&b->heap, ty)) {
        const Header *hd = header(&b->heap, ty);
        if (hd->kind != MIRROR && hd->kind != CTYPE) return false;
        *out = value_of(b, hd->handle);
        return true;
    }
    u64 entry = table_get(&b->foreign, (uintptr_t)ty);
    if (entry == 0) return false;
    *out = value_of(b, (u32)(entry & HANDLE_MASK));
    return true;
}

/* The guest class of a ready type, or SystemError for a type `PyType_Ready` never saw. */
static Err class_of_ready(Bridge *b, Type *ty, Value *out) {
    if (class_value(b, ty, out)) return OK;
    char text[256];
    snprintf(text, sizeof text, "the type %s is not ready", ty->tp_name);
    return px_raise(VM(b), "SystemError", text);
}

/* Whether `ty` is a C type that `ready` made into a guest class. */
static bool is_c_type(Bridge *b, Type *ty) {
    if (contains(&b->heap, ty)) return header(&b->heap, ty)->kind == CTYPE;
    return (table_get(&b->foreign, (uintptr_t)ty) & CTYPE_BIT) != 0;
}

/* The type the mirror table holds for a guest class, or NULL. */
static Type *known_type(Bridge *b, Value cls) {
    u32 kind;
    return (Type *)(uintptr_t)table_get(&b->mirrors, px_identity(VM(b), cls, &kind));
}

static Type *new_type_mirror(Bridge *b, Value cls);

/* The type of the guest class `cls`: a static type, a C type, or a type mirror made now for it and
 * each base in its method resolution order. Uses only the C heap. */
static Type *type_of(Bridge *b, Value cls) {
    Type *t = known_type(b, cls);
    if (t != NULL) return t;
    TEMPS(b);
    Value order = px_field(VM(b), cls, K_MRO), c;
    for (u32 i = px_len(VM(b), order); i > 0; i--) {
        TEMPS(b);
        px_items(VM(b), order, i - 1, &c, 1);
        if (known_type(b, c) == NULL && new_type_mirror(b, c) == NULL) return NULL;
    }
    return known_type(b, cls);
}

/* The base whose layout the class's instances extend: of its bases' mirrors, the one with the largest
 * instance, first on a tie, as CPython's `best_base` picks the solid base. A class such as
 * `class Block(PandasObject, libinternals.Block)` takes its C base's struct. */
static Type *best_base(Bridge *b, Value cls) {
    TEMPS(b);
    Value bases = px_field(VM(b), cls, K_BASES), base;
    Type *best = &PyBaseObject_Type;
    for (u32 i = 0, n = px_len(VM(b), bases); i < n; i++) {
        px_items(VM(b), bases, i, &base, 1);
        Type *t = known_type(b, base);
        if (t == NULL) return NULL;
        if (i == 0 || t->tp_basicsize > best->tp_basicsize) best = t;
    }
    assert(best->tp_basicsize >= (Ssize)sizeof(Object));
    return best;
}

#define INHERITED_FLAGS (Py_TPFLAGS_LONG_SUBCLASS | Py_TPFLAGS_LIST_SUBCLASS | Py_TPFLAGS_TUPLE_SUBCLASS | \
    Py_TPFLAGS_BYTES_SUBCLASS | Py_TPFLAGS_UNICODE_SUBCLASS | Py_TPFLAGS_DICT_SUBCLASS | \
    Py_TPFLAGS_BASE_EXC_SUBCLASS | Py_TPFLAGS_TYPE_SUBCLASS)

/* Copy the layout and the allocation slots of a type's base. */
static void inherit(Type *t, Type *base) {
#define INHERIT(field) if (!t->field) t->field = base->field
    INHERIT(tp_basicsize);
    INHERIT(tp_itemsize);
    INHERIT(tp_alloc);
    INHERIT(tp_free);
    INHERIT(tp_dealloc);
    INHERIT(tp_weaklistoffset);
    INHERIT(tp_dictoffset);
    INHERIT(tp_new);
    INHERIT(tp_init);
}

/* Give a type mirror forwarders for the methods its class defines. */
static void fill_mirror(Bridge *b, Type *t, Value cls) {
    struct { PyNumberMethods n; PySequenceMethods q; PyMappingMethods m; } *tables = heap_alloc(&b->heap, sizeof *tables);
    if (tables != NULL) {
        memset(tables, 0, sizeof *tables);
        fill_numbers(b, &tables->n, cls);
        fill_containers(b, &tables->q, &tables->m, cls);
        t->tp_as_number = &tables->n;
        t->tp_as_sequence = &tables->q;
        t->tp_as_mapping = &tables->m;
    }
    fill_generic(b, t, cls);
    t->tp_getattro = (getattrofunc)zembed_slots[7];
    t->tp_setattro = (setattrofunc)zembed_slots[8];
}

static Type *new_type_mirror(Bridge *b, Value cls) {
    TEMPS(b);
    Type *base = best_base(b, cls);
    if (base == NULL) return NULL;
    Value name = px_field(VM(b), cls, K_NAME);
    u32 chars, len = px_text(VM(b), name, NULL, 0, &chars);
    Type *t = heap_alloc(&b->heap, sizeof(Type) + len + 1);
    if (t == NULL) return NULL;
    memset(t, 0, sizeof(Type));
    char *name_at = (char *)(t + 1);
    px_text(VM(b), name, (u8 *)name_at, len, &chars);
    name_at[len] = 0;
    ((Object *)t)->ob_refcnt = _Py_IMMORTAL_REFCNT;
    ((Object *)t)->ob_type = &PyType_Type;
    t->tp_name = name_at;
    inherit(t, base);
    t->tp_flags = (base->tp_flags & INHERITED_FLAGS) | Py_TPFLAGS_HEAPTYPE | Py_TPFLAGS_BASETYPE | Py_TPFLAGS_READY;
    t->tp_base = base;
    datetime_register(b, t, cls);
    if (t->tp_dealloc == NULL) t->tp_dealloc = zembed_mirror_dealloc;
    fill_mirror(b, t, cls);
    Header *hd = header(&b->heap, t);
    hd->kind = MIRROR;
    hd->flags |= IMMORTAL;
    hd->handle = new_handle(b, cls);
    if (hd->handle == 0) return NULL;
    u32 kind;
    if (!table_put(&b->mirrors, &b->heap, px_identity(VM(b), cls, &kind), (uintptr_t)t)) return NULL;
    /* A metaclass, such as enum's `EnumType`, becomes the mirror's type, so C finds its `__prepare__`
     * as Cython's class creation does. */
    Value meta = px_class_of(VM(b), cls);
    if (!px_is_builtin(VM(b), meta, "type", 4)) {
        Type *mt = type_of(b, meta);
        if (mt == NULL) return NULL;
        ((Object *)t)->ob_type = mt;
    }
    return t;
}

static int ready_one(Bridge *b, Type *t);

static int fail_msg(Bridge *b, const char *msg) {
    raise_msg(b, "SystemError", msg);
    return -1;
}

/* `PyType_Ready`: make the C type `ty` and each unready C base a guest class. Returns 0, or -1 with the
 * error indicator set. */
static int ready(Bridge *b, Type *ty) {
    Type *chain[32];
    u32 n = 0;
    Value cls;
    for (Type *t = ty; t != NULL && !class_value(b, t, &cls); t = t->tp_base) {
        if (n == 32) return fail_msg(b, "a C type has too many unready bases");
        chain[n++] = t;
    }
    while (n > 0) if (ready_one(b, chain[--n]) < 0) return -1;
    assert(class_value(b, ty, &cls));
    return 0;
}

enum How { HOW_METHOD, HOW_CLASSMETHOD, HOW_STATICMETHOD, HOW_PROPERTY, HOW_NONE, HOW_NEW };

/* One entry of a C type's class dict: a name and how to build its value from callables. A property's
 * `setter` is `UINT32_MAX` when it is read-only. */
typedef struct { const char *name; enum How how; u32 index, setter; } Entry;

/* The entries of one C type, in the C heap while its class is built. */
typedef struct { Entry *items; u32 len, cap; } Entries;

static bool add_entry(Entries *e, Bridge *b, Entry entry) {
    if (e->len == e->cap) {
        u32 cap = e->cap == 0 ? 32 : e->cap * 2;
        size_t size = (size_t)cap * sizeof(Entry);
        Entry *fresh = e->items ? heap_realloc(&b->heap, e->items, size) : heap_alloc(&b->heap, size);
        if (fresh == NULL) return false;
        e->items = fresh;
        e->cap = cap;
    }
    e->items[e->len] = entry;
    e->len += 1;
    return true;
}

/* Which table of a type holds a slot. */
enum TableKind { T_TYPE, T_NUMBER, T_SEQUENCE, T_MAPPING, T_BUFFER };

/* The slot of `t` at `offset` of a table, or NULL. */
static void *table_slot(Type *t, enum TableKind table, size_t offset) {
    void *const tables[] = {t, t->tp_as_number, t->tp_as_sequence, t->tp_as_mapping, t->tp_as_buffer};
    return tables[table] == NULL ? NULL : *slot_at(tables[table], offset);
}

static const struct SlotDef {
    const char *dunder;
    u8 slot, table, op;
    u16 offset;
    /* Skip it when the type has this dunder from an earlier entry. */
    bool unless;
} slot_defs[] = {
#define TP(name, kind, field) {"__" #name "__", kind, T_TYPE, 0, offsetof(Type, tp_##field), false}
#define CMP(name, op) {"__" #name "__", S_RICHCOMPARE, T_TYPE, op, offsetof(Type, tp_richcompare), false}
#define NB(name, kind, field) {"__" #name "__", kind, T_NUMBER, 0, offsetof(PyNumberMethods, nb_##field), false}
#define SQ(name, kind, field, unless) {"__" #name "__", kind, T_SEQUENCE, 0, offsetof(PySequenceMethods, sq_##field), unless}
#define MP(name, kind, field) {"__" #name "__", kind, T_MAPPING, 0, offsetof(PyMappingMethods, mp_##field), false}
#define BF(name, kind, field) {"__" #name "__", kind, T_BUFFER, 0, offsetof(PyBufferProcs, bf_##field), false}
#define BINARY(name, field) NB(name, S_BINARY, field), NB(r##name, S_BINARY_R, field)
    TP(repr, S_UNARY, repr), TP(str, S_UNARY, str), TP(hash, S_HASH, hash), TP(call, S_CALL, call),
    TP(iter, S_UNARY, iter), TP(next, S_NEXT, iternext), CMP(lt, Py_LT), CMP(le, Py_LE), CMP(eq, Py_EQ),
    CMP(ne, Py_NE), CMP(gt, Py_GT), CMP(ge, Py_GE), TP(get, S_DESCR_GET, descr_get),
    TP(set, S_DESCR_SET, descr_set), TP(delete, S_DESCR_DELETE, descr_set), MP(len, S_LENGTH, length),
    MP(getitem, S_BINARY, subscript), MP(setitem, S_SETITEM, ass_subscript),
    MP(delitem, S_DELITEM, ass_subscript), SQ(len, S_LENGTH, length, true), SQ(getitem, S_ITEM, item, true),
    SQ(setitem, S_SET_SEQ_ITEM, ass_item, true), SQ(delitem, S_DEL_SEQ_ITEM, ass_item, true),
    SQ(contains, S_CONTAINS, contains, false), NB(neg, S_UNARY, negative), NB(pos, S_UNARY, positive),
    NB(abs, S_UNARY, absolute), NB(bool, S_INQUIRY, bool), NB(invert, S_UNARY, invert), NB(int, S_UNARY, int),
    NB(float, S_UNARY, float), NB(index, S_UNARY, index), NB(pow, S_TERNARY, power),
    NB(rpow, S_TERNARY_R, power), NB(ipow, S_TERNARY, inplace_power), BF(buffer, S_BUFFER, getbuffer),
    BF(release_buffer, S_RELEASE_BUFFER, releasebuffer), BINARY(add, add), BINARY(sub, subtract),
    BINARY(mul, multiply), BINARY(mod, remainder), BINARY(divmod, divmod), BINARY(lshift, lshift),
    BINARY(rshift, rshift), BINARY(and, and), BINARY(xor, xor), BINARY(or, or), BINARY(floordiv, floor_divide),
    BINARY(truediv, true_divide), BINARY(matmul, matrix_multiply), SQ(add, S_BINARY, concat, true),
    NB(iadd, S_BINARY, inplace_add), NB(isub, S_BINARY, inplace_subtract), NB(imul, S_BINARY, inplace_multiply),
    NB(imod, S_BINARY, inplace_remainder), NB(ilshift, S_BINARY, inplace_lshift),
    NB(irshift, S_BINARY, inplace_rshift), NB(iand, S_BINARY, inplace_and), NB(ixor, S_BINARY, inplace_xor),
    NB(ior, S_BINARY, inplace_or), NB(ifloordiv, S_BINARY, inplace_floor_divide),
    NB(itruediv, S_BINARY, inplace_true_divide), NB(imatmul, S_BINARY, inplace_matrix_multiply),
};
#define SLOT_DEFS (sizeof slot_defs / sizeof *slot_defs)

/* The class dict key that marks a C type whose `__getitem__` serves mappings alone. The prelude's
 * `_iter` reads it. */
#define MAPPING_ONLY "__zembed_mapping__"

static bool in_words(const void *p, const void *table, size_t size) {
    for (size_t i = 0; i < size / sizeof(void *); i++) if (((void *const *)table)[i] == p) return true;
    return false;
}

/* Whether `f` is one of the bridge's own forwarders, which a C type inherits from a static type and
 * which the guest class already provides, or no function. */
static bool is_forwarder(const void *f) {
    return f == NULL || in_words(f, zembed_slots, sizeof zembed_slots) ||
        in_words(f, &zembed_number, sizeof zembed_number) || in_words(f, &zembed_sequence, sizeof zembed_sequence) ||
        in_words(f, &zembed_mapping, sizeof zembed_mapping) || f == (void *)PyObject_GenericGetAttr ||
        f == (void *)PyObject_GenericSetAttr;
}

static bool add_method(Bridge *b, Entries *entries, enum How how, Callable c) {
    u32 index = add_callable(b, c);
    return index != UINT32_MAX && add_entry(entries, b, (Entry){.name = c.name, .how = how, .index = index});
}

static bool collect_methods(Bridge *b, Type *t, Entries *entries) {
    for (PyMethodDef *m = t->tp_methods; m != NULL && m->ml_name != NULL; m++) {
        enum How how = m->ml_flags & METH_CLASS ? HOW_CLASSMETHOD : m->ml_flags & METH_STATIC ? HOW_STATICMETHOD : HOW_METHOD;
        if (!add_method(b, entries, how, (Callable){.kind = C_FUNCTION, .flags = m->ml_flags,
            .func = (void *)m->ml_meth, .ty = t, .def = m, .name = m->ml_name})) return false;
        if (m->ml_doc != NULL && register_doc(b, short_name(t->tp_name), m->ml_name, m->ml_doc) < 0) return false;
    }
    return true;
}

static bool collect_getsets(Bridge *b, Type *t, Entries *entries) {
    for (PyGetSetDef *g = t->tp_getset; g != NULL && g->name != NULL; g++) {
        u32 set = UINT32_MAX;
        u32 get_ = add_callable(b, (Callable){.kind = C_GETTER, .func = (void *)g->get, .ty = t, .data = g->closure,
            .def = g, .name = g->name});
        if (get_ == UINT32_MAX) return false;
        if (g->set != NULL) {
            set = add_callable(b, (Callable){.kind = C_SETTER, .func = (void *)g->set, .ty = t, .data = g->closure, .name = g->name});
            if (set == UINT32_MAX) return false;
        }
        if (!add_entry(entries, b, (Entry){g->name, HOW_PROPERTY, get_, set})) return false;
        /* A getset's doc answers its `__doc__` under the class's name, as a method's does. */
        if (g->doc != NULL && register_doc(b, short_name(t->tp_name), g->name, g->doc) < 0) return false;
    }
    return true;
}

static bool collect_members(Bridge *b, Type *t, Entries *entries) {
    for (PyMemberDef *m = t->tp_members; m != NULL && m->name != NULL; m++) {
        if (strcmp(m->name, "__weaklistoffset__") == 0 || strcmp(m->name, "__dictoffset__") == 0 ||
            strcmp(m->name, "__vectorcalloffset__") == 0) continue;
        u32 set = UINT32_MAX;
        u32 get_ = add_callable(b, (Callable){.kind = C_MEMBER_GET, .ty = t, .data = m, .name = m->name});
        if (get_ == UINT32_MAX) return false;
        if ((m->flags & Py_READONLY) == 0) {
            set = add_callable(b, (Callable){.kind = C_MEMBER_SET, .ty = t, .data = m, .name = m->name});
            if (set == UINT32_MAX) return false;
        }
        if (!add_entry(entries, b, (Entry){m->name, HOW_PROPERTY, get_, set})) return false;
    }
    return true;
}

/* Whether an earlier definition that the type has already gives the dunder of `slot_defs[i]`. */
static bool is_shadowed(const bool *seen, size_t i) {
    if (!slot_defs[i].unless) return false;
    for (size_t j = 0; j < SLOT_DEFS; j++) if (seen[j] && strcmp(slot_defs[j].dunder, slot_defs[i].dunder) == 0) return true;
    return false;
}

static bool collect_slots(Bridge *b, Type *t, Entries *entries) {
    bool seen[SLOT_DEFS] = {false};
    for (size_t i = 0; i < SLOT_DEFS; i++) {
        const struct SlotDef *d = &slot_defs[i];
        void *f = table_slot(t, d->table, d->offset);
        if (is_forwarder(f) || is_shadowed(seen, i)) continue;
        seen[i] = true;
        Callable c = {.kind = C_SLOT, .slot = d->slot, .op = d->op, .func = f, .ty = t, .name = d->dunder};
        if (d->slot == S_ITEM) c.aux = table_slot(t, T_SEQUENCE, offsetof(PySequenceMethods, sq_length));
        if (!add_method(b, entries, HOW_METHOD, c)) return false;
    }
    return true;
}

/* The callables of a C type's methods, getsets, members and slots, as entries. */
static bool collect_entries(Bridge *b, Type *t, Entries *entries, bool own_finalizer) {
    if (!collect_methods(b, t, entries) || !collect_getsets(b, t, entries) || !collect_members(b, t, entries) ||
        !collect_slots(b, t, entries)) return false;
    if (t->tp_hash == PyObject_HashNotImplemented && !add_entry(entries, b, (Entry){"__hash__", HOW_NONE, 0, 0})) return false;
    /* A C type whose `__getitem__` is `mp_subscript` alone is no sequence, so iteration never falls
     * back to it, as numpy's scalars stay out of `tuple(x)` in CPython. */
    void *item = table_slot(t, T_SEQUENCE, offsetof(PySequenceMethods, sq_item));
    void *subscript = table_slot(t, T_MAPPING, offsetof(PyMappingMethods, mp_subscript));
    if (t->tp_iter == NULL && item == NULL && !is_forwarder(subscript) &&
        !add_entry(entries, b, (Entry){MAPPING_ONLY, HOW_NONE, 0, 0})) return false;
    if (!is_forwarder((void *)t->tp_init) && !add_method(b, entries, HOW_METHOD,
        (Callable){.kind = C_INIT, .func = (void *)t->tp_init, .ty = t, .name = "__init__"})) return false;
    if (t->tp_new != NULL && !add_method(b, entries, HOW_NEW,
        (Callable){.kind = C_NEW, .func = (void *)t->tp_new, .ty = t, .name = "__new__"})) return false;
    return !own_finalizer || add_method(b, entries, HOW_METHOD, (Callable){.kind = C_FINALIZE, .ty = t, .name = "__del__"});
}

/* A type's doc without the signature CPython's `__text_signature__` takes from its head. */
static const char *doc_text(const char *doc) {
    const char *end = strstr(doc, "\n--\n\n");
    return end == NULL ? doc : end + 5;
}

static Err cell_of(Bridge *b, u32 index, const char *name, bool method, Value *out) {
    return px_native_cell(VM(b), index, name, strlen(name), method, EMPTY, out);
}

static Err entry_value(Bridge *b, const Entry *e, Value *out) {
    Value inner, set = NONE;
    switch (e->how) {
    case HOW_METHOD: return cell_of(b, e->index, e->name, true, out);
    case HOW_CLASSMETHOD:
    case HOW_STATICMETHOD:
    case HOW_NEW:
        TRY(cell_of(b, e->index, e->name, false, &inner));
        return px_wrap(VM(b), e->how != HOW_CLASSMETHOD, inner, out);
    case HOW_NONE: return *out = NONE, OK;
    case HOW_PROPERTY:
        TRY(cell_of(b, e->index, e->name, false, &inner));
        if (e->setter != UINT32_MAX) TRY(cell_of(b, e->setter, e->name, false, &set));
        return px_property(VM(b), inner, set, e->name, strlen(e->name), out);
    }
    unreachable();
}

static Err set_name(Bridge *b, Value d, const char *name, Value v) {
    TEMPS(b);
    Value key;
    TRY(px_intern(VM(b), name, strlen(name), &key));
    return px_dict_set(VM(b), d, key, v);
}

static Err text_value(Bridge *b, const char *s, size_t len, Value *out) { return px_new_str(VM(b), s, len, UINT32_MAX, out); }

/* Build the class dict of a C type and prepare the helper call that makes its class. */
static Err prepare_class(Bridge *b, Type *t, const Entries *entries, int *outcome, Value *out) {
    const char *full = t->tp_name, *short_ = short_name(full);
    Value d, v, args[4], helper_, base;
    TRY(px_new_dict(VM(b), entries->len + 4, &d));
    for (u32 i = 0; i < entries->len; i++) {
        TEMPS(b);
        const Entry *e = &entries->items[i];
        Value key;
        TRY(px_intern(VM(b), e->name, strlen(e->name), &key));
        TRY(entry_value(b, e, &v));
        TRY(px_dict_set(VM(b), d, key, v));
    }
    TRY(short_ == full ? text_value(b, "builtins", 8, &v) : text_value(b, full, (size_t)(short_ - full) - 1, &v));
    TRY(set_name(b, d, "__module__", v));
    TRY(text_value(b, short_, strlen(short_), &v));
    TRY(set_name(b, d, "__qualname__", v));
    v = NONE;
    if (t->tp_doc != NULL) TRY(text_value(b, doc_text(t->tp_doc), strlen(doc_text(t->tp_doc)), &v));
    TRY(set_name(b, d, "__doc__", v));
    if (t->tp_dictoffset == 0) {
        TRY(px_new_tuple(VM(b), NULL, 0, &v));
        TRY(set_name(b, d, "__slots__", v));
    }
    TRY(class_of_ready(b, t->tp_base, &base));
    TRY(helper_value(b, "make_class", &helper_));
    /* The class keeps the whole `tp_name` for messages, and `__name__` reads its last part. */
    TRY(text_value(b, full, strlen(full), &args[0]));
    args[1] = base;
    args[2] = d;
    /* A C metatype, such as numpy's `_DTypeMeta`, becomes the class's metaclass. */
    Type *meta = Py_TYPE(t) ? Py_TYPE(t) : &PyType_Type;
    if (meta == &PyType_Type || !class_value(b, meta, &args[3])) args[3] = NONE;
    return prepare_outcome(b, helper_, args, 4, NONE, outcome, out);
}

/* Fills each NULL word of the table `to` from `from`. */
static void inherit_words(void *to, const void *from, size_t size) {
    for (size_t i = 0; i < size / sizeof(void *); i++) {
        if (((void **)to)[i] == NULL) ((void **)to)[i] = ((void *const *)from)[i];
    }
}

/* Copy each slot table entry a C type leaves empty from its C base, as CPython inherits. */
static void inherit_slots(Type *t, Type *base) {
#define INHERIT_TABLE(field) \
    if (base->field != NULL && t->field != NULL) inherit_words(t->field, base->field, sizeof *t->field); \
    else if (base->field != NULL) t->field = base->field
    INHERIT_TABLE(tp_as_number);
    INHERIT_TABLE(tp_as_sequence);
    INHERIT_TABLE(tp_as_mapping);
    INHERIT(tp_repr);
    INHERIT(tp_str);
    INHERIT(tp_hash);
    INHERIT(tp_call);
    INHERIT(tp_richcompare);
    INHERIT(tp_iter);
    INHERIT(tp_iternext);
    INHERIT(tp_getattro);
    INHERIT(tp_setattro);
    INHERIT(tp_descr_get);
    INHERIT(tp_descr_set);
}

/* Records the class in `RESULT_SLOT` as the guest class of `t`. */
static int register_type(Bridge *b, Type *t) {
    TEMPS(b);
    Value cls = value_of(b, RESULT_SLOT);
    u32 h = new_handle(b, cls);
    set_value(b, RESULT_SLOT, NONE);
    if (h == 0) return fail_msg(b, "the C heap is full");
    cls = value_of(b, h);
    if (contains(&b->heap, t)) {
        Header *hd = header(&b->heap, t);
        hd->kind = CTYPE;
        hd->handle = h;
        hd->flags |= IMMORTAL;
    } else if (!table_put(&b->foreign, &b->heap, (uintptr_t)t, h | CTYPE_BIT)) {
        return fail_msg(b, "the C heap is full");
    }
    u32 kind;
    if (!table_put(&b->mirrors, &b->heap, px_identity(VM(b), cls, &kind), (uintptr_t)t)) return fail_msg(b, "the C heap is full");
    /* A static type refuses new attributes, as CPython's do, and a type from a spec refuses them only
     * with Py_TPFLAGS_IMMUTABLETYPE. Messages name a C type by its dotted `tp_name`, as CPython's do. A
     * struct with a weak reference list accepts weak references, as CPython's type checks. */
    u32 bits = ((t->tp_flags & Py_TPFLAGS_IMMUTABLETYPE) != 0 ? IMMUTABLE_CLASS : 0) |
        (strchr(t->tp_name, '.') != NULL ? DOTTED_NAME : 0) | (t->tp_weaklistoffset != 0 ? WEAKREFABLE : 0);
    px_own_class(VM(b), cls, bits, (u64)(uintptr_t)t, h);
    t->tp_flags |= Py_TPFLAGS_READY;
    t->tp_dict = to_c(b, px_field(VM(b), cls, K_DICT));
    /* C reads `tp_bases` and `tp_mro` of a ready type, as Cython's vtable merge does. */
    t->tp_bases = to_c(b, px_field(VM(b), cls, K_BASES));
    if (t->tp_bases == NULL) return -1;
    t->tp_mro = to_c(b, px_field(VM(b), cls, K_MRO));
    if (t->tp_mro == NULL) return -1;
    /* `__flags__` reports the struct's flags, so a static type lacks Py_TPFLAGS_HEAPTYPE. */
    OWNED flags = PyLong_FromUnsignedLong(t->tp_flags);
    if (flags == NULL) return -1;
    OWNED set = HELPER(b, "set_type_flags", (Object *)t, flags);
    return set == NULL ? -1 : 0;
}

static int ready_one(Bridge *b, Type *t) {
    TEMPS(b);
    Type *base = t->tp_base != NULL ? t->tp_base : &PyBaseObject_Type;
    t->tp_base = base;
    /* A type without a metatype takes its base's, as CPython's `type_ready` does. */
    if (Py_TYPE(t) == NULL) ((Object *)t)->ob_type = Py_TYPE(base) != NULL ? Py_TYPE(base) : &PyType_Type;
    ((Object *)t)->ob_refcnt = _Py_IMMORTAL_REFCNT;
    bool c_base_ = is_c_type(b, base), heap_type = (t->tp_flags & Py_TPFLAGS_HEAPTYPE) != 0;
    if (c_base_) inherit_slots(t, base);
    inherit(t, base);
    if (t->tp_alloc == NULL) t->tp_alloc = PyType_GenericAlloc;
    if (t->tp_free == NULL) t->tp_free = PyObject_Free;
    if (t->tp_dealloc == NULL) t->tp_dealloc = zembed_instance_dealloc;
    if (t->tp_new == NULL && heap_type && base == &PyBaseObject_Type) t->tp_new = PyType_GenericNew;
    t->tp_flags |= base->tp_flags & INHERITED_FLAGS;
    /* A static type is immutable, as CPython's `type_ready` marks it. */
    if (!heap_type) t->tp_flags |= Py_TPFLAGS_IMMUTABLETYPE;
    Entries entries = {0};
    int result = -1, outcome = OUT_NONE;
    Value v = NONE;
    if (!collect_entries(b, t, &entries, !c_base_)) {
        fail_msg(b, "the C heap is full");
    } else if (GUEST(b, prepare_class(b, t, &entries, &outcome, &v))) {
        if (outcome == OUT_VALUE) set_value(b, RESULT_SLOT, v);
        if (outcome == OUT_NONE) fail_msg(b, "the class of a C type was not made");
        else if (outcome == OUT_VALUE || run_frame_value(b, v)) result = register_type(b, t);
    }
    if (entries.items != NULL) heap_free(&b->heap, entries.items);
    return result;
}
