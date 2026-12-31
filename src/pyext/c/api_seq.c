/* The container protocols of the C API, from src/python/capi/api_seq.zig: tuples, lists, dicts, slices
 * and the abstract sequence and mapping functions. A tuple or list that C builds lives in the C heap
 * until it crosses, and a write to the mirror of a guest list writes the guest list too, so both sides
 * read the same items. Dicts live in the guest, and C reads them through mirrors. */

static void bad_call(Bridge *b) { raise_msg(b, "SystemError", "bad argument to internal function"); }

static bool is_shape(Bridge *b, Object *o, enum Shape shape) {
    return contains(&b->heap, o) && shape_of(header(&b->heap, o)) == shape;
}

static bool is_mirror(Bridge *b, Object *o) { return contains(&b->heap, o) && header(&b->heap, o)->kind == MIRROR; }

Object *PyTuple_New(Ssize n) {
    Bridge *b = enter();
    if (n >= 0) return or_memory(b, new_tuple(b, (u32)n, &PyTuple_Type, PENDING));
    bad_call(b);
    return NULL;
}

Ssize PyTuple_Size(Object *o) {
    Bridge *b = enter();
    if (is_shape(b, o, SHAPE_TUPLE)) return ((PyVarObject *)o)->ob_size;
    bad_call(b);
    return -1;
}

/* The item at `i`, which the container lends, or NULL with IndexError set. */
static Object *item_at(Bridge *b, Object **items, size_t n, Ssize i, const char *what) {
    if (i >= 0 && (size_t)i < n) return items[i];
    raise_fmt(b, "IndexError", "%s index out of range", what);
    return NULL;
}

Object *PyTuple_GetItem(Object *o, Ssize i) {
    Bridge *b = enter();
    if (is_shape(b, o, SHAPE_TUPLE)) return item_at(b, tuple_items(o), tuple_len(o), i, "tuple");
    bad_call(b);
    return NULL;
}

/* Puts `v` in a slot, whose reference it takes over. */
static void replace_item(Object **slot, Object *v) {
    Object *old = *slot;
    if (old != NULL) decref(old);
    *slot = v;
}

/* Store `v` at `i` of a tuple C builds, stealing the reference, as CPython does. */
int PyTuple_SetItem(Object *o, Ssize i, Object *v) {
    Bridge *b = enter();
    bool pending = is_shape(b, o, SHAPE_TUPLE) && header(&b->heap, o)->kind == PENDING;
    if (pending && i >= 0 && (size_t)i < tuple_len(o)) {
        replace_item(&tuple_items(o)[i], v);
        return 0;
    }
    if (v != NULL) decref(v);
    if (pending) raise_msg(b, "IndexError", "tuple assignment index out of range"); else bad_call(b);
    return -1;
}

static Ssize clamp(Ssize i, Ssize low, Ssize high) { return i < low ? low : i > high ? high : i; }

Object *PyTuple_GetSlice(Object *o, Ssize low, Ssize high) {
    Bridge *b = enter();
    if (!is_shape(b, o, SHAPE_TUPLE)) return bad_call(b), NULL;
    Ssize n = (Ssize)tuple_len(o), lo = clamp(low, 0, n), hi = clamp(high, lo, n);
    Object *t = new_tuple(b, (u32)(hi - lo), &PyTuple_Type, PENDING);
    if (t == NULL) return no_memory(b);
    for (Ssize i = 0; i < hi - lo; i++) {
        Object *item = tuple_items(o)[lo + i];
        incref(item);
        tuple_items(t)[i] = item;
    }
    return t;
}

Object *PyList_New(Ssize n) {
    Bridge *b = enter();
    if (n >= 0) return or_memory(b, new_list(b, (u32)n, &PyList_Type, PENDING));
    bad_call(b);
    return NULL;
}

/* The list `o`, its items read again from the guest when it mirrors one, or NULL. */
static Object *list_of(Bridge *b, Object *o) {
    if (!is_shape(b, o, SHAPE_LIST)) return bad_call(b), NULL;
    return is_mirror(b, o) && !sync_list(b, o) ? no_memory(b) : o;
}

Ssize PyList_Size(Object *o) {
    Object *l = list_of(enter(), o);
    return l == NULL ? -1 : ((PyVarObject *)l)->ob_size;
}

Object *PyList_GetItem(Object *o, Ssize i) {
    Bridge *b = enter();
    Object *l = list_of(b, o);
    return l == NULL ? NULL : item_at(b, list_items(l), list_len(l), i, "list");
}

Object *PyList_GetItemRef(Object *o, Ssize i) {
    Object *item = PyList_GetItem(o, i);
    if (item != NULL) incref(item);
    return item;
}

/* Store `v` at `i`, stealing the reference. A guest list takes the value first. */
int PyList_SetItem(Object *o, Ssize i, Object *v) {
    Bridge *b = enter();
    Object *l = list_of(b, o);
    if (l == NULL) return decref(v), -1;
    if (i < 0 || (size_t)i >= list_len(l)) {
        decref(v);
        raise_msg(b, "IndexError", "list assignment index out of range");
        return -1;
    }
    if (is_mirror(b, l)) {
        OWNED at = PyLong_FromSsize_t(i);
        if (at == NULL) return -1;
        if (HELP_VOID("setitem", l, at, v) < 0) return decref(v), -1;
    }
    replace_item(&list_items(l)[i], v);
    return 0;
}

/* Grow the item array of a list C builds by one slot, or return false. */
static bool grow_list(Bridge *b, PyListObject *l) {
    Ssize n = l->ob_base.ob_size;
    if (n < l->allocated) return true;
    Ssize cap = n * 2 > 8 ? n * 2 : 8;
    size_t size = (size_t)cap * sizeof(Object *);
    Object **fresh = l->ob_item != NULL ? heap_realloc(&b->heap, l->ob_item, size) : heap_alloc(&b->heap, size);
    if (fresh == NULL) return false;
    l->ob_item = fresh;
    l->allocated = cap;
    return true;
}

int PyList_Append(Object *o, Object *v) {
    Bridge *b = enter();
    if (!is_shape(b, o, SHAPE_LIST)) return bad_call(b), -1;
    if (is_mirror(b, o)) {
        if (HELP_VOID("list_append", o, v) < 0) return -1;
        return sync_list(b, o) ? 0 : -1;
    }
    PyListObject *l = (PyListObject *)o;
    if (!grow_list(b, l)) return no_memory(b), -1;
    incref(v);
    l->ob_item[l->ob_base.ob_size] = v;
    l->ob_base.ob_size += 1;
    return 0;
}

/* Run a list method of the guest on `args[0]`, which crosses first, then read the items again. */
static int list_method(const char *name, Object *const *args, u32 n) {
    Bridge *b = enter();
    if (!is_shape(b, args[0], SHAPE_LIST)) return bad_call(b), -1;
    if (helper_void(name, args, n) < 0) return -1;
    return !is_mirror(b, args[0]) || sync_list(b, args[0]) ? 0 : -1;
}
#define LIST_METHOD(name, ...) list_method((name), LIST_(__VA_ARGS__))

int PyList_Insert(Object *o, Ssize i, Object *v) {
    OWNED at = PyLong_FromSsize_t(i);
    return at == NULL ? -1 : LIST_METHOD("list_insert", o, at, v);
}

int PyList_Sort(Object *o) { return LIST_METHOD("list_sort", o); }
int PyList_Reverse(Object *o) { return LIST_METHOD("list_reverse", o); }
int PyList_Extend(Object *o, Object *iterable) { return LIST_METHOD("list_extend", o, iterable); }
int PyList_Clear(Object *o) { return LIST_METHOD("list_clear", o); }

/* The helper `get_slice` on two bounds. */
static Object *get_slice(Object *o, Ssize low, Ssize high) {
    OWNED lo = PyLong_FromSsize_t(low);
    if (lo == NULL) return NULL;
    OWNED hi = PyLong_FromSsize_t(high);
    return hi == NULL ? NULL : HELP("get_slice", o, lo, hi);
}

Object *PyList_GetSlice(Object *o, Ssize low, Ssize high) { return get_slice(o, low, high); }

int PyList_SetSlice(Object *o, Ssize low, Ssize high, Object *v) {
    OWNED lo = PyLong_FromSsize_t(low);
    if (lo == NULL) return -1;
    OWNED hi = PyLong_FromSsize_t(high);
    return hi == NULL ? -1 : LIST_METHOD("set_slice", o, lo, hi, v != NULL ? v : Py_None);
}

Object *PyList_AsTuple(Object *o) { return HELP("tuple", o); }

/* A new guest dict, through its mirror. */
Object *PyDict_New(void) {
    Bridge *b = enter();
    TEMPS(b);
    Value d;
    return GUEST(b, px_new_dict(VM(b), 0, &d)) ? to_c(b, d) : NULL;
}

/* Keep the mirror `v` alive while the dict mirror `d` lives, as the dict holds the value: 0, or -1 with
 * MemoryError set. */
static int hold_value(Object *d, Object *v) {
    Bridge *b = get();
    if (!is_mirror(b, v)) return 0;
    incref(v);
    if (lend(b, d, v)) return 0;
    decref(v);
    no_memory(b);
    return -1;
}

/* Store `v` under `key`. The dict holds the mirror of `v` from then on, as CPython's dict holds its
 * value, so C may keep the pointer after its own reference ends. */
int PyDict_SetItem(Object *d, Object *key, Object *v) {
    return HELP_VOID("setitem", d, key, v) < 0 ? -1 : hold_value(d, v);
}

int PyDict_SetItemString(Object *d, const char *key, Object *v) {
    OWNED k = PyUnicode_FromString(key);
    return k == NULL ? -1 : PyDict_SetItem(d, k, v);
}

int PyDict_DelItem(Object *d, Object *key) { return HELP_VOID("delitem", d, key); }

int PyDict_DelItemString(Object *d, const char *key) {
    OWNED k = PyUnicode_FromString(key);
    return k == NULL ? -1 : PyDict_DelItem(d, k);
}

/* 1 and a new reference to the value of `key`, 0 when it is missing, or -1 with the error indicator
 * set. */
int PyDict_GetItemRef(Object *d, Object *key, Object **result) {
    *result = NULL;
    Object *r = HELP("dict_get", d, key);
    if (r == NULL) return -1;
    if (is_missing(get(), r) == 1) return decref(r), 0;
    *result = r;
    return 1;
}

int PyDict_GetItemStringRef(Object *d, const char *key, Object **result) {
    *result = NULL;
    OWNED k = PyUnicode_FromString(key);
    return k == NULL ? -1 : PyDict_GetItemRef(d, k, result);
}

/* The value of `key`, which the dict lends, or NULL with an exception set. */
Object *PyDict_GetItemWithError(Object *d, Object *key) {
    Object *r = NULL;
    if (PyDict_GetItemRef(d, key, &r) <= 0) return NULL;
    Bridge *b = get();
    return lend(b, d, r) ? r : no_memory(b);
}

/* The value of `key`, which the dict lends, or NULL with no exception set. */
Object *PyDict_GetItem(Object *d, Object *key) {
    Object *r = PyDict_GetItemWithError(d, key);
    if (r == NULL) PyErr_Clear();
    return r;
}

Object *PyDict_GetItemString(Object *d, const char *key) {
    OWNED k = PyUnicode_FromString(key);
    if (k != NULL) return PyDict_GetItem(d, k);
    PyErr_Clear();
    return NULL;
}

int PyDict_Contains(Object *d, Object *key) { return HELP_BOOL("contains", d, key); }

int PyDict_ContainsString(Object *d, const char *key) {
    OWNED k = PyUnicode_FromString(key);
    return k == NULL ? -1 : PyDict_Contains(d, k);
}

Ssize PyDict_Size(Object *d) { return PyObject_Size(d); }
Object *PyDict_Copy(Object *d) { return HELP("dict", d); }
void PyDict_Clear(Object *d) { HELP_VOID("dict_clear", d); }
Object *PyDict_Keys(Object *d) { return HELP("dict_keys", d); }
Object *PyDict_Values(Object *d) { return HELP("dict_values", d); }
Object *PyDict_Items(Object *d) { return HELP("dict_items", d); }
int PyDict_Update(Object *d, Object *other) { return HELP_VOID("dict_update", d, other); }
int PyDict_Merge(Object *d, Object *other, int override) {
    return HELP_VOID("dict_merge", d, other, override != 0 ? Py_True : Py_False);
}

Object *PyDict_SetDefault(Object *d, Object *key, Object *v) {
    Object *r = HELP("setdefault", d, key, v);
    if (r == NULL) return NULL;
    Bridge *b = get();
    return lend(b, d, r) ? r : no_memory(b);
}

int PyDict_SetDefaultRef(Object *d, Object *key, Object *v, Object **result) {
    int had = PyDict_Contains(d, key);
    if (had < 0) return -1;
    Object *r = HELP("setdefault", d, key, v);
    if (r == NULL) return -1;
    if (hold_value(d, r) < 0) return decref(r), -1;
    if (result != NULL) *result = r; else decref(r);
    return had;
}

/* Reads the entry at `pos` or later. `next` is 0 past the last, or for an object that is no dict. */
static Err next_entry(Bridge *b, Object *d, u32 pos, Value *key, Value *value, u32 *next) {
    Value v;
    *next = 0;
    TRY(from_c(b, d, &v));
    if (is_ref(v) && px_kind(VM(b), v) == G_DICT) *next = px_dict_entry(VM(b), v, pos, key, value);
    return OK;
}

/* The mirror of `v`, which the dict lends, or NULL. */
static Object *lent(Bridge *b, Object *d, Value v) {
    Object *o = to_c(b, v);
    return o != NULL && lend(b, d, o) ? o : NULL;
}

int PyDict_Next(Object *d, Ssize *pos, Object **key, Object **value) {
    Bridge *b = enter();
    TEMPS(b);
    Value kv, vv;
    u32 next;
    if (*pos < 0) return 0;
    if (!GUEST(b, next_entry(b, d, (u32)*pos, &kv, &vv, &next))) return PyErr_Clear(), 0;
    if (next == 0) return 0;
    Object *k = lent(b, d, kv);
    if (k == NULL) return 0;
    Object *v = lent(b, d, vv);
    if (v == NULL) return 0;
    if (key != NULL) *key = k;
    if (value != NULL) *value = v;
    *pos = next;
    return 1;
}

static Err frozenset_add(Bridge *b, Object *set, Object *key) {
    Value s, k;
    TRY(from_c(b, set, &s));
    assert(is_ref(s));
    assert(px_kind(VM(b), s) == G_FROZENSET);
    TRY(from_c(b, key, &k));
    return px_frozenset_add(VM(b), s, k);
}

/* Add `key` to the frozenset `set` in place: 0, or -1 with the error set. C builds a frozenset this way
 * before any other code sees it, as CPython's PySet_Add allows. */
int zembed_frozenset_add(Object *set, Object *key) {
    Bridge *b = enter();
    TEMPS(b);
    return GUEST(b, frozenset_add(b, set, key)) ? 0 : -1;
}

Object *PyDictProxy_New(Object *d) { return HELP("mappingproxy", d); }

/* The type of `o` when C defined it, whose slots then answer the protocol checks. */
static const Type *c_slots(Object *o) {
    Type *ty = Py_TYPE(o);
    return ty != NULL && is_c_type(get(), ty) ? ty : NULL;
}

/* A C type is a sequence by its `sq_item` slot alone, so numpy reads a dtype, which has only
 * `mp_subscript`, as a scalar, as CPython does. */
int PySequence_Check(Object *o) {
    if (Py_TYPE(o) == &PyDict_Type) return 0;
    const Type *ty = c_slots(o);
    if (ty != NULL) return ty->tp_as_sequence != NULL && ty->tp_as_sequence->sq_item != NULL;
    return quiet(HELP_BOOL("is_sequence", o));
}

Ssize PySequence_Size(Object *o) { return PyObject_Size(o); }
#undef PySequence_Length
Ssize PySequence_Length(Object *o) { return PyObject_Size(o); }

Object *PySequence_GetItem(Object *o, Ssize i) {
    OWNED at = PyLong_FromSsize_t(i);
    return at == NULL ? NULL : HELP("getitem", o, at);
}

/* Read a list mirror's items again after the guest changed them. */
static int resync(Object *o) {
    Bridge *b = get();
    return !is_shape(b, o, SHAPE_LIST) || !is_mirror(b, o) || sync_list(b, o) ? 0 : -1;
}

int PySequence_SetItem(Object *o, Ssize i, Object *v) {
    OWNED at = PyLong_FromSsize_t(i);
    return at == NULL || HELP_VOID("setitem", o, at, v) < 0 ? -1 : resync(o);
}

int PySequence_DelItem(Object *o, Ssize i) {
    OWNED at = PyLong_FromSsize_t(i);
    return at == NULL || HELP_VOID("delitem", o, at) < 0 ? -1 : resync(o);
}

Object *PySequence_GetSlice(Object *o, Ssize low, Ssize high) { return get_slice(o, low, high); }
Object *PySequence_Concat(Object *a, Object *b) { return HELP("concat", a, b); }

Object *PySequence_InPlaceConcat(Object *a, Object *b) {
    Object *r = HELP("iadd", a, b);
    return r == NULL || resync(a) < 0 ? NULL : r;
}

Object *PySequence_Repeat(Object *o, Ssize n) {
    OWNED k = PyLong_FromSsize_t(n);
    return k == NULL ? NULL : HELP("repeat", o, k);
}

Object *PySequence_InPlaceRepeat(Object *o, Ssize n) {
    OWNED k = PyLong_FromSsize_t(n);
    Object *r = k == NULL ? NULL : HELP("imul", o, k);
    return r == NULL || resync(o) < 0 ? NULL : r;
}

int PySequence_Contains(Object *o, Object *v) { return HELP_BOOL("contains", o, v); }

Ssize PySequence_Index(Object *o, Object *v) {
    OWNED r = HELP("seq_index", o, v);
    return r == NULL ? -1 : PyLong_AsSsize_t(r);
}

Ssize PySequence_Count(Object *o, Object *v) {
    OWNED r = HELP("seq_count", o, v);
    return r == NULL ? -1 : PyLong_AsSsize_t(r);
}

Object *PySequence_Tuple(Object *o) {
    if (Py_TYPE(o) != &PyTuple_Type) return HELP("tuple", o);
    incref(o);
    return o;
}

Object *PySequence_List(Object *o) { return HELP("list", o); }

/* The list or tuple `o`, or a new list of its items, so C may read `ob_item`. */
Object *PySequence_Fast(Object *o, const char *msg) {
    if (Py_TYPE(o) == &PyTuple_Type || Py_TYPE(o) == &PyList_Type) {
        Bridge *b = enter();
        incref(o);
        if (Py_TYPE(o) != &PyList_Type || !is_mirror(b, o) || sync_list(b, o)) return o;
        decref(o);
        return no_memory(b);
    }
    Object *r = HELP("list", o);
    if (r != NULL) return r;
    PyErr_Clear();
    raise_msg(get(), "TypeError", msg);
    return NULL;
}

/* An iterator over `o[0]`, `o[1]` and on. It never calls `__iter__`, since a type's `tp_iter` may
 * return this iterator. */
Object *PySeqIter_New(Object *o) { return HELP("seq_iter", o); }

int PyMapping_Check(Object *o) {
    const Type *ty = c_slots(o);
    if (ty != NULL) return ty->tp_as_mapping != NULL && ty->tp_as_mapping->mp_subscript != NULL;
    return quiet(HELP_BOOL("is_mapping", o));
}

Ssize PyMapping_Size(Object *o) { return PyObject_Size(o); }
Object *PyMapping_Keys(Object *o) { return HELP("dict_keys", o); }
Object *PyMapping_Values(Object *o) { return HELP("dict_values", o); }
Object *PyMapping_Items(Object *o) { return HELP("dict_items", o); }
int PyMapping_HasKey(Object *o, Object *key) { return quiet(HELP_BOOL("contains", o, key)); }

Object *PySlice_New(Object *start, Object *stop, Object *step) {
    return HELP("slice_", start != NULL ? start : Py_None, stop != NULL ? stop : Py_None, step != NULL ? step : Py_None);
}

/* Read a slice's bounds as indices clamped to `Py_ssize_t`, as CPython's `PySlice_Unpack`. */
int PySlice_Unpack(Object *slice, Ssize *start, Ssize *stop, Ssize *step) {
    OWNED t = HELP("slice_unpack", slice);
    if (t == NULL) return -1;
    assert(is_shape(get(), t, SHAPE_TUPLE));
    assert(tuple_len(t) == 3);
    *start = PyLong_AsSsize_t(tuple_items(t)[0]);
    *stop = PyLong_AsSsize_t(tuple_items(t)[1]);
    *step = PyLong_AsSsize_t(tuple_items(t)[2]);
    return 0;
}

/* Clamp unpacked bounds to a sequence of `length` and return the slice's length. */
Ssize PySlice_AdjustIndices(Ssize length, Ssize *start, Ssize *stop, Ssize step) {
    assert(step != 0);
    assert(length >= 0);
    Ssize lower = step < 0 ? -1 : 0, upper = step < 0 ? length - 1 : length;
    Ssize *const bounds[] = {start, stop};
    for (int i = 0; i < 2; i++) {
        Ssize *p = bounds[i];
        if (*p < 0) {
            *p += length;
            if (*p < 0) *p = lower;
        } else if (*p >= length) {
            *p = upper;
        }
    }
    if (step < 0) return *stop < *start ? (*start - *stop - 1) / -step + 1 : 0;
    return *start < *stop ? (*stop - *start - 1) / step + 1 : 0;
}

#undef PySlice_GetIndicesEx
int PySlice_GetIndicesEx(Object *slice, Ssize length, Ssize *start, Ssize *stop, Ssize *step, Ssize *slicelength) {
    *slicelength = 0;
    if (PySlice_Unpack(slice, start, stop, step) < 0) return -1;
    *slicelength = PySlice_AdjustIndices(length, start, stop, *step);
    return 0;
}
