/* Crossings of values between the guest heap and C, from src/python/capi/convert.zig. `to_c` returns a
 * new reference to the mirror of a guest value, creating it in the C heap with CPython's layout, and
 * `from_c` returns the guest value of any `PyObject *`. One guest object has one mirror while the
 * mirror lives (the mirror table), and a mirror's handle roots its object (law X1). An object C built
 * (`PENDING`) becomes a guest value when it first crosses back.
 *
 * Containers convert with an explicit work stack in the C heap, so nesting depth costs heap, not
 * native stack. */

static enum Shape shape_of(const Header *hd) { return (hd->flags >> 4) & 7; }
static void set_shape(Header *hd, enum Shape shape) { hd->flags = (hd->flags & 0x8F) | (u8)(shape << 4); }

/* The five words the mirror of a C function or descriptor keeps after its `PyObject`. A builtin
 * function reads them as `PyCFunctionObject` (`m_ml` first). A descriptor reads them as
 * `PyDescr_COMMON` (`d_type` first) and its definition (`d_method`, `d_getset` or `d_member` fourth).
 * The definitions are those C registered, and NULL for objects the interpreter defines. The names,
 * self and module stay NULL, which departs from CPython, so C reads those through calls. */
#define NATIVE_WORDS 5

/* The callable that the native cell `cell` names, or NULL for an interpreter native. */
static const Callable *callable_of(Bridge *b, Value cell) {
    if (!is_ref(cell) || px_kind(VM(b), cell) != G_NATIVE) return NULL;
    u32 k = px_native_index(VM(b), cell);
    return k < b->callable_len ? &b->callables[k] : NULL;
}

/* The mirror of a native function or of a getset descriptor, whose getter names the C definition. A
 * descriptor of a member reads as `member_descriptor`, as in CPython. */
static Object *native_mirror(Bridge *b, Value v, Type *ty) {
    TEMPS(b);
    bool descr = px_kind(VM(b), v) == G_PROPERTY;
    const Callable *c = callable_of(b, descr ? px_field(VM(b), v, 0) : v);
    bool member = c != NULL && c->kind == C_MEMBER_GET;
    /* A type slot's descriptor reads as `wrapper_descriptor`, as in CPython. */
    bool slot = c != NULL && c->kind != C_FUNCTION && ty == &PyMethodDescr_Type;
    Type *shown = member ? &PyMemberDescr_Type : slot ? &PyWrapperDescr_Type : ty;
    Object *o = new_object(b, sizeof(Object) + NATIVE_WORDS * sizeof(void *), shown, MIRROR);
    if (o == NULL) return NULL;
    void **words = (void **)(o + 1);
    memset(words, 0, NATIVE_WORDS * sizeof(void *));
    set_shape(header(&b->heap, o), SHAPE_NATIVE);
    if (c == NULL) return o;
    if (!descr && ty != &PyMethodDescr_Type) {
        words[0] = c->def;
        return o;
    }
    words[0] = c->ty;
    if (!slot) words[3] = member ? c->data : c->def;
    return o;
}

static DictExtra *dict_extra(Object *o) { return (DictExtra *)((u8 *)o + sizeof(PyDictObject)); }
static ModuleExtra *module_extra(Object *o) { return (ModuleExtra *)(o + 1); }

static bool is_immortal(const Object *o) {
#if SIZEOF_VOID_P > 4
    return (int32_t)o->ob_refcnt < 0;
#else
    return o->ob_refcnt == _Py_IMMORTAL_REFCNT;
#endif
}

static void incref(Object *o) {
    if (!is_immortal(o)) o->ob_refcnt += 1;
}

static void decref(Object *o) {
    if (is_immortal(o)) return;
    assert(o->ob_refcnt > 0);
    o->ob_refcnt -= 1;
    if (o->ob_refcnt == 0) dealloc(o);
}

/* Free an object whose count reached zero, through its type's deallocator (law X3). */
static void dealloc(Object *o) {
    Type *ty = Py_TYPE(o);
    if (ty == NULL) return;
    if (ty->tp_dealloc != NULL) {
        CALL_VOID1(ty->tp_dealloc, o);
        return;
    }
    Bridge *b = get();
    if (contains(&b->heap, o)) heap_free(&b->heap, o);
}

/* A new object of `size` bytes in the C heap with its count at one and the type `ty`, or NULL when the
 * heap is full. */
static Object *new_object(Bridge *b, size_t size, Type *ty, enum Kind kind) {
    assert(size >= sizeof(Object));
    Object *o = heap_alloc(&b->heap, size);
    if (o == NULL) return NULL;
    o->ob_refcnt = 1;
    o->ob_type = ty;
    Header *hd = header(&b->heap, o);
    hd->kind = kind;
    hd->handle = 0;
    hd->flags = 0;
    return o;
}

static Object *no_memory(Bridge *b) {
    set_memory_error(b);
    return NULL;
}

static bool fill(Bridge *b, Object *root);
static Object *single(Bridge *b, Value v);

/* A new reference to the mirror of `v`, or NULL with the error indicator set when the C heap is
 * full. */
static Object *to_c(Bridge *b, Value v) {
    Object *root = single(b, v);
    if (root == NULL) return no_memory(b);
    if (!contains(&b->heap, root)) return root;
    const Header *hd = header(&b->heap, root);
    bool ok = true;
    if ((hd->flags & UNFILLED) == 0 && hd->kind == MIRROR && shape_of(hd) == SHAPE_LIST) {
        /* A list mirror reads its items again at each crossing, since the guest may change them. */
        ok = sync_list(b, root);
    } else if (hd->kind == MIRROR && shape_of(hd) == SHAPE_BYTEARRAY) {
        /* A bytearray mirror copies its bytes again at each crossing, as a list reads its items. */
        ok = sync_byte_array(b, root);
    } else if ((hd->flags & UNFILLED) != 0) {
        ok = fill(b, root);
    }
    if (ok) return root;
    decref(root);
    return no_memory(b);
}

/* The first C type among `ty` and its bases, or NULL. */
static Type *c_base(Bridge *b, Type *ty) {
    u32 depth = 0;
    for (Type *t = ty; t != NULL; t = t->tp_base) {
        assert(++depth <= 64);
        if (is_c_type(b, t)) return t;
    }
    return NULL;
}

/* A mirror with no fields past the object's header. An instance of a class whose C base has a larger
 * struct stands for C memory and crosses only as its twin, so in checking mode the bridge stops there
 * before C reads fields that this block lacks. */
static Object *plain_mirror(Bridge *b, Value v, Type *ty) {
    if (checked) {
        const Type *base = c_base(b, ty);
        if (base != NULL && base->tp_basicsize > (Ssize)sizeof(Object)) {
            panic("C API: an instance of %s crossed without its C struct (its finalizer queued: %d)",
                  ty->tp_name, px_finalized(VM(b), v));
        }
    }
    return new_object(b, sizeof(Object), ty, MIRROR);
}

static Object *big_mirror(Bridge *b, Value v, Type *ty) {
    u32 negative, n = px_digits(VM(b), v, NULL, 0, &negative);
    Object *o = new_object(b, offsetof(PyLongObject, long_value.ob_digit) + (n ? n : 1) * 4, ty, MIRROR);
    if (o == NULL) return NULL;
    PyLongObject *l = (PyLongObject *)o;
    l->long_value.ob_digit[0] = 0;
    px_digits(VM(b), v, l->long_value.ob_digit, n, &negative);
    l->long_value.lv_tag = (n << _PyLong_NON_SIZE_BITS) | (n == 0 ? 1 : negative ? 2 : 0);
    return o;
}

/* A compact string of the guest str `v`. */
static Object *guest_str_mirror(Bridge *b, Value v, Type *ty) {
    u32 chars, len = px_text(VM(b), v, NULL, 0, &chars);
    u32 max = px_max_char(VM(b), v);
    Object *o = new_str(b, chars, max, len, ty, MIRROR);
    if (o == NULL) return NULL;
    if (max < 0x80) {
        px_text(VM(b), v, str_data(o), len, &chars);
        return o;
    }
    u8 *utf8 = (u8 *)((PyCompactUnicodeObject *)o)->utf8;
    px_text(VM(b), v, utf8, len, &chars);
    decode_into(o, utf8, len, chars);
    return o;
}

static Object *new_mirror(Bridge *b, Value v, u32 id, u32 kind) {
    TEMPS(b);
    Type *ty = type_of(b, px_class_of(VM(b), v));
    if (ty == NULL) return NULL;
    Object *o = NULL;
    u32 n;
    int which;
    switch (kind) {
    case G_STR: o = guest_str_mirror(b, v, ty); break;
    case G_BYTES:
        n = px_len(VM(b), v);
        o = new_bytes(b, n, ty, MIRROR);
        if (o != NULL) px_text(VM(b), v, (u8 *)bytes_data(o), n, &n);
        break;
    case G_BIGINT: o = big_mirror(b, v, ty); break;
    case G_TUPLE:
    case G_LIST:
        n = px_len(VM(b), v);
        o = kind == G_TUPLE ? new_tuple(b, n, ty, MIRROR) : new_list(b, n, ty, MIRROR);
        if (o != NULL && n > 0) header(&b->heap, o)->flags |= UNFILLED;
        break;
    case G_DICT:
        o = new_object(b, sizeof(PyDictObject) + sizeof(DictExtra), ty, MIRROR);
        if (o == NULL) break;
        memset(o + 1, 0, sizeof(PyDictObject) + sizeof(DictExtra) - sizeof(Object));
        ((PyDictObject *)o)->ma_used = px_len(VM(b), v);
        set_shape(header(&b->heap, o), SHAPE_DICT);
        break;
    case G_COMPLEX:
        o = new_object(b, sizeof(PyComplexObject), ty, MIRROR);
        if (o == NULL) break;
        ((PyComplexObject *)o)->cval.real = as_float(px_field(VM(b), v, 0));
        ((PyComplexObject *)o)->cval.imag = as_float(px_field(VM(b), v, 1));
        break;
    case G_NATIVE: o = native_mirror(b, v, ty); break;
    case G_PROPERTY:
        o = ty == &PyGetSetDescr_Type ? native_mirror(b, v, ty) : new_object(b, sizeof(Object), ty, MIRROR);
        break;
    case G_BYTEARRAY:
        o = new_object(b, sizeof(PyByteArrayObject), ty, MIRROR);
        if (o == NULL) break;
        memset(o + 1, 0, sizeof(PyByteArrayObject) - sizeof(Object));
        set_shape(header(&b->heap, o), SHAPE_BYTEARRAY);
        break;
    case G_MODULE:
        o = new_object(b, sizeof(Object) + sizeof(ModuleExtra), ty, MIRROR);
        if (o == NULL) break;
        *module_extra(o) = (ModuleExtra){0};
        set_shape(header(&b->heap, o), SHAPE_MODULE);
        break;
    default:
        which = datetime_kind(b, ty);
        o = which >= 0 ? datetime_mirror(b, v, ty, which) : plain_mirror(b, v, ty);
    }
    if (o == NULL) return NULL;
    Header *hd = header(&b->heap, o);
    hd->kind = MIRROR;
    hd->handle = new_handle(b, v);
    if (hd->handle == 0 || !table_put(&b->mirrors, &b->heap, id, (uintptr_t)o)) {
        if (hd->handle != 0) free_handle(b, hd->handle);
        hd->handle = 0;
        heap_free(&b->heap, o);
        return NULL;
    }
    /* A module lives as long as its machine, as CPython keeps it in `sys.modules`. */
    if (shape_of(hd) == SHAPE_MODULE) {
        o->ob_refcnt = _Py_IMMORTAL_REFCNT;
        hd->flags |= IMMORTAL;
    }
    return o;
}

/* The mirror of `v` without its container items, which `fill` sets. */
static Object *single(Bridge *b, Value v) {
    switch (v) {
    case NONE: return Py_None;
    case TRUE_: return Py_True;
    case FALSE_: return Py_False;
    case ELLIPSIS: return Py_Ellipsis;
    case NOT_IMPLEMENTED: return Py_NotImplemented;
    }
    if (is_small(v)) return new_long(b, as_small(v));
    if (is_float(v)) return new_float(b, as_float(v));
    if (!is_ref(v)) return NULL;
    u32 kind, id = px_identity(VM(b), v, &kind);
    Object *o = (Object *)(uintptr_t)table_get(&b->mirrors, id);
    if (o != NULL) {
        incref(o);
        return o;
    }
    if (kind == G_CLASS) return (Object *)type_of(b, v);
    return new_mirror(b, v, id, kind);
}

/* A tuple of `n` NULL items, which C fills before it crosses. */
static Object *new_tuple(Bridge *b, u32 n, Type *ty, enum Kind kind) {
    u32 room = n ? n : 1;
    Object *o = new_object(b, offsetof(PyTupleObject, ob_item) + (size_t)room * sizeof(Object *), ty, kind);
    if (o == NULL) return NULL;
    ((PyVarObject *)o)->ob_size = n;
    memset(tuple_items(o), 0, (size_t)room * sizeof(Object *));
    set_shape(header(&b->heap, o), SHAPE_TUPLE);
    return o;
}

static size_t tuple_len(Object *o) { return (size_t)((PyVarObject *)o)->ob_size; }
static Object **tuple_items(Object *o) { return ((PyTupleObject *)o)->ob_item; }

/* A list of `n` NULL items. */
static Object *new_list(Bridge *b, u32 n, Type *ty, enum Kind kind) {
    Object *o = new_object(b, sizeof(PyListObject), ty, kind);
    if (o == NULL) return NULL;
    PyListObject *l = (PyListObject *)o;
    l->ob_base.ob_size = n;
    l->allocated = n;
    l->ob_item = NULL;
    set_shape(header(&b->heap, o), SHAPE_LIST);
    if (n == 0) return o;
    l->ob_item = heap_alloc(&b->heap, (size_t)n * sizeof(Object *));
    if (l->ob_item == NULL) {
        heap_free(&b->heap, o);
        return NULL;
    }
    memset(l->ob_item, 0, (size_t)n * sizeof(Object *));
    return o;
}

static size_t list_len(Object *o) { return ((PyListObject *)o)->ob_item == NULL ? 0 : (size_t)((PyVarObject *)o)->ob_size; }
static Object **list_items(Object *o) { return ((PyListObject *)o)->ob_item; }

/* Drops the references of `n` items. */
static void drop_items(Object **items, size_t n) {
    for (size_t i = 0; i < n; i++) if (items[i] != NULL) decref(items[i]);
}

/* Read the items of a list mirror again from its guest list. Returns false when the C heap is
 * full. */
static bool sync_list(Bridge *b, Object *o) {
    Header *hd = header(&b->heap, o);
    assert(hd->kind == MIRROR);
    assert(shape_of(hd) == SHAPE_LIST);
    PyListObject *l = (PyListObject *)o;
    u32 n = px_len(VM(b), value_of(b, hd->handle));
    drop_items(list_items(o), list_len(o));
    l->ob_base.ob_size = 0;
    if (n > l->allocated || l->ob_item == NULL) {
        u32 room = n ? n : 1;
        size_t size = (size_t)room * sizeof(Object *);
        Object **fresh = l->ob_item ? heap_realloc(&b->heap, l->ob_item, size) : heap_alloc(&b->heap, size);
        if (fresh == NULL) return false;
        l->ob_item = fresh;
        l->allocated = room;
    }
    l->ob_base.ob_size = n;
    memset(l->ob_item, 0, (size_t)n * sizeof(Object *));
    if (n == 0) return true;
    hd->flags |= UNFILLED;
    return fill(b, o);
}

/* A stack of objects in the C heap. */
typedef struct { Object **items; u32 len, cap; } Stack;

static bool stack_push(Stack *st, Bridge *b, Object *o) {
    if (st->len == st->cap) {
        u32 cap = st->cap == 0 ? 16 : st->cap * 2;
        size_t size = (size_t)cap * sizeof(Object *);
        Object **fresh = st->items ? heap_realloc(&b->heap, st->items, size) : heap_alloc(&b->heap, size);
        if (fresh == NULL) return false;
        st->items = fresh;
        st->cap = cap;
    }
    st->items[st->len] = o;
    st->len += 1;
    return true;
}

static void stack_free(Stack *st, Bridge *b) {
    if (st->items != NULL) heap_free(&b->heap, st->items);
    *st = (Stack){0};
}

/* Set the items of one container mirror, and queue each new container among them. */
static bool fill_one(Bridge *b, Object *c, Stack *work) {
    Header *hd = header(&b->heap, c);
    hd->flags &= (u8)~UNFILLED;
    bool tuple = shape_of(hd) == SHAPE_TUPLE;
    u32 n = (u32)(tuple ? tuple_len(c) : list_len(c));
    for (u32 from = 0; from < n; from += 64) {
        TEMPS(b);
        Value items[64];
        u32 count = n - from < 64 ? n - from : 64;
        px_items(VM(b), value_of(b, hd->handle), from, items, count);
        for (u32 i = 0; i < count; i++) {
            Object *m = single(b, items[i]);
            if (m == NULL) return false;
            (tuple ? tuple_items(c) : list_items(c))[from + i] = m;
            if (contains(&b->heap, m) && (header(&b->heap, m)->flags & UNFILLED) != 0) {
                if (!stack_push(work, b, m)) return false;
            }
        }
    }
    return true;
}

/* Set the items of `root` and of every container mirror below it, without recursion. */
static bool fill(Bridge *b, Object *root) {
    Stack work = {0};
    bool ok = stack_push(&work, b, root);
    while (ok && work.len > 0) {
        work.len -= 1;
        Object *c = work.items[work.len];
        /* A new mirror that a container holds twice enters the stack twice, and a second fill would
         * overwrite the references the first one took. */
        if ((header(&b->heap, c)->flags & UNFILLED) != 0) ok = fill_one(b, c, &work);
    }
    stack_free(&work, b);
    return ok;
}

/* A new int holding `i`, as a value with no guest twin. */
static Object *new_long(Bridge *b, i64 i) {
    return long_from_u64(b, i < 0 ? 0 - (u64)i : (u64)i, i < 0, &PyLong_Type, VALUE);
}

/* An int of the magnitude `mag` and sign `negative`. */
static Object *long_from_u64(Bridge *b, u64 mag, bool negative, Type *ty, enum Kind kind) {
    u32 n = mag == 0 ? 0 : (64 - (u32)__builtin_clzll(mag) + 29) / 30;
    Object *o = new_object(b, offsetof(PyLongObject, long_value.ob_digit) + (n ? n : 1) * 4, ty, kind);
    if (o == NULL) return NULL;
    PyLongObject *l = (PyLongObject *)o;
    l->long_value.ob_digit[0] = 0;
    for (u32 d = 0; d < n; d++) l->long_value.ob_digit[d] = (u32)(mag >> (d * 30)) & 0x3FFFFFFF;
    l->long_value.lv_tag = (n << _PyLong_NON_SIZE_BITS) | (n == 0 ? 1 : negative ? 2 : 0);
    return o;
}

static Object *new_float(Bridge *b, double x) {
    Object *o = new_object(b, sizeof(PyFloatObject), &PyFloat_Type, VALUE);
    if (o != NULL) ((PyFloatObject *)o)->ob_fval = x;
    return o;
}

/* Bytes of length `n` with a NUL after them, for C to fill. */
static Object *new_bytes(Bridge *b, size_t n, Type *ty, enum Kind kind) {
    Object *o = new_object(b, offsetof(PyBytesObject, ob_sval) + n + 1, ty, kind);
    if (o == NULL) return NULL;
    ((PyVarObject *)o)->ob_size = (Ssize)n;
    ((PyBytesObject *)o)->ob_shash = -1;
    bytes_data(o)[n] = 0;
    return o;
}

static char *bytes_data(Object *o) { return ((PyBytesObject *)o)->ob_sval; }

/* The code point at `*i` of valid UTF-8, and the place of the next one. A surrogate, which the guest
 * keeps in three bytes, decodes too. */
static u32 next_cp(const u8 *s, size_t *i) {
    u8 c = s[*i];
    u32 n = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
    u32 cp = n == 1 ? c : c & (0x7F >> n);
    for (u32 k = 1; k < n; k++) cp = cp << 6 | (s[*i + k] & 0x3F);
    *i += n;
    return cp;
}

/* Encodes `cp` as UTF-8 into `out` and returns its length. */
static u32 encode_cp(u32 cp, u8 *out) {
    if (cp < 0x80) {
        out[0] = (u8)cp;
        return 1;
    }
    u32 n = cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4;
    for (u32 k = n - 1; k > 0; k--, cp >>= 6) out[k] = (u8)(0x80 | (cp & 0x3F));
    out[0] = (u8)((0xF00 >> n) | cp);
    return n;
}

static void write_char(Object *o, size_t i, u32 cp) {
    void *data = str_data(o);
    switch (str_kind(o)) {
    case 1: ((u8 *)data)[i] = (u8)cp; break;
    case 2: ((u16 *)data)[i] = (u16)cp; break;
    default: ((u32 *)data)[i] = cp;
    }
}

/* Sets the characters of a new string from its UTF-8. */
static void decode_into(Object *o, const u8 *bytes, size_t len, u32 chars) {
    size_t at = 0;
    for (size_t i = 0; i < len; at++) write_char(o, at, next_cp(bytes, &i));
    assert(at == chars);
}

/* A compact string of the UTF-8 `bytes`, which hold `chars` code points. */
static Object *str_mirror(Bridge *b, const u8 *bytes, size_t len, u32 chars, Type *ty) {
    u32 max = 0;
    for (size_t i = 0; i < len;) {
        u32 cp = next_cp(bytes, &i);
        if (cp > max) max = cp;
    }
    Object *o = new_str(b, chars, max, len, ty, MIRROR);
    if (o == NULL) return NULL;
    decode_into(o, bytes, len, chars);
    if (max >= 0x80) memcpy(((PyCompactUnicodeObject *)o)->utf8, bytes, len);
    return o;
}

/* The bits of `state` in CPython's layout: interned (2), kind (3), compact, ascii, static. */
static u32 state_bits(Object *o) {
    u32 bits;
    memcpy(&bits, &((PyASCIIObject *)o)->state, 4);
    return bits;
}
static void set_state_bits(Object *o, u32 bits) { memcpy(&((PyASCIIObject *)o)->state, &bits, 4); }
#define COMPACT_BIT (1u << 5)
#define ASCII_BIT (1u << 6)
static bool is_ascii(Object *o) { return (state_bits(o) & ASCII_BIT) != 0; }

/* A compact string of `chars` code points up to `max`, with room for `utf8_len` bytes of UTF-8 when it
 * is not ASCII. */
static Object *new_str(Bridge *b, size_t chars, u32 max, size_t utf8_len, Type *ty, enum Kind kind) {
    u32 char_kind = max < 0x100 ? 1 : max < 0x10000 ? 2 : 4;
    bool ascii = max < 0x80;
    size_t head = ascii ? sizeof(PyASCIIObject) : sizeof(PyCompactUnicodeObject);
    size_t data_len = (chars + 1) * char_kind;
    Object *o = new_object(b, head + data_len + (ascii ? 0 : utf8_len + 1), ty, kind);
    if (o == NULL) return NULL;
    PyASCIIObject *a = (PyASCIIObject *)o;
    a->length = (Ssize)chars;
    a->hash = -1;
    set_state_bits(o, char_kind << 2 | COMPACT_BIT | (ascii ? ASCII_BIT : 0));
    char *base = (char *)o;
    memset(base + head + chars * char_kind, 0, char_kind);
    if (!ascii) {
        PyCompactUnicodeObject *c = (PyCompactUnicodeObject *)o;
        c->utf8_length = (Ssize)utf8_len;
        c->utf8 = base + head + data_len;
        c->utf8[utf8_len] = 0;
    }
    return o;
}

static u32 str_kind(Object *o) { return (state_bits(o) >> 2) & 7; }

/* Whether a string holds its characters after its header. A C subclass's instance holds them in a
 * separate compact string, which `str_data` reads. */
static bool compact(Object *o) { return state_bits(o) == 0 || (state_bits(o) & COMPACT_BIT) != 0; }

static void *str_data(Object *o) {
    if (!compact(o)) return ((PyUnicodeObject *)o)->data.any;
    return (u8 *)o + (is_ascii(o) ? sizeof(PyASCIIObject) : sizeof(PyCompactUnicodeObject));
}

/* Fill the `PyUnicodeObject` fields of `o`, an instance of a C subclass of str, with the
 * characters of the compact string `holder`, which stays apart as CPython keeps a subclass's characters
 * apart. `dealloc_mirror` frees it. Returns false without a holder, when the C heap was full. */
static bool fill_str(Bridge *b, Object *o, Object *holder) {
    assert(Py_TYPE(o)->tp_basicsize >= (Ssize)sizeof(PyUnicodeObject));
    if (holder == NULL) return false;
    header(&b->heap, holder)->kind = RAW;
    PyCompactUnicodeObject *h = (PyCompactUnicodeObject *)holder, *u = (PyCompactUnicodeObject *)o;
    ((PyUnicodeObject *)o)->data.any = str_data(holder);
    u->_base.length = h->_base.length;
    u->_base.hash = -1;
    set_state_bits(o, state_bits(holder) & ~COMPACT_BIT);
    u->utf8_length = is_ascii(holder) ? h->_base.length : h->utf8_length;
    u->utf8 = is_ascii(holder) ? str_data(holder) : h->utf8;
    assert(!compact(o));
    return true;
}

/* Free the separate characters of a C subclass instance of str, which `fill_str` made. */
static void free_str(Bridge *b, Object *o) {
    if (compact(o) || ((PyUnicodeObject *)o)->data.any == NULL) return;
    size_t head = is_ascii(o) ? sizeof(PyASCIIObject) : sizeof(PyCompactUnicodeObject);
    u8 *holder = (u8 *)((PyUnicodeObject *)o)->data.any - head;
    assert(contains(&b->heap, holder));
    heap_free(&b->heap, holder);
}

/* Code point `i` of a string. */
static u32 str_char(Object *o, size_t i) {
    const void *data = str_data(o);
    switch (str_kind(o)) {
    case 1: return ((const u8 *)data)[i];
    case 2: return ((const u16 *)data)[i];
    default: return ((const u32 *)data)[i];
    }
}

static size_t str_len(Object *o) { return (size_t)((PyASCIIObject *)o)->length; }

/* Foreign handles with this bit name a weak cell of a static object's twin. */
#define WEAK_BIT (1ull << 32)
#define HANDLE_MASK 0xFFFFFFFFull

static Err memory_error(Bridge *b) { return px_raise(VM(b), "MemoryError", "the C heap is full"); }

/* The value of a singleton, or `EMPTY` for any other object. */
static Value singleton(const Object *o) {
    if (o == Py_None) return NONE;
    if (o == Py_True) return TRUE_;
    if (o == Py_False) return FALSE_;
    if (o == Py_Ellipsis) return ELLIPSIS;
    if (o == Py_NotImplemented) return NOT_IMPLEMENTED;
    return EMPTY;
}

/* The guest float or complex that `o` holds in the layout of `base`. */
static Err payload_of(Bridge *b, Object *o, const Type *base, Value *out) {
    if (base == &PyFloat_Type) {
        *out = float_value(((PyFloatObject *)o)->ob_fval);
        return OK;
    }
    assert(base == &PyComplex_Type);
    PyComplexObject *c = (PyComplexObject *)o;
    return px_new_complex(VM(b), c->cval.real, c->cval.imag, out);
}

static size_t digit_count(Object *o) { return ((PyLongObject *)o)->long_value.lv_tag >> _PyLong_NON_SIZE_BITS; }
static bool is_negative(Object *o) { return (((PyLongObject *)o)->long_value.lv_tag & 3) == 2; }

/* The guest int of a `PyLongObject`. */
static Err long_value(Bridge *b, Object *o, Value *out) {
    size_t n = digit_count(o);
    const u32 *digits = ((PyLongObject *)o)->long_value.ob_digit;
    if (n <= 1) {
        i64 m = n == 1 ? digits[0] : 0;
        *out = small(is_negative(o) ? -m : m);
        return OK;
    }
    if (n == 2) {
        i64 m = (i64)digits[1] << PyLong_SHIFT | digits[0];
        return px_from_i64(VM(b), is_negative(o) ? -m : m, out);
    }
    return px_new_big(VM(b), digits, n, is_negative(o), out);
}

/* The guest value of an object with no twin: an int, a float or a complex C made. */
static Err plain_value(Bridge *b, Object *o, Value *out) {
    if (Py_TYPE(o) == &PyFloat_Type || Py_TYPE(o) == &PyComplex_Type) return payload_of(b, o, Py_TYPE(o), out);
    return long_value(b, o, out);
}

static Err commit(Bridge *b, Object *root);
static Err twin(Bridge *b, Object *o, Value *out);
static Err static_twin(Bridge *b, Object *o, Value *out);

/* The guest value of `o`, which C lends. An object C built becomes a guest value here, which may need a
 * collection: the caller then repeats the call and finds the work done. */
static Err from_c(Bridge *b, Object *o, Value *out) {
    *out = singleton(o);
    if (*out != EMPTY) return OK;
    Type *ty = Py_TYPE(o);
    if (contains(&b->heap, o)) {
        Header *hd = header(&b->heap, o);
        switch (hd->kind) {
        case PENDING: TRY(commit(b, o)); /* fall through */
        case MIRROR:
        case CTYPE:
            *out = value_of(b, hd->handle);
            return OK;
        case VALUE: return plain_value(b, o, out);
        case INSTANCE: return twin(b, o, out);
        case RAW:
            if (ty != NULL && is_c_type(b, ty)) {
                hd->kind = INSTANCE;
                return twin(b, o, out);
            }
            if (ty == &PyType_Type) return class_of_ready(b, (Type *)o, out);
        }
        return px_raise(VM(b), "SystemError", "an object of unknown layout crossed from C");
    }
    u64 entry = table_get(&b->foreign, (uintptr_t)o);
    if (entry != 0) {
        if ((entry & WEAK_BIT) != 0) return static_twin(b, o, out);
        *out = value_of(b, (u32)(entry & HANDLE_MASK));
        return OK;
    }
    if (ty == NULL) return px_raise(VM(b), "SystemError", "an object without a type crossed from C");
    if (ty == &PyType_Type) return class_of_ready(b, (Type *)o, out);
    if (is_c_type(b, ty)) return static_twin(b, o, out);
    return px_raise(VM(b), "SystemError", "an object the bridge does not know crossed from C");
}

/* Whether reading `o` as a guest value allocates until `materialize` ran on it. */
static bool needs_cell(Bridge *b, Object *o) {
    if (singleton(o) != EMPTY) return false;
    if (!contains(&b->heap, o)) return table_get(&b->foreign, (uintptr_t)o) == 0;
    switch (header(&b->heap, o)->kind) {
    case VALUE: return Py_TYPE(o) == &PyComplex_Type || (Py_TYPE(o) == &PyLong_Type && digit_count(o) > 1);
    case INSTANCE:
    case RAW: return true;
    default: return false;
    }
}

/* Give `o` a handle when reading it would allocate, so `peek` reads it without allocating. */
static Err materialize(Bridge *b, Object *o) {
    if (!needs_cell(b, o)) return OK;
    TEMPS(b);
    Value v;
    TRY(from_c(b, o, &v));
    if (!contains(&b->heap, o)) return OK;
    Header *hd = header(&b->heap, o);
    if (hd->kind != VALUE) return OK;
    u32 h = new_handle(b, v);
    if (h == 0) return memory_error(b);
    hd->kind = MIRROR;
    hd->handle = h;
    u32 kind;
    if (is_ref(v) && !table_put(&b->mirrors, &b->heap, px_identity(VM(b), v, &kind), (uintptr_t)o)) return memory_error(b);
    return OK;
}

/* The guest value of `o` after `materialize`, which allocates nothing. */
static Value peek(Bridge *b, Object *o) {
    Value v = singleton(o);
    if (v != EMPTY) return v;
    if (!contains(&b->heap, o)) {
        u64 entry = table_get(&b->foreign, (uintptr_t)o);
        v = value_of(b, (u32)(entry & HANDLE_MASK));
        return (entry & WEAK_BIT) == 0 ? v : px_field(VM(b), v, 0);
    }
    const Header *hd = header(&b->heap, o);
    switch (hd->kind) {
    case MIRROR:
    case CTYPE: return value_of(b, hd->handle);
    case INSTANCE: return px_field(VM(b), value_of(b, hd->handle), 0);
    case VALUE:
        if (plain_value(b, o, &v) == OK) return v;
    }
    unreachable();
}

/* The items of a pending tuple or list. */
static Object **children(Bridge *b, Object *o, size_t *n) {
    switch (shape_of(header(&b->heap, o))) {
    case SHAPE_TUPLE: return *n = tuple_len(o), tuple_items(o);
    case SHAPE_LIST: return *n = list_len(o), list_items(o);
    default: return *n = 0, NULL;
    }
}

/* The guest str of a compact string C wrote. */
static Err str_value(Bridge *b, Object *o, Value *out) {
    size_t n = str_len(o), len = 0, at = 0;
    u8 scratch[4];
    for (size_t i = 0; i < n; i++) len += encode_cp(str_char(o, i), scratch);
    u8 *raw = heap_alloc(&b->heap, len ? len : 1);
    if (raw == NULL) return memory_error(b);
    for (size_t i = 0; i < n; i++) at += encode_cp(str_char(o, i), raw + at);
    assert(at == len);
    Err err = px_new_str(VM(b), (char *)raw, len, (u32)n, out);
    heap_free(&b->heap, raw);
    return err;
}

/* Build the guest value of one pending object whose children read without allocating. */
static Err commit_one(Bridge *b, Object *o) {
    TEMPS(b);
    Header *hd = header(&b->heap, o);
    assert(hd->kind == PENDING);
    Value v;
    enum Shape shape = shape_of(hd);
    if (shape == SHAPE_TUPLE || shape == SHAPE_LIST) {
        size_t n;
        Object **items = children(b, o, &n);
        Value *vals = heap_alloc(&b->heap, (n ? n : 1) * sizeof(Value));
        if (vals == NULL) return memory_error(b);
        for (size_t i = 0; i < n; i++) vals[i] = peek(b, items[i]);
        Err err = shape == SHAPE_TUPLE ? px_new_tuple(VM(b), vals, n, &v) : px_new_list(VM(b), vals, n, &v);
        heap_free(&b->heap, vals);
        TRY(err);
    } else if (Py_TYPE(o) == &PyBytes_Type) {
        TRY(px_new_bytes(VM(b), bytes_data(o), (size_t)((PyVarObject *)o)->ob_size, &v));
    } else {
        TRY(str_value(b, o, &v));
    }
    u32 h = new_handle(b, v), kind;
    if (h == 0) return memory_error(b);
    if (is_ref(v) && !table_put(&b->mirrors, &b->heap, px_identity(VM(b), v, &kind), (uintptr_t)o)) {
        free_handle(b, h);
        return memory_error(b);
    }
    hd->kind = MIRROR;
    hd->handle = h;
    return OK;
}

/* Queues the pending items of `c`, or commits it once they are done. */
static Err commit_step(Bridge *b, Stack *work) {
    Object *c = work->items[work->len - 1];
    Header *hd = header(&b->heap, c);
    size_t n;
    Object **items = children(b, c, &n);
    if (hd->kind != PENDING) {
        work->len -= 1;
        return OK;
    }
    if ((hd->flags & VISITING) == 0) {
        hd->flags |= VISITING;
        for (size_t i = 0; i < n; i++) {
            if (items[i] == NULL) return px_raise(VM(b), "SystemError", "a container C built holds NULL");
            if (!contains(&b->heap, items[i]) || header(&b->heap, items[i])->kind != PENDING) continue;
            if ((header(&b->heap, items[i])->flags & VISITING) != 0) {
                return px_raise(VM(b), "SystemError", "a container C built contains itself");
            }
            if (!stack_push(work, b, items[i])) return memory_error(b);
        }
        return OK;
    }
    work->len -= 1;
    hd->flags &= (u8)~VISITING;
    for (size_t i = 0; i < n; i++) TRY(materialize(b, items[i]));
    return commit_one(b, c);
}

/* Turn the pending object `root` and the pending objects below it into guest values, children first,
 * without recursion. A collection midway leaves the finished ones done. */
static Err commit(Bridge *b, Object *root) {
    Stack work = {0};
    Err err = stack_push(&work, b, root) ? OK : memory_error(b);
    while (err == OK && work.len > 0) err = commit_step(b, &work);
    if (err != OK) for (u32 i = 0; i < work.len; i++) header(&b->heap, work.items[i])->flags &= (u8)~VISITING;
    stack_free(&work, b);
    return err;
}

static Err new_twin(Bridge *b, Object *o, Value *out) {
    Value cls, payload;
    TRY(class_of_ready(b, Py_TYPE(o), &cls));
    if (px_layout_kind(VM(b), cls) == G_INSTANCE) return px_new_instance(VM(b), cls, out);
    /* A C subclass of float or complex boxes the value its struct holds, as a Python subclass boxes the
     * value its `__new__` received. */
    u32 depth = 0;
    for (Type *t = Py_TYPE(o); t != NULL; t = t->tp_base) {
        assert(++depth <= 64);
        if (t == &PyFloat_Type || t == &PyComplex_Type) {
            TRY(payload_of(b, o, t, &payload));
            return px_box_as(VM(b), cls, payload, out);
        }
    }
    return px_new_instance(VM(b), cls, out);
}

/* The twin of the C instance `o`: the guest instance that stands for it and holds one reference to it,
 * made on its first crossing and again after the last one died. A twin in the finalizer queue counts
 * as dead, since its finalizer drops its reference whatever runs before it. */
static Err twin(Bridge *b, Object *o, Value *out) {
    const Header *hd = header(&b->heap, o);
    if (hd->handle != 0) {
        *out = px_live_twin(VM(b), value_of(b, hd->handle));
        if (is_ref(*out)) return OK;
    }
    TRY(new_twin(b, o, out));
    return bind_twin(b, o, *out);
}

/* Make the guest instance `obj` the twin of the C instance `o`, which holds one reference to `o` from
 * then on. */
static Err bind_twin(Bridge *b, Object *o, Value obj) {
    TEMPS(b);
    Header *hd = header(&b->heap, o);
    assert(is_ref(obj));
    Value weak;
    TRY(px_new_weak(VM(b), obj, &weak));
    if (hd->handle == 0) {
        hd->handle = new_handle(b, weak);
        if (hd->handle == 0) return memory_error(b);
    } else {
        set_value(b, hd->handle, weak);
    }
    if (!table_put(&b->mirrors, &b->heap, px_twin(VM(b), obj, true), (uintptr_t)o)) return memory_error(b);
    incref(o);
    return OK;
}

/* The twin of a C instance outside the C heap, such as a static object of an extension. */
static Err static_twin(Bridge *b, Object *o, Value *out) {
    u64 addr = (uintptr_t)o, entry = table_get(&b->foreign, addr);
    if (entry != 0) {
        *out = px_live_twin(VM(b), value_of(b, (u32)(entry & HANDLE_MASK)));
        if (is_ref(*out)) return OK;
    }
    TRY(new_twin(b, o, out));
    TEMPS(b);
    Value weak;
    TRY(px_new_weak(VM(b), *out, &weak));
    u32 h = entry != 0 ? (u32)(entry & HANDLE_MASK) : new_handle(b, weak);
    if (h == 0) return memory_error(b);
    set_value(b, h, weak);
    if (!table_put(&b->foreign, &b->heap, addr, h | WEAK_BIT)) return memory_error(b);
    if (!table_put(&b->mirrors, &b->heap, px_twin(VM(b), *out, true), addr)) return memory_error(b);
    incref(o);
    return OK;
}

/* Release a mirror or an object C built whose count reached zero (law X3). The bridge's static types
 * and type mirrors name it as their deallocator. */
static void dealloc_mirror(Bridge *b, Object *o) {
    assert(contains(&b->heap, o));
    Header *hd = header(&b->heap, o);
    /* A mirror the cycle pass freed has no handle (cycles.c). */
    if (hd->kind == MIRROR && hd->handle != 0) {
        Value v = value_of(b, hd->handle);
        if (is_ref(v)) table_remove(&b->mirrors, px_root_identity(VM(b), hd->handle));
        free_handle(b, hd->handle);
        hd->handle = 0;
    }
    void *part = NULL;
    switch (shape_of(hd)) {
    case SHAPE_TUPLE: drop_items(tuple_items(o), tuple_len(o)); break;
    case SHAPE_LIST:
        drop_items(list_items(o), list_len(o));
        part = list_items(o);
        break;
    case SHAPE_DICT:
        drop_items(dict_extra(o)->lent, dict_extra(o)->lent_len);
        part = dict_extra(o)->lent;
        break;
    case SHAPE_BYTEARRAY: part = ((PyByteArrayObject *)o)->ob_bytes; break;
    default: break;
    }
    if (part != NULL) heap_free(&b->heap, part);
    if (Py_TYPE(o) != NULL && (Py_TYPE(o)->tp_flags & Py_TPFLAGS_UNICODE_SUBCLASS) != 0) free_str(b, o);
    heap_free(&b->heap, o);
}

/* Copy the guest bytearray's bytes into the C copy its mirror owns, which the mirror frees when it
 * dies. A guest bytearray moves with each collection, so C reads and exports the copy, and C's writes
 * to it never reach the guest. While an export holds the copy, it keeps its address, so a longer
 * bytearray refreshes nothing. Returns false when the C heap is full. */
static bool sync_byte_array(Bridge *b, Object *o) {
    const Header *hd = header(&b->heap, o);
    assert(hd->kind == MIRROR);
    assert(shape_of(hd) == SHAPE_BYTEARRAY);
    PyByteArrayObject *ba = (PyByteArrayObject *)o;
    Value v = value_of(b, hd->handle);
    u32 n = px_len(VM(b), v), chars;
    if ((Ssize)n + 1 > ba->ob_alloc) {
        if (ba->ob_exports > 0) return true;
        char *fresh = ba->ob_bytes ? heap_realloc(&b->heap, ba->ob_bytes, (size_t)n + 1) : heap_alloc(&b->heap, (size_t)n + 1);
        if (fresh == NULL) return false;
        ba->ob_bytes = fresh;
        ba->ob_start = fresh;
        ba->ob_alloc = (Ssize)n + 1;
    }
    px_text(VM(b), v, (u8 *)ba->ob_bytes, n, &chars);
    ba->ob_bytes[n] = 0;
    ba->ob_base.ob_size = n;
    return true;
}

/* Keep one reference to `item` in the dict mirror `d` until `d` dies, so a borrowed result of
 * `PyDict_GetItem` stays valid while C holds the dict. */
static bool lend(Bridge *b, Object *d, Object *item) {
    if (!contains(&b->heap, d) || shape_of(header(&b->heap, d)) != SHAPE_DICT) return true;
    DictExtra *extra = dict_extra(d);
    for (u32 i = 0; i < extra->lent_len; i++) {
        if (extra->lent[i] == item) {
            decref(item);
            return true;
        }
    }
    if (extra->lent_len == extra->lent_cap) {
        u32 cap = extra->lent_cap == 0 ? 8 : extra->lent_cap * 2;
        size_t size = (size_t)cap * sizeof(Object *);
        Object **fresh = extra->lent ? heap_realloc(&b->heap, extra->lent, size) : heap_alloc(&b->heap, size);
        if (fresh == NULL) return false;
        extra->lent = fresh;
        extra->lent_cap = cap;
    }
    extra->lent[extra->lent_len] = item;
    extra->lent_len += 1;
    return true;
}
