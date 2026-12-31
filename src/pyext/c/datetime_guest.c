/* The guest's date, datetime, time and timedelta classes as CPython's C structs, from
 * src/python/capi/datetime.zig. Their type mirrors take CPython's sizes, so Cython's import checks pass
 * and C subclasses lay out their fields after CPython's. A mirror of an instance holds the packed fields
 * that the `PyDateTime_GET_*` macros read, copied from the instance's slots, since the values never
 * change. A C subclass builds its instance through the guest class's `__new__`, and that instance
 * becomes the twin of the C struct (`zembed_datetime_new`). */

/* The classes in the order of `zembed_datetime_size`'s kinds. */
static const char *const class_names[4] = {"date", "datetime", "time", "timedelta"};

/* The slots of each kind, in the order `zembed_datetime_pack` reads them. A tzinfo slot comes last. */
static const char *const field_names[4][MAX_FIELDS + 1] = {
    {"_year", "_month", "_day"},
    {"_year", "_month", "_day", "_hour", "_minute", "_second", "_microsecond", "_fold", "_tzinfo"},
    {"_hour", "_minute", "_second", "_microsecond", "_fold", "_tzinfo"},
    {"_days", "_seconds", "_microseconds"},
};

/* The values of one instance, as `zembed_datetime_pack` takes them. */
typedef struct { long long values[MAX_FIELDS]; Value tz; } Fields;

Ssize zembed_datetime_size(int kind);
void zembed_datetime_pack(Object *o, int kind, const long long *values, Object *tz);
Object *zembed_datetime_tzinfo(Object *o, int kind);
Object *zembed_datetime_new(Type *subtype, Object *args, Object *kwargs);
void zembed_datetime_dealloc(Object *o);

/* The kind of `cls` when it is a class of `datetime` or `_pydatetime`, or -1. */
static int kind_of_class(Bridge *b, Value cls) {
    for (int i = 0; i < 4; i++) {
        if (px_is_datetime(VM(b), cls, class_names[i], strlen(class_names[i]))) return i;
    }
    return -1;
}

/* Give the type mirror `t` of the guest class `cls` CPython's layout when `cls` is one of the datetime
 * module's four classes. */
static void datetime_register(Bridge *b, Type *t, Value cls) {
    int kind = kind_of_class(b, cls);
    if (kind < 0) return;
    b->datetime.types[kind] = t;
    for (u32 i = 0; field_names[kind][i] != NULL; i++) {
        const char *name = field_names[kind][i];
        b->datetime.cells[kind][i] = px_slot_cell(VM(b), cls, name, strlen(name));
    }
    t->tp_basicsize = zembed_datetime_size(kind);
    t->tp_itemsize = 0;
    t->tp_new = zembed_datetime_new;
    t->tp_dealloc = zembed_datetime_dealloc;
    assert(t->tp_basicsize > (Ssize)sizeof(Object));
}

/* The kind of the nearest datetime class among `ty` and its bases, or -1. */
static int datetime_kind(const Bridge *b, Type *ty) {
    Type *const *types = b->datetime.types;
    if (types[0] == NULL && types[1] == NULL && types[2] == NULL && types[3] == NULL) return -1;
    u32 depth = 0;
    for (Type *t = ty; t != NULL; t = t->tp_base) {
        assert(++depth <= 64);
        for (int i = 0; i < 4; i++) if (types[i] == t) return i;
    }
    return -1;
}

/* The slot values of the guest instance `v`. An unset slot reads as 0. */
static Fields read_fields(Bridge *b, int kind, Value v) {
    Fields out = {.tz = NONE};
    if (!is_ref(v) || px_kind(VM(b), v) != G_INSTANCE) return out;
    for (u32 i = 0; field_names[kind][i] != NULL; i++) {
        u32 cell = b->datetime.cells[kind][i];
        if (cell == 0) continue;
        Value x = px_cell(VM(b), v, cell);
        if (strcmp(field_names[kind][i], "_tzinfo") == 0) {
            if (is_ref(x)) out.tz = x;
        } else if (is_small(x)) {
            out.values[i] = as_small(x);
        }
    }
    return out;
}

/* Write the packed fields into `o`. Returns false with the error indicator set when the tzinfo's mirror
 * finds no room. */
static bool pack(Bridge *b, Object *o, int kind, const Fields *f) {
    Object *tz = f->tz == NONE ? NULL : to_c(b, f->tz);
    if (tz == NULL && f->tz != NONE) return false;
    zembed_datetime_pack(o, kind, f->values, tz);
    return true;
}

/* A new mirror of the datetime instance `v`, or NULL when the C heap is full. */
static Object *datetime_mirror(Bridge *b, Value v, Type *ty, int kind) {
    TEMPS(b);
    assert(ty->tp_basicsize >= zembed_datetime_size(kind));
    Object *o = new_object(b, (size_t)ty->tp_basicsize, ty, MIRROR);
    if (o == NULL) return NULL;
    Fields f = read_fields(b, kind, v);
    if (pack(b, o, kind, &f)) return o;
    heap_free(&b->heap, o);
    return NULL;
}

/* Whether a C type stands between `ty` and the datetime class `base`, so its instances keep C fields
 * that only a twin's struct outlives the crossing with. */
static bool holds_c(Bridge *b, Type *ty, const Type *base) {
    u32 depth = 0;
    for (Type *t = ty; t != NULL && t != base; t = t->tp_base) {
        assert(++depth <= 64);
        if (!contains(&b->heap, t) || header(&b->heap, t)->kind != MIRROR) return true;
    }
    return false;
}

/* `tp_new` of the four classes and their subclasses. A guest subclass's instance comes from a call of
 * the class. A C subclass's instance comes from the guest class's `__new__` and becomes the twin of a
 * struct its `tp_alloc` returns, so its C fields and the guest object's slots stand for one value. */
Object *zembed_datetime_new(Type *subtype, Object *args, Object *kwargs) {
    Bridge *b = enter();
    TEMPS(b);
    int kind = datetime_kind(b, subtype);
    if (kind < 0) {
        raise_msg(b, "SystemError", "tp_new of a datetime class received an unrelated type");
        return NULL;
    }
    Type *base = b->datetime.types[kind];
    Object *call_args[] = {(Object *)base, (Object *)subtype, args ? args : Py_None, kwargs ? kwargs : Py_None};
    if (!holds_c(b, subtype, base)) return call_helper(b, "datetime_new", call_args, 4);
    if (!call_helper_slot(b, "datetime_new", call_args, 4)) return NULL;
    Value cls, made = take_value(b, RESULT_SLOT);
    if (!class_value(b, subtype, &cls)) return NULL;
    /* A `__new__` that returns another class's object returns it as it is, as CPython does. */
    if (!is_ref(made) || !px_same(VM(b), px_class_of(VM(b), made), cls)) return to_c(b, made);
    Object *o = (Object *)CALL2(subtype->tp_alloc ? subtype->tp_alloc : PyType_GenericAlloc, subtype, 0);
    if (o == NULL) return NULL;
    /* Make the helper's result the twin of `o` and read its slots. */
    if (GUEST(b, bind_twin(b, o, made))) {
        Fields f = read_fields(b, kind, made);
        if (pack(b, o, kind, &f)) return o;
    }
    decref(o);
    return NULL;
}

/* `tp_dealloc` of the four classes: release the tzinfo the struct holds, then the object. */
void zembed_datetime_dealloc(Object *o) {
    Bridge *b = get();
    int kind = datetime_kind(b, Py_TYPE(o));
    if (kind >= 0) {
        Object *tz = zembed_datetime_tzinfo(o, kind);
        if (tz != NULL) decref(tz);
    }
    dealloc_mirror(b, o);
}
