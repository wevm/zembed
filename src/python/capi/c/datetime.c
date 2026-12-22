/* The datetime module's C API capsule, "datetime.datetime_CAPI", which CPython's _datetime
 * module exports and the guest's pure-Python datetime lacks. PyCapsule_Import builds it on
 * each import of its name (capsule.c): the types are the guest's classes, and each
 * constructor calls its class. The objects stay guest objects, so the PyDateTime_GET_*
 * macros, which read CPython's packed fields, read nothing meaningful.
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
