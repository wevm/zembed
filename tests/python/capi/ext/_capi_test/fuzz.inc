/* The fuzz target's interpreter (tests/python/capi/fuzz.zig): each byte of the input picks
   an API call on a pool of owned references, as an extension makes them, and forged objects
   with a builtin type but a raw block must fail to cross with an exception, not a crash.
   Every reference the program takes it releases. Lists that hold themselves and nodes that
   hold each other form cycles, which the next full collection frees, so the bridge holds no
   object after it. */

#define FUZZ_SLOTS 8

static PyTypeObject NodeType;

typedef struct {
    const unsigned char *at;
    const unsigned char *end;
    PyObject *slots[FUZZ_SLOTS];
} Fuzz;

static unsigned fuzz_byte(Fuzz *f) {
    return f->at < f->end ? *f->at++ : 0;
}

static PyObject *fuzz_slot(Fuzz *f) {
    PyObject *o = f->slots[fuzz_byte(f) % FUZZ_SLOTS];
    return o ? o : Py_None;
}

/* Store a new reference, or clear the error a failed call left. */
static void fuzz_store(Fuzz *f, PyObject *o) {
    unsigned at = fuzz_byte(f) % FUZZ_SLOTS;
    if (!o) {
        PyErr_Clear();
        return;
    }
    Py_XSETREF(f->slots[at], o);
}

static PyObject *fuzz_container(Fuzz *f, int list) {
    Py_ssize_t n = (Py_ssize_t)(fuzz_byte(f) % 6);
    PyObject *c = list ? PyList_New(0) : PyTuple_New(n);
    if (!c)
        return NULL;
    for (Py_ssize_t i = 0; i < n; i++) {
        PyObject *item = Py_NewRef(fuzz_slot(f));
        if (list) {
            int failed = PyList_Append(c, item);
            Py_DECREF(item);
            if (failed < 0) {
                Py_DECREF(c);
                return NULL;
            }
        } else
            PyTuple_SET_ITEM(c, i, item);
    }
    return c;
}

/* A block with a builtin type that no constructor made, which must not cross. */
static void fuzz_forged(Fuzz *f) {
    static PyTypeObject *const forged_types[] = {&PyLong_Type, &PyTuple_Type, &PyUnicode_Type, &PyList_Type};
    size_t size = 16 + fuzz_byte(f) % 64;
    PyObject *o = PyObject_Malloc(size);
    if (!o) {
        PyErr_Clear();
        return;
    }
    for (size_t i = sizeof(PyObject); i < size; i++)
        ((unsigned char *)o)[i] = (unsigned char)fuzz_byte(f);
    o->ob_refcnt = 1;
    o->ob_type = forged_types[fuzz_byte(f) % 4];
    PyObject *r = PyObject_Repr(o);
    Py_XDECREF(r);
    PyErr_Clear();
    PyObject_Free(o);
}

static void fuzz_step(Fuzz *f, PyObject *gc) {
    char text[16];
    unsigned n;
    switch (fuzz_byte(f) % 18) {
    case 0:
        fuzz_store(f, PyLong_FromLongLong((long long)(signed char)fuzz_byte(f) << (fuzz_byte(f) % 56)));
        break;
    case 1:
        fuzz_store(f, PyFloat_FromDouble((double)(signed char)fuzz_byte(f) / 8.0));
        break;
    case 2:
        n = fuzz_byte(f) % sizeof text;
        for (unsigned i = 0; i < n; i++)
            text[i] = (char)fuzz_byte(f);
        fuzz_store(f, PyUnicode_FromStringAndSize(text, n));
        break;
    case 3:
        n = fuzz_byte(f) % sizeof text;
        for (unsigned i = 0; i < n; i++)
            text[i] = (char)fuzz_byte(f);
        fuzz_store(f, PyBytes_FromStringAndSize(text, n));
        break;
    case 4:
        fuzz_store(f, fuzz_container(f, 0));
        break;
    case 5:
        fuzz_store(f, fuzz_container(f, 1));
        break;
    case 6: {
        PyObject *d = PyDict_New();
        if (d && PyDict_SetItem(d, fuzz_slot(f), fuzz_slot(f)) < 0)
            PyErr_Clear();
        fuzz_store(f, d);
        break;
    }
    case 7: {
        /* Any object joins a list, the list itself too, which makes a cycle. */
        PyObject *l = fuzz_slot(f);
        PyObject *item = fuzz_slot(f);
        if (PyList_Check(l) && PyList_Append(l, item) < 0)
            PyErr_Clear();
        break;
    }
    case 8:
        fuzz_store(f, PySequence_GetItem(fuzz_slot(f), (Py_ssize_t)(signed char)fuzz_byte(f)));
        break;
    case 9:
        fuzz_store(f, PyObject_Repr(fuzz_slot(f)));
        break;
    case 10:
        Py_CLEAR(f->slots[fuzz_byte(f) % FUZZ_SLOTS]);
        break;
    case 11:
        fuzz_store(f, Py_NewRef(fuzz_slot(f)));
        break;
    case 12:
        Py_XDECREF(PyObject_CallNoArgs(gc));
        PyErr_Clear();
        break;
    case 13:
        fuzz_forged(f);
        break;
    case 14:
        fuzz_store(f, PyNumber_Add(fuzz_slot(f), fuzz_slot(f)));
        break;
    case 15:
        fuzz_store(f, PyObject_CallFunctionObjArgs((PyObject *)&NodeType, fuzz_slot(f), NULL));
        break;
    case 16: {
        /* A node takes any object, another node or itself too, which makes a cycle. */
        PyObject *node = fuzz_slot(f);
        PyObject *value = fuzz_slot(f);
        if (Py_IS_TYPE(node, &NodeType) && PyObject_SetAttrString(node, "value", value) < 0)
            PyErr_Clear();
        break;
    }
    default:
        if (PyObject_RichCompareBool(fuzz_slot(f), fuzz_slot(f), (int)(fuzz_byte(f) % 6)) < 0)
            PyErr_Clear();
        break;
    }
}

static PyObject *fuzz(PyObject *module, PyObject *arg) {
    (void)module;
    char *data;
    Py_ssize_t size;
    if (PyBytes_AsStringAndSize(arg, &data, &size) < 0)
        return NULL;
    PyObject *gc_module = PyImport_ImportModule("gc");
    if (!gc_module)
        return NULL;
    PyObject *gc = PyObject_GetAttrString(gc_module, "collect");
    Py_DECREF(gc_module);
    if (!gc)
        return NULL;
    Fuzz f = {(const unsigned char *)data, (const unsigned char *)data + size, {0}};
    unsigned steps = 0;
    while (f.at < f.end && steps++ < 512)
        fuzz_step(&f, gc);
    for (int i = 0; i < FUZZ_SLOTS; i++)
        Py_CLEAR(f.slots[i]);
    Py_DECREF(gc);
    Py_RETURN_NONE;
}
