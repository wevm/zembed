/* The datetime module's C API capsule, "datetime.datetime_CAPI", which CPython's _datetime
 * module exports and the guest's pure-Python datetime lacks. PyCapsule_Import builds it on
 * each import of its name (capsule.c): the types are the guest's classes, and each
 * constructor calls its class. A mirror of a date, datetime, time or timedelta holds
 * CPython's packed fields, which datetime.zig reads from the guest object's slots, so the
 * PyDateTime_GET_* macros read the object's values.
 *
 * The struct is one per process, as an extension's statics are, and an import rebinds it
 * to the importing machine's classes. */
#include "Python.h"
#include "datetime.h"

static PyDateTime_CAPI api;

static PyObject *date_from_date(int year, int month, int day, PyTypeObject *type) {
    return PyObject_CallFunction((PyObject *)type, "iii", year, month, day);
}

static PyObject *datetime_with(PyTypeObject *type, PyObject *args, PyObject *tz, int fold) {
    PyObject *kwargs = Py_BuildValue("{sOsi}", "tzinfo", tz ? tz : Py_None, "fold", fold);
    PyObject *result = args && kwargs ? PyObject_Call((PyObject *)type, args, kwargs) : NULL;
    Py_XDECREF(args);
    Py_XDECREF(kwargs);
    return result;
}

static PyObject *datetime_from_fold(int year, int month, int day, int hour, int minute,
                                    int second, int usecond, PyObject *tz, int fold,
                                    PyTypeObject *type) {
    PyObject *args = Py_BuildValue("(iiiiiii)", year, month, day, hour, minute, second, usecond);
    return datetime_with(type, args, tz, fold);
}

static PyObject *datetime_from(int year, int month, int day, int hour, int minute, int second,
                               int usecond, PyObject *tz, PyTypeObject *type) {
    return datetime_from_fold(year, month, day, hour, minute, second, usecond, tz, 0, type);
}

static PyObject *time_from_fold(int hour, int minute, int second, int usecond, PyObject *tz,
                                int fold, PyTypeObject *type) {
    PyObject *args = Py_BuildValue("(iiii)", hour, minute, second, usecond);
    return datetime_with(type, args, tz, fold);
}

static PyObject *time_from(int hour, int minute, int second, int usecond, PyObject *tz,
                           PyTypeObject *type) {
    return time_from_fold(hour, minute, second, usecond, tz, 0, type);
}

static PyObject *delta_from(int days, int seconds, int useconds, int normalize,
                            PyTypeObject *type) {
    (void)normalize;
    return PyObject_CallFunction((PyObject *)type, "iii", days, seconds, useconds);
}

static PyObject *timezone_from(PyObject *offset, PyObject *name) {
    PyObject *module = PyImport_ImportModule("datetime");
    if (!module)
        return NULL;
    PyObject *timezone = PyObject_GetAttrString(module, "timezone");
    Py_DECREF(module);
    if (!timezone)
        return NULL;
    PyObject *result = name ? PyObject_CallFunctionObjArgs(timezone, offset, name, NULL)
                            : PyObject_CallOneArg(timezone, offset);
    Py_DECREF(timezone);
    return result;
}

static PyObject *datetime_from_timestamp(PyObject *cls, PyObject *args, PyObject *kwargs) {
    PyObject *method = PyObject_GetAttrString(cls, "fromtimestamp");
    if (!method)
        return NULL;
    PyObject *result = PyObject_Call(method, args, kwargs);
    Py_DECREF(method);
    return result;
}

static PyObject *date_from_timestamp(PyObject *cls, PyObject *args) {
    return datetime_from_timestamp(cls, args, NULL);
}

/* Returns the class `name` of `module` as a type, keeping the reference: class mirrors live
   as long as their machine. */
static PyTypeObject *type_of(PyObject *module, const char *name) {
    return (PyTypeObject *)PyObject_GetAttrString(module, name);
}

/* Binds the capsule's struct to the running machine's datetime classes, or returns NULL with
   an exception set. */
PyDateTime_CAPI *zembed_datetime_capi(void) {
    PyObject *module = PyImport_ImportModule("datetime");
    if (!module)
        return NULL;
    PyDateTime_CAPI bound = {
        .DateType = type_of(module, "date"),
        .DateTimeType = type_of(module, "datetime"),
        .TimeType = type_of(module, "time"),
        .DeltaType = type_of(module, "timedelta"),
        .TZInfoType = type_of(module, "tzinfo"),
        .Date_FromDate = date_from_date,
        .DateTime_FromDateAndTime = datetime_from,
        .Time_FromTime = time_from,
        .Delta_FromDelta = delta_from,
        .TimeZone_FromTimeZone = timezone_from,
        .DateTime_FromTimestamp = datetime_from_timestamp,
        .Date_FromTimestamp = date_from_timestamp,
        .DateTime_FromDateAndTimeAndFold = datetime_from_fold,
        .Time_FromTimeAndFold = time_from_fold,
    };
    PyObject *timezone = PyObject_GetAttrString(module, "timezone");
    bound.TimeZone_UTC = timezone ? PyObject_GetAttrString(timezone, "utc") : NULL;
    Py_XDECREF(timezone);
    Py_DECREF(module);
    if (!bound.DateType || !bound.DateTimeType || !bound.TimeType || !bound.DeltaType ||
        !bound.TZInfoType || !bound.TimeZone_UTC)
        return NULL;
    api = bound;
    return &api;
}

/* The size of CPython's struct for `kind`: 0 date, 1 datetime, 2 time, 3 timedelta. */
Py_ssize_t zembed_datetime_size(int kind) {
    switch (kind) {
    case 0:
        return sizeof(PyDateTime_Date);
    case 1:
        return sizeof(PyDateTime_DateTime);
    case 2:
        return sizeof(PyDateTime_Time);
    default:
        return sizeof(PyDateTime_Delta);
    }
}

/* Writes the values of `kind` into the object's CPython struct, as CPython's constructors
   pack them. The values come in the order datetime.zig lists the slots, and the struct
   takes the reference to `tz`. */
void zembed_datetime_pack(PyObject *o, int kind, const long long *v, PyObject *tz) {
    if (kind == 3) {
        PyDateTime_Delta *d = (PyDateTime_Delta *)o;
        d->hashcode = -1;
        d->days = (int)v[0];
        d->seconds = (int)v[1];
        d->microseconds = (int)v[2];
        return;
    }
    if (kind == 2) {
        PyDateTime_Time *t = (PyDateTime_Time *)o;
        t->hashcode = -1;
        t->data[0] = (unsigned char)v[0];
        t->data[1] = (unsigned char)v[1];
        t->data[2] = (unsigned char)v[2];
        t->data[3] = (unsigned char)(v[3] >> 16);
        t->data[4] = (unsigned char)(v[3] >> 8);
        t->data[5] = (unsigned char)v[3];
        t->fold = (unsigned char)v[4];
        t->hastzinfo = tz != NULL;
        t->tzinfo = tz;
        return;
    }
    PyDateTime_DateTime *d = (PyDateTime_DateTime *)o;
    d->hashcode = -1;
    d->data[0] = (unsigned char)(v[0] >> 8);
    d->data[1] = (unsigned char)v[0];
    d->data[2] = (unsigned char)v[1];
    d->data[3] = (unsigned char)v[2];
    d->hastzinfo = 0;
    if (kind == 0)
        return;
    d->data[4] = (unsigned char)v[3];
    d->data[5] = (unsigned char)v[4];
    d->data[6] = (unsigned char)v[5];
    d->data[7] = (unsigned char)(v[6] >> 16);
    d->data[8] = (unsigned char)(v[6] >> 8);
    d->data[9] = (unsigned char)v[6];
    d->fold = (unsigned char)v[7];
    d->hastzinfo = tz != NULL;
    d->tzinfo = tz;
}

/* The tzinfo reference the struct of `kind` holds, or NULL. */
PyObject *zembed_datetime_tzinfo(PyObject *o, int kind) {
    if (kind == 1 && ((PyDateTime_DateTime *)o)->hastzinfo)
        return ((PyDateTime_DateTime *)o)->tzinfo;
    if (kind == 2 && ((PyDateTime_Time *)o)->hastzinfo)
        return ((PyDateTime_Time *)o)->tzinfo;
    return NULL;
}
