/* The C side of the protocol model of specs/python/001-c-api (MIT OR Apache-2.0), for the conformance test
 * in ../../conform_tests.blood. Each function takes one step of the model: C takes, copies or drops a
 * reference to one of two dicts, links a dict's mirror to another's, or calls Python. */
#define PY_SSIZE_T_CLEAN
#include <Python.h>

/* The mirror of each object while C holds a reference to it, and how many it holds. */
static PyObject *known[2];
static long held[2];
static long calls;

static PyObject *take(PyObject *module, PyObject *args) {
    int i;
    PyObject *o;
    (void)module;
    if (!PyArg_ParseTuple(args, "iO", &i, &o))
        return NULL;
    known[i] = Py_NewRef(o);
    held[i] += 1;
    Py_RETURN_NONE;
}

/* C copies a reference that a mirror or C itself holds, without the guest. */
static PyObject *copy(PyObject *module, PyObject *arg) {
    long i = PyLong_AsLong(arg);
    (void)module;
    Py_INCREF(known[i]);
    held[i] += 1;
    Py_RETURN_NONE;
}

static PyObject *drop(PyObject *module, PyObject *arg) {
    long i = PyLong_AsLong(arg);
    (void)module;
    held[i] -= 1;
    Py_DECREF(known[i]);
    Py_RETURN_NONE;
}

/* The mirror of a dict keeps each value that it lends, so a value read from `known[i]` stays with it
 * after the guest's dict lost the entry. */
static PyObject *link(PyObject *module, PyObject *args) {
    int i, j;
    (void)module;
    if (!PyArg_ParseTuple(args, "ii", &i, &j))
        return NULL;
    if (PyDict_SetItemString(known[i], "link", known[j]) < 0 || PyDict_GetItemString(known[i], "link") != known[j])
        return NULL;
    if (PyDict_DelItemString(known[i], "link") < 0)
        return NULL;
    Py_RETURN_NONE;
}

static PyObject *call(PyObject *module, PyObject *body) {
    (void)module;
    calls += 1;
    return PyObject_CallNoArgs(body);
}

static PyObject *count(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    return PyLong_FromLong(calls);
}

/* Drops every reference, for the next path of the model. */
static PyObject *reset(PyObject *module, PyObject *unused) {
    (void)module;
    (void)unused;
    for (int i = 0; i < 2; i++)
        for (; held[i] > 0; held[i]--)
            Py_DECREF(known[i]);
    Py_RETURN_NONE;
}

static PyMethodDef methods[] = {
    {"take", take, METH_VARARGS, NULL}, {"copy", copy, METH_O, NULL},
    {"drop", drop, METH_O, NULL},       {"link", link, METH_VARARGS, NULL},
    {"call", call, METH_O, NULL},       {"count", count, METH_NOARGS, NULL},
    {"reset", reset, METH_NOARGS, NULL}, {NULL, NULL, 0, NULL},
};

static struct PyModuleDef module_def = {
    PyModuleDef_HEAD_INIT, "_capi_model", "The steps of the C API's protocol model.", 0, methods,
    NULL, NULL, NULL, NULL,
};

PyMODINIT_FUNC PyInit__capi_model(void) {
    known[0] = known[1] = NULL;
    held[0] = held[1] = calls = 0;
    return PyModule_Create(&module_def);
}
