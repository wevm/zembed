/* The test extension's types: a static type with every kind of attribute and the number
   and sequence slots, and a heap type from a spec. */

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

static int add_types(PyObject *module) {
    if (PyType_Ready(&CounterType) < 0)
        return -1;
    if (PyModule_AddObjectRef(module, "Counter", (PyObject *)&CounterType) < 0)
        return -1;
    PyObject *point = PyType_FromSpec(&point_spec);
    if (!point)
        return -1;
    return PyModule_Add(module, "Point", point);
}
