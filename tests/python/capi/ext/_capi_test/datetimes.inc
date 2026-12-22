/* The datetime classes as C reads them: CPython's struct sizes, the packed fields the
   PyDateTime_GET_* macros read, and a C subclass of datetime with a field of its own, as
   pandas' Timestamp is. */

typedef struct {
    PyDateTime_DateTime base;
    long long ticks;
    long long year;
} MomentObject;

static PyTypeObject MomentType;

/* Builds the instance through datetime's tp_new, then fills the C field from the packed
   fields, as Cython's tp_new does after its base's. */
static PyObject *moment_new(PyTypeObject *type, PyObject *args, PyObject *kwargs) {
    PyObject *self = PyDateTimeAPI->DateTimeType->tp_new(type, args, kwargs);
    if (!self)
        return NULL;
    ((MomentObject *)self)->ticks = PyDateTime_GET_YEAR(self) * 10000LL +
                                    PyDateTime_GET_MONTH(self) * 100 +
                                    PyDateTime_GET_DAY(self);
    ((MomentObject *)self)->year = PyDateTime_GET_YEAR(self);
    return self;
}

static PyObject *moment_ticks(PyObject *self, PyObject *unused) {
    (void)unused;
    return PyLong_FromLongLong(((MomentObject *)self)->ticks);
}

static PyMethodDef moment_methods[] = {
    {"ticks", moment_ticks, METH_NOARGS, NULL},
    {NULL, NULL, 0, NULL},
};

/* A member named like a slot of the guest's datetime, as pandas' _Timestamp has _year. */
static PyMemberDef moment_members[] = {
    {"_year", Py_T_LONGLONG, offsetof(MomentObject, year), Py_READONLY, NULL},
    {NULL, 0, 0, 0, NULL},
};

static PyTypeObject MomentType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "_capi_test.Moment",
    .tp_basicsize = sizeof(MomentObject),
    .tp_flags = Py_TPFLAGS_DEFAULT | Py_TPFLAGS_BASETYPE,
    .tp_methods = moment_methods,
    .tp_members = moment_members,
    /* CPython's datetime_alloc allocates only its own struct, so the C field needs this. */
    .tp_alloc = PyType_GenericAlloc,
    .tp_new = moment_new,
};

/* The Moment type, readied on first use so that other cases import no datetime. */
static PyObject *moment_type(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    PyDateTime_IMPORT;
    if (!PyDateTimeAPI)
        return NULL;
    if (!MomentType.tp_base) {
        MomentType.tp_base = PyDateTimeAPI->DateTimeType;
        if (PyType_Ready(&MomentType) < 0)
            return NULL;
    }
    return Py_NewRef((PyObject *)&MomentType);
}

/* Whether each class has the size of CPython's struct, as Cython checks at import. */
static PyObject *datetime_sizes(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    PyDateTime_IMPORT;
    if (!PyDateTimeAPI)
        return NULL;
    return Py_BuildValue(
        "(iiii)", PyDateTimeAPI->DateType->tp_basicsize == sizeof(PyDateTime_Date),
        PyDateTimeAPI->DateTimeType->tp_basicsize == sizeof(PyDateTime_DateTime),
        PyDateTimeAPI->TimeType->tp_basicsize == sizeof(PyDateTime_Time),
        PyDateTimeAPI->DeltaType->tp_basicsize == sizeof(PyDateTime_Delta));
}

/* The packed fields of a date, datetime, time or timedelta, through CPython's macros. */
static PyObject *datetime_fields(PyObject *module, PyObject *o) {
    (void)module;
    PyDateTime_IMPORT;
    if (!PyDateTimeAPI)
        return NULL;
    if (PyDateTime_Check(o)) {
        PyObject *tz = PyDateTime_DATE_GET_TZINFO(o);
        return Py_BuildValue("(siiiiiiiiO)", "datetime", PyDateTime_GET_YEAR(o),
                             PyDateTime_GET_MONTH(o), PyDateTime_GET_DAY(o),
                             PyDateTime_DATE_GET_HOUR(o), PyDateTime_DATE_GET_MINUTE(o),
                             PyDateTime_DATE_GET_SECOND(o), PyDateTime_DATE_GET_MICROSECOND(o),
                             PyDateTime_DATE_GET_FOLD(o), tz);
    }
    if (PyDate_Check(o))
        return Py_BuildValue("(siii)", "date", PyDateTime_GET_YEAR(o), PyDateTime_GET_MONTH(o),
                             PyDateTime_GET_DAY(o));
    if (PyTime_Check(o))
        return Py_BuildValue("(siiiiiO)", "time", PyDateTime_TIME_GET_HOUR(o),
                             PyDateTime_TIME_GET_MINUTE(o), PyDateTime_TIME_GET_SECOND(o),
                             PyDateTime_TIME_GET_MICROSECOND(o), PyDateTime_TIME_GET_FOLD(o),
                             PyDateTime_TIME_GET_TZINFO(o));
    if (PyDelta_Check(o))
        return Py_BuildValue("(siii)", "timedelta", PyDateTime_DELTA_GET_DAYS(o),
                             PyDateTime_DELTA_GET_SECONDS(o),
                             PyDateTime_DELTA_GET_MICROSECONDS(o));
    return PyErr_Format(PyExc_TypeError, "not a datetime value");
}

#define DATETIME_METHODS                              \
    {"moment_type", moment_type, METH_NOARGS, NULL},  \
    {"datetime_sizes", datetime_sizes, METH_NOARGS, NULL}, \
    {"datetime_fields", datetime_fields, METH_O, NULL},
