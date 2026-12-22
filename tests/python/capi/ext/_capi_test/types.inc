/* The test extension's types: a static type with every kind of attribute and the number
   and sequence slots, a heap type from a spec, and a node that a collector traverses. */

typedef struct {
    PyObject_HEAD
    long count;
    long step;
    PyObject *label;
} CounterObject;

static PyTypeObject CounterType;

static PyObject *counter_new(PyTypeObject *type, PyObject *args, PyObject *kwargs) {
    static char *keywords[] = {"count", "step", "label", NULL};
    long count = 0, step = 1;
    PyObject *label = NULL;
    if (!PyArg_ParseTupleAndKeywords(args, kwargs, "|llO:Counter", keywords, &count, &step, &label))
        return NULL;
    CounterObject *self = (CounterObject *)type->tp_alloc(type, 0);
    if (!self)
        return NULL;
    self->count = count;
    self->step = step;
    self->label = label ? Py_NewRef(label) : PyUnicode_FromString("unnamed");
    return (PyObject *)self;
}

static void counter_dealloc(PyObject *op) {
    CounterObject *self = (CounterObject *)op;
    Py_XDECREF(self->label);
    Py_TYPE(op)->tp_free(op);
}

static PyObject *counter_repr(PyObject *op) {
    CounterObject *self = (CounterObject *)op;
    return PyUnicode_FromFormat("Counter(%ld, step=%ld, label=%R)", self->count, self->step, self->label);
}

static PyObject *counter_incr(PyObject *op, PyObject *args, PyObject *kwargs) {
    static char *keywords[] = {"times", NULL};
    long times = 1;
    if (!PyArg_ParseTupleAndKeywords(args, kwargs, "|l:incr", keywords, &times))
        return NULL;
    CounterObject *self = (CounterObject *)op;
    self->count += self->step * times;
    return PyLong_FromLong(self->count);
}

static PyObject *counter_reset(PyObject *op, PyObject *unused) {
    (void)unused;
    ((CounterObject *)op)->count = 0;
    Py_RETURN_NONE;
}

static PyObject *counter_from_pair(PyObject *cls, PyObject *args) {
    long count, step;
    if (!PyArg_ParseTuple(args, "(ll)", &count, &step))
        return NULL;
    return PyObject_CallFunction(cls, "ll", count, step);
}

static PyMethodDef counter_methods[] = {
    {"incr", (PyCFunction)(void (*)(void))counter_incr, METH_VARARGS | METH_KEYWORDS, "Add step times."},
    {"reset", counter_reset, METH_NOARGS, NULL},
    {"from_pair", counter_from_pair, METH_VARARGS | METH_CLASS, NULL},
    {NULL, NULL, 0, NULL},
};

static PyMemberDef counter_members[] = {
    {"count", Py_T_LONG, offsetof(CounterObject, count), Py_READONLY, "The current count."},
    {"step", Py_T_LONG, offsetof(CounterObject, step), 0, NULL},
    {"label", Py_T_OBJECT_EX, offsetof(CounterObject, label), 0, NULL},
    {NULL, 0, 0, 0, NULL},
};

static PyObject *counter_get_doubled(PyObject *op, void *closure) {
    (void)closure;
    return PyLong_FromLong(((CounterObject *)op)->count * 2);
}

static int counter_set_doubled(PyObject *op, PyObject *value, void *closure) {
    (void)closure;
    if (!value) {
        PyErr_SetString(PyExc_AttributeError, "cannot delete doubled");
        return -1;
    }
    long v = PyLong_AsLong(value);
    if (v == -1 && PyErr_Occurred())
        return -1;
    ((CounterObject *)op)->count = v / 2;
    return 0;
}

static PyGetSetDef counter_getset[] = {
    {"doubled", counter_get_doubled, counter_set_doubled, "Twice the count.", NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyObject *counter_add(PyObject *a, PyObject *b) {
    if (!PyObject_TypeCheck(a, &CounterType) || !PyLong_Check(b))
        Py_RETURN_NOTIMPLEMENTED;
    CounterObject *self = (CounterObject *)a;
    long more = PyLong_AsLong(b);
    if (more == -1 && PyErr_Occurred())
        return NULL;
    return PyObject_CallFunction((PyObject *)&CounterType, "llO", self->count + more, self->step, self->label);
}

static int counter_bool(PyObject *op) {
    return ((CounterObject *)op)->count != 0;
}

static PyObject *counter_int(PyObject *op) {
    return PyLong_FromLong(((CounterObject *)op)->count);
}

static PyNumberMethods counter_as_number = {
    .nb_add = counter_add,
    .nb_bool = counter_bool,
    .nb_int = counter_int,
};

static Py_ssize_t counter_length(PyObject *op) {
    long count = ((CounterObject *)op)->count;
    return count < 0 ? 0 : count;
}

static PyObject *counter_item(PyObject *op, Py_ssize_t i) {
    CounterObject *self = (CounterObject *)op;
    if (i < 0 || i >= self->count) {
        PyErr_SetString(PyExc_IndexError, "Counter index out of range");
        return NULL;
    }
    return PyLong_FromSsize_t(i * self->step);
}

static int counter_contains(PyObject *op, PyObject *value) {
    CounterObject *self = (CounterObject *)op;
    long v = PyLong_AsLong(value);
    if (v == -1 && PyErr_Occurred())
        return -1;
    return self->step != 0 && v % self->step == 0 && v >= 0 && v < self->count * self->step;
}

static PySequenceMethods counter_as_sequence = {
    .sq_length = counter_length,
    .sq_item = counter_item,
    .sq_contains = counter_contains,
};

static PyTypeObject CounterType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Counter",
    .tp_basicsize = sizeof(CounterObject),
    .tp_dealloc = counter_dealloc,
    .tp_repr = counter_repr,
    .tp_as_number = &counter_as_number,
    .tp_as_sequence = &counter_as_sequence,
    .tp_flags = Py_TPFLAGS_DEFAULT | Py_TPFLAGS_BASETYPE,
    .tp_doc = "A counter with a step.",
    .tp_methods = counter_methods,
    .tp_members = counter_members,
    .tp_getset = counter_getset,
    .tp_new = counter_new,
};

/* A heap type from a spec. */

typedef struct {
    PyObject_HEAD
    double x;
    double y;
} PointObject;

static int point_init(PyObject *op, PyObject *args, PyObject *kwargs) {
    static char *keywords[] = {"x", "y", NULL};
    PointObject *self = (PointObject *)op;
    self->x = 0;
    self->y = 0;
    return PyArg_ParseTupleAndKeywords(args, kwargs, "|dd:Point", keywords, &self->x, &self->y) ? 0 : -1;
}

static void point_dealloc(PyObject *op) {
    PyTypeObject *type = Py_TYPE(op);
    type->tp_free(op);
    Py_DECREF(type);
}

static PyObject *point_repr(PyObject *op) {
    PointObject *self = (PointObject *)op;
    char buf[96];
    PyOS_snprintf(buf, sizeof buf, "Point(%g, %g)", self->x, self->y);
    return PyUnicode_FromString(buf);
}

static PyObject *point_norm2(PyObject *op, PyObject *unused) {
    (void)unused;
    PointObject *self = (PointObject *)op;
    return PyFloat_FromDouble(self->x * self->x + self->y * self->y);
}

static PyObject *point_richcompare(PyObject *a, PyObject *b, int op) {
    if ((op != Py_EQ && op != Py_NE) || Py_TYPE(b) != Py_TYPE(a))
        Py_RETURN_NOTIMPLEMENTED;
    PointObject *p = (PointObject *)a;
    PointObject *q = (PointObject *)b;
    int equal = p->x == q->x && p->y == q->y;
    return PyBool_FromLong(op == Py_EQ ? equal : !equal);
}

static PyMethodDef point_methods[] = {
    {"norm2", point_norm2, METH_NOARGS, NULL},
    {NULL, NULL, 0, NULL},
};

static PyMemberDef point_members[] = {
    {"x", Py_T_DOUBLE, offsetof(PointObject, x), 0, NULL},
    {"y", Py_T_DOUBLE, offsetof(PointObject, y), 0, NULL},
    {NULL, 0, 0, 0, NULL},
};

static PyType_Slot point_slots[] = {
    {Py_tp_new, PyType_GenericNew},
    {Py_tp_init, point_init},
    {Py_tp_dealloc, point_dealloc},
    {Py_tp_repr, point_repr},
    {Py_tp_richcompare, point_richcompare},
    {Py_tp_methods, point_methods},
    {Py_tp_members, point_members},
    {Py_tp_doc, "A point in the plane."},
    {0, NULL},
};

static PyType_Spec point_spec = {
    "_capi_test.Point", sizeof(PointObject), 0, Py_TPFLAGS_DEFAULT, point_slots,
};

/* A static type whose instances keep a dict, read through PyObject_GenericGetDict as a
   getset, as numpy's dispatcher type does. */
typedef struct {
    PyObject_HEAD
    PyObject *dict;
} AttrsObject;

static void attrs_dealloc(PyObject *op) {
    Py_XDECREF(((AttrsObject *)op)->dict);
    Py_TYPE(op)->tp_free(op);
}

static PyGetSetDef attrs_getset[] = {
    {"__dict__", PyObject_GenericGetDict, NULL, NULL, NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyTypeObject AttrsType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Attrs",
    .tp_basicsize = sizeof(AttrsObject),
    .tp_dealloc = attrs_dealloc,
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_getset = attrs_getset,
    .tp_dictoffset = offsetof(AttrsObject, dict),
    .tp_new = PyType_GenericNew,
};

/* A static type that Python calls through PyVectorcall_Call, its tp_call, which reads the
   function each instance stores, as numpy's dispatcher type does. */
typedef struct {
    PyObject_HEAD
    vectorcallfunc vectorcall;
} CallerObject;

static PyObject *caller_vectorcall(PyObject *op, PyObject *const *args, size_t nargsf,
                                   PyObject *kwnames) {
    (void)op;
    Py_ssize_t n = PyVectorcall_NARGS(nargsf);
    Py_ssize_t nk = kwnames ? PyTuple_GET_SIZE(kwnames) : 0;
    PyObject *values = PyTuple_New(n + nk);
    if (!values)
        return NULL;
    for (Py_ssize_t i = 0; i < n + nk; i++)
        PyTuple_SET_ITEM(values, i, Py_NewRef(args[i]));
    return Py_BuildValue("(nOO)", n, kwnames ? kwnames : Py_None, values);
}

static PyObject *caller_new(PyTypeObject *type, PyObject *args, PyObject *kwargs) {
    (void)args;
    (void)kwargs;
    CallerObject *self = (CallerObject *)type->tp_alloc(type, 0);
    if (self)
        self->vectorcall = caller_vectorcall;
    return (PyObject *)self;
}

static PyTypeObject CallerType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Caller",
    .tp_basicsize = sizeof(CallerObject),
    .tp_flags = Py_TPFLAGS_DEFAULT | Py_TPFLAGS_HAVE_VECTORCALL,
    .tp_call = PyVectorcall_Call,
    .tp_vectorcall_offset = offsetof(CallerObject, vectorcall),
    .tp_new = caller_new,
};

/* A static metatype with a getset, the metatype of a static type and through it of the
   type's subclass, as numpy's `_DTypeMeta` is of its DType classes. */
static PyObject *meta_tag(PyObject *self, void *closure) {
    (void)closure;
    return PyUnicode_FromFormat("tag of %s", ((PyTypeObject *)self)->tp_name);
}

static PyGetSetDef meta_getset[] = {
    {"tag", meta_tag, NULL, NULL, NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyTypeObject MetaType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Meta",
    .tp_basicsize = sizeof(PyHeapTypeObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_getset = meta_getset,
};

static PyTypeObject TaggedType = {
    PyVarObject_HEAD_INIT(&MetaType, 0)
    .tp_name = "_capi_test.Tagged",
    .tp_basicsize = sizeof(PyObject),
    .tp_flags = Py_TPFLAGS_DEFAULT | Py_TPFLAGS_BASETYPE,
};

static PyTypeObject SubTaggedType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.SubTagged",
    .tp_basicsize = sizeof(PyObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
};

/* A static type whose tp_iter returns PySeqIter_New(self), as numpy's arrays do. */
static PyObject *squares_item(PyObject *op, Py_ssize_t i) {
    (void)op;
    if (i >= 3) {
        PyErr_SetString(PyExc_IndexError, "Squares index out of range");
        return NULL;
    }
    return PyLong_FromSsize_t(i * i);
}

static PySequenceMethods squares_as_sequence = {
    .sq_item = squares_item,
};

static PyTypeObject SquaresType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Squares",
    .tp_basicsize = sizeof(PyObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_as_sequence = &squares_as_sequence,
    .tp_iter = PySeqIter_New,
    .tp_new = PyType_GenericNew,
};

/* An iterator whose tp_iternext ends with NULL and no exception, as numpy's flat iterators
   and Cython generators end. */
typedef struct {
    PyObject_HEAD
    long left;
} CountdownObject;

static PyObject *countdown_new(PyTypeObject *type, PyObject *args, PyObject *kwds) {
    (void)kwds;
    long left = 0;
    if (!PyArg_ParseTuple(args, "l:Countdown", &left))
        return NULL;
    CountdownObject *self = (CountdownObject *)type->tp_alloc(type, 0);
    if (self)
        self->left = left;
    return (PyObject *)self;
}

static PyObject *countdown_next(PyObject *op) {
    CountdownObject *self = (CountdownObject *)op;
    if (self->left <= 0)
        return NULL;
    return PyLong_FromLong(self->left--);
}

static PyTypeObject CountdownType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Countdown",
    .tp_basicsize = sizeof(CountdownObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_iter = PyObject_SelfIter,
    .tp_iternext = countdown_next,
    .tp_new = countdown_new,
};

/* A C instance that owns a large buffer, as an ndarray owns its data, freed with it. */
typedef struct {
    PyObject_HEAD
    char *data;
    Py_ssize_t size;
} BlobObject;

static PyObject *blob_new(PyTypeObject *type, PyObject *args, PyObject *kwds) {
    (void)kwds;
    Py_ssize_t size = 0;
    if (!PyArg_ParseTuple(args, "n:Blob", &size))
        return NULL;
    BlobObject *self = (BlobObject *)type->tp_alloc(type, 0);
    if (!self)
        return NULL;
    self->data = PyMem_Malloc((size_t)size);
    if (!self->data) {
        Py_DECREF(self);
        return PyErr_NoMemory();
    }
    memset(self->data, 1, (size_t)size);
    self->size = size;
    return (PyObject *)self;
}

static void blob_dealloc(PyObject *op) {
    PyMem_Free(((BlobObject *)op)->data);
    Py_TYPE(op)->tp_free(op);
}

static Py_ssize_t blob_length(PyObject *op) {
    return ((BlobObject *)op)->size;
}

static PySequenceMethods blob_as_sequence = {
    .sq_length = blob_length,
};

static PyTypeObject BlobType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Blob",
    .tp_basicsize = sizeof(BlobObject),
    .tp_dealloc = blob_dealloc,
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_as_sequence = &blob_as_sequence,
    .tp_new = blob_new,
};

/* A type that keeps dead instances in a freelist for its next tp_new, as Cython's
   @cython.freelist types do. A pooled instance has a count of zero. */
typedef struct {
    PyObject_HEAD
    long value;
} PooledObject;

static PyTypeObject PooledType;
static PyObject *pooled_free[16];
static int pooled_count = 0;

static PyObject *pooled_new(PyTypeObject *type, PyObject *args, PyObject *kwds) {
    (void)kwds;
    long value = 0;
    if (!PyArg_ParseTuple(args, "l:Pooled", &value))
        return NULL;
    PyObject *o;
    if (type == &PooledType && pooled_count > 0) {
        o = pooled_free[--pooled_count];
        memset(o, 0, sizeof(PooledObject));
        (void)PyObject_INIT(o, type);
        PyObject_GC_Track(o);
    } else {
        o = type->tp_alloc(type, 0);
        if (!o)
            return NULL;
    }
    ((PooledObject *)o)->value = value;
    return o;
}

static int pooled_traverse(PyObject *op, visitproc visit, void *arg) {
    (void)op;
    (void)visit;
    (void)arg;
    return 0;
}

static void pooled_dealloc(PyObject *op) {
    PyObject_GC_UnTrack(op);
    if (Py_TYPE(op) == &PooledType && pooled_count < 16)
        pooled_free[pooled_count++] = op;
    else
        Py_TYPE(op)->tp_free(op);
}

static PyMemberDef pooled_members[] = {
    {"value", Py_T_LONG, offsetof(PooledObject, value), Py_READONLY, NULL},
    {NULL, 0, 0, 0, NULL},
};

static PyTypeObject PooledType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Pooled",
    .tp_basicsize = sizeof(PooledObject),
    .tp_dealloc = pooled_dealloc,
    .tp_flags = Py_TPFLAGS_DEFAULT | Py_TPFLAGS_HAVE_GC,
    .tp_traverse = pooled_traverse,
    .tp_members = pooled_members,
    .tp_new = pooled_new,
};

/* A static type with only mapping slots, as numpy's dtype, which C reads as no sequence. */
static Py_ssize_t table_length(PyObject *op) {
    (void)op;
    return 0;
}

static PyObject *table_subscript(PyObject *op, PyObject *key) {
    (void)op;
    return Py_NewRef(key);
}

static PyMappingMethods table_as_mapping = {
    .mp_length = table_length,
    .mp_subscript = table_subscript,
};

static PyTypeObject TableType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Table",
    .tp_basicsize = sizeof(PyObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_as_mapping = &table_as_mapping,
    .tp_new = PyType_GenericNew,
};

/* A static base with no fields and its own tp_new, as pandas' BaseMultiIndexCodesEngine. */
static PyTypeObject PlainType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Plain",
    .tp_basicsize = sizeof(PyObject),
    .tp_flags = Py_TPFLAGS_DEFAULT | Py_TPFLAGS_BASETYPE,
    .tp_new = PyType_GenericNew,
};

/* Whether C reads `arg` as a sequence and as a mapping. */
static PyObject *protocols(PyObject *module, PyObject *arg) {
    (void)module;
    return Py_BuildValue("(ii)", PySequence_Check(arg), PyMapping_Check(arg));
}

/* A static subclass of float whose tp_new calls float's, as numpy's float64 does. */
static PyObject *celsius_new(PyTypeObject *type, PyObject *args, PyObject *kwds) {
    return PyFloat_Type.tp_new(type, args, kwds);
}

static PyObject *celsius_kelvin(PyObject *self, PyObject *unused) {
    (void)unused;
    return PyFloat_FromDouble(PyFloat_AS_DOUBLE(self) + 273.15);
}

static PyMethodDef celsius_methods[] = {
    {"kelvin", celsius_kelvin, METH_NOARGS, NULL},
    {NULL, NULL, 0, NULL},
};

static PyTypeObject CelsiusType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Celsius",
    .tp_basicsize = sizeof(PyFloatObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_methods = celsius_methods,
    .tp_new = celsius_new,
};

/* A static subclass of str with a C field, whose tp_new calls str's, as numpy's str_ does. */
typedef struct {
    PyUnicodeObject base;
    long tag;
} LabelObject;

static PyObject *label_new(PyTypeObject *type, PyObject *args, PyObject *kwds) {
    PyObject *self = PyUnicode_Type.tp_new(type, args, kwds);
    if (self)
        ((LabelObject *)self)->tag = 7;
    return self;
}

static PyObject *label_tag(PyObject *self, PyObject *unused) {
    (void)unused;
    return PyLong_FromLong(((LabelObject *)self)->tag);
}

static PyMethodDef label_methods[] = {
    {"tag", label_tag, METH_NOARGS, NULL},
    {NULL, NULL, 0, NULL},
};

static PyTypeObject LabelType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Label",
    .tp_basicsize = sizeof(LabelObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_methods = label_methods,
    .tp_new = label_new,
};

/* A 2 by 3 grid of int that exports its cells through the buffer protocol, with shape,
   strides and format, and counts the exports it has not released. A transposed grid
   exports the same cells with swapped strides, and a frozen one exports them read-only. */
typedef struct {
    PyObject_HEAD
    int cells[6];
    Py_ssize_t shape[2];
    Py_ssize_t strides[2];
    int exports;
    int frozen;
} GridObject;

static PyObject *grid_new(PyTypeObject *type, PyObject *args, PyObject *kwargs) {
    static char *keywords[] = {"transposed", "frozen", NULL};
    int transposed = 0, frozen = 0;
    if (!PyArg_ParseTupleAndKeywords(args, kwargs, "|pp:Grid", keywords, &transposed, &frozen))
        return NULL;
    GridObject *self = (GridObject *)type->tp_alloc(type, 0);
    if (!self)
        return NULL;
    for (int i = 0; i < 6; i++)
        self->cells[i] = i * 10;
    self->shape[0] = transposed ? 3 : 2;
    self->shape[1] = transposed ? 2 : 3;
    self->strides[0] = transposed ? sizeof(int) : 3 * sizeof(int);
    self->strides[1] = transposed ? 3 * sizeof(int) : sizeof(int);
    self->frozen = frozen;
    return (PyObject *)self;
}

static int grid_getbuffer(PyObject *op, Py_buffer *view, int flags) {
    GridObject *self = (GridObject *)op;
    if ((flags & PyBUF_WRITABLE) == PyBUF_WRITABLE && self->frozen) {
        PyErr_SetString(PyExc_BufferError, "Grid is frozen");
        return -1;
    }
    view->buf = self->cells;
    view->obj = Py_NewRef(op);
    view->len = sizeof(self->cells);
    view->itemsize = sizeof(int);
    view->readonly = self->frozen;
    view->ndim = 2;
    view->format = (flags & PyBUF_FORMAT) ? "i" : NULL;
    view->shape = self->shape;
    view->strides = self->strides;
    view->suboffsets = NULL;
    view->internal = NULL;
    self->exports++;
    return 0;
}

static void grid_releasebuffer(PyObject *op, Py_buffer *view) {
    (void)view;
    ((GridObject *)op)->exports--;
}

static PyBufferProcs grid_as_buffer = {
    .bf_getbuffer = grid_getbuffer,
    .bf_releasebuffer = grid_releasebuffer,
};

static PyObject *grid_get(PyObject *op, PyObject *arg) {
    Py_ssize_t i = PyLong_AsSsize_t(arg);
    if (i == -1 && PyErr_Occurred())
        return NULL;
    if (i < 0 || i >= 6) {
        PyErr_SetString(PyExc_IndexError, "Grid index out of range");
        return NULL;
    }
    return PyLong_FromLong(((GridObject *)op)->cells[i]);
}

static PyMethodDef grid_methods[] = {
    {"get", grid_get, METH_O, NULL},
    {NULL, NULL, 0, NULL},
};

static PyMemberDef grid_members[] = {
    {"exports", Py_T_INT, offsetof(GridObject, exports), Py_READONLY, NULL},
    {NULL, 0, 0, 0, NULL},
};

static PyTypeObject GridType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Grid",
    .tp_basicsize = sizeof(GridObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_as_buffer = &grid_as_buffer,
    .tp_methods = grid_methods,
    .tp_members = grid_members,
    .tp_new = grid_new,
};

/* A type whose tp_init calls its argument 80 times, so the C calls of one type call fill the
   bridge's table of results that wait for a rerun. */
typedef struct {
    PyObject_HEAD
    int primed;
} PrimedObject;

static int primed_init(PyObject *op, PyObject *args, PyObject *kwargs) {
    PyObject *hook;
    if (!PyArg_ParseTuple(args, "O:Primed", &hook))
        return -1;
    for (int i = 0; i < 80; i++) {
        PyObject *r = PyObject_CallNoArgs(hook);
        if (!r)
            return -1;
        Py_DECREF(r);
    }
    ((PrimedObject *)op)->primed++;
    return 0;
}

static PyMemberDef primed_members[] = {
    {"primed", Py_T_INT, offsetof(PrimedObject, primed), Py_READONLY, NULL},
    {NULL, 0, 0, 0, NULL},
};

static PyTypeObject PrimedType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Primed",
    .tp_basicsize = sizeof(PrimedObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_init = primed_init,
    .tp_members = primed_members,
    .tp_new = PyType_GenericNew,
};

/* A descriptor that reports whether `tp_descr_get` saw an instance or NULL, as a function
   bound or unbound does. */
static PyObject *described_get(PyObject *self, PyObject *obj, PyObject *type) {
    (void)self;
    if (obj == NULL)
        return Py_BuildValue("(sO)", "class", type ? type : Py_None);
    return Py_BuildValue("(sO)", "instance", obj);
}

static PyTypeObject DescribedType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Described",
    .tp_basicsize = sizeof(PyObject),
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_descr_get = described_get,
    .tp_new = PyType_GenericNew,
};

/* A node that holds one object, with `tp_traverse` and `tp_clear`, so nodes that hold
   each other form a cycle that only a collector frees. It accepts weak references. */

typedef struct {
    PyObject_HEAD
    PyObject *value;
    PyObject *weakrefs;
} NodeObject;

static PyObject *node_new(PyTypeObject *type, PyObject *args, PyObject *kwargs) {
    static char *keywords[] = {"value", NULL};
    PyObject *value = Py_None;
    if (!PyArg_ParseTupleAndKeywords(args, kwargs, "|O:Node", keywords, &value))
        return NULL;
    NodeObject *self = (NodeObject *)type->tp_alloc(type, 0);
    if (!self)
        return NULL;
    self->value = Py_NewRef(value);
    return (PyObject *)self;
}

static int node_traverse(PyObject *op, visitproc visit, void *arg) {
    Py_VISIT(((NodeObject *)op)->value);
    return 0;
}

static int node_clear(PyObject *op) {
    Py_CLEAR(((NodeObject *)op)->value);
    return 0;
}

static void node_dealloc(PyObject *op) {
    PyObject_GC_UnTrack(op);
    if (((NodeObject *)op)->weakrefs)
        PyObject_ClearWeakRefs(op);
    node_clear(op);
    Py_TYPE(op)->tp_free(op);
}

static PyMemberDef node_members[] = {
    {"value", Py_T_OBJECT_EX, offsetof(NodeObject, value), 0, NULL},
    {NULL, 0, 0, 0, NULL},
};

static PyTypeObject NodeType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Node",
    .tp_basicsize = sizeof(NodeObject),
    .tp_dealloc = node_dealloc,
    .tp_flags = Py_TPFLAGS_DEFAULT | Py_TPFLAGS_HAVE_GC,
    .tp_doc = "A node that holds one object.",
    .tp_traverse = node_traverse,
    .tp_clear = node_clear,
    .tp_weaklistoffset = offsetof(NodeObject, weakrefs),
    .tp_members = node_members,
    .tp_new = node_new,
};

static PyMethodDef type_functions[] = {
    {"protocols", protocols, METH_O, NULL},
    {NULL, NULL, 0, NULL},
};

static int add_types(PyObject *module) {
    if (PyType_Ready(&DescribedType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Described", (PyObject *)&DescribedType) < 0)
        return -1;
    if (PyType_Ready(&PrimedType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Primed", (PyObject *)&PrimedType) < 0)
        return -1;
    if (PyType_Ready(&GridType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Grid", (PyObject *)&GridType) < 0)
        return -1;
    CelsiusType.tp_base = &PyFloat_Type;
    if (PyType_Ready(&CelsiusType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Celsius", (PyObject *)&CelsiusType) < 0)
        return -1;
    LabelType.tp_base = &PyUnicode_Type;
    if (PyType_Ready(&LabelType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Label", (PyObject *)&LabelType) < 0)
        return -1;
    if (PyType_Ready(&NodeType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Node", (PyObject *)&NodeType) < 0)
        return -1;
    if (PyType_Ready(&SquaresType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Squares", (PyObject *)&SquaresType) < 0)
        return -1;
    if (PyType_Ready(&CountdownType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Countdown", (PyObject *)&CountdownType) < 0)
        return -1;
    if (PyType_Ready(&BlobType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Blob", (PyObject *)&BlobType) < 0)
        return -1;
    if (PyType_Ready(&PooledType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Pooled", (PyObject *)&PooledType) < 0)
        return -1;
    if (PyType_Ready(&TableType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Table", (PyObject *)&TableType) < 0)
        return -1;
    if (PyType_Ready(&PlainType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Plain", (PyObject *)&PlainType) < 0)
        return -1;
    if (PyModule_AddFunctions(module, type_functions) < 0)
        return -1;
    MetaType.tp_base = &PyType_Type;
    SubTaggedType.tp_base = &TaggedType;
    if (PyType_Ready(&MetaType) < 0 || PyType_Ready(&TaggedType) < 0 ||
        PyType_Ready(&SubTaggedType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Meta", (PyObject *)&MetaType) < 0 ||
        PyModule_AddObjectRef(module, "Tagged", (PyObject *)&TaggedType) < 0 ||
        PyModule_AddObjectRef(module, "SubTagged", (PyObject *)&SubTaggedType) < 0)
        return -1;
    if (PyType_Ready(&CallerType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Caller", (PyObject *)&CallerType) < 0)
        return -1;
    if (PyType_Ready(&AttrsType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Attrs", (PyObject *)&AttrsType) < 0)
        return -1;
    if (PyType_Ready(&CounterType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Counter", (PyObject *)&CounterType) < 0)
        return -1;
    PyObject *point = PyType_FromSpec(&point_spec);
    if (!point)
        return -1;
    return PyModule_Add(module, "Point", point);
}
