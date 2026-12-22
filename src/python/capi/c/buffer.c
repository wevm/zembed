/* Buffers that C types export. A C type with `bf_getbuffer` gets `__buffer__`, which the
   guest's memoryview, bytes, struct and file writes call. It returns a memoryview over a
   buffer object that holds the exporter's Py_buffer. The memoryview reads and writes the
   exporter's memory through that object as C-contiguous bytes, with the export's format,
   item size, shape and read-only flag. `__release_buffer__`, or the buffer object's death,
   releases the export through `bf_releasebuffer`. */
#include "Python.h"
#include <string.h>

typedef struct {
    PyObject_HEAD
    Py_buffer view;
    int held;
} Buffer;

static void buffer_release(Buffer *b) {
    if (!b->held)
        return;
    b->held = 0;
    PyBuffer_Release(&b->view);
}

static void buffer_dealloc(PyObject *o) {
    buffer_release((Buffer *)o);
    PyObject_Free(o);
}

/* Copies between the export's memory and `flat`, its C-contiguous bytes, in either
   direction, by walking every index of every dimension. */
static void buffer_copy(Py_buffer *view, char *flat, int to_flat) {
    Py_ssize_t index[64];
    int ndim = view->ndim;
    if (ndim == 0 || view->shape == NULL || view->strides == NULL || ndim > 64) {
        if (to_flat)
            memcpy(flat, view->buf, view->len);
        else
            memcpy(view->buf, flat, view->len);
        return;
    }
    for (int d = 0; d < ndim; d++) {
        if (view->shape[d] == 0)
            return;
        index[d] = 0;
    }
    Py_ssize_t size = view->itemsize;
    for (;;) {
        char *at = (char *)view->buf;
        for (int d = 0; d < ndim; d++)
            at += index[d] * view->strides[d];
        if (to_flat)
            memcpy(flat, at, size);
        else
            memcpy(at, flat, size);
        flat += size;
        int d = ndim - 1;
        while (d >= 0 && ++index[d] == view->shape[d]) {
            index[d] = 0;
            d--;
        }
        if (d < 0)
            return;
    }
}

static Buffer *held(PyObject *o) {
    Buffer *b = (Buffer *)o;
    if (!b->held) {
        PyErr_SetString(PyExc_ValueError, "operation forbidden on released memoryview object");
        return NULL;
    }
    return b;
}

static PyObject *buffer_tobytes(PyObject *o, PyObject *unused) {
    (void)unused;
    Buffer *b = held(o);
    if (!b)
        return NULL;
    char *flat = PyMem_Malloc(b->view.len ? b->view.len : 1);
    if (!flat)
        return PyErr_NoMemory();
    buffer_copy(&b->view, flat, 1);
    PyObject *r = PyBytes_FromStringAndSize(flat, b->view.len);
    PyMem_Free(flat);
    return r;
}

static PyObject *buffer_frombytes(PyObject *o, PyObject *data) {
    Buffer *b = held(o);
    if (!b)
        return NULL;
    if (b->view.readonly) {
        PyErr_SetString(PyExc_TypeError, "cannot modify read-only memory");
        return NULL;
    }
    if (!PyBytes_Check(data) || PyBytes_GET_SIZE(data) != b->view.len) {
        PyErr_SetString(PyExc_ValueError, "the bytes differ from the buffer's length");
        return NULL;
    }
    buffer_copy(&b->view, PyBytes_AS_STRING(data), 0);
    Py_RETURN_NONE;
}

static Py_ssize_t buffer_length(PyObject *o) {
    Buffer *b = held(o);
    return b ? b->view.len : -1;
}

/* A memoryview writes by deleting every byte and then appending the new ones, so a deletion
   keeps the bytes and `frombytes` replaces them. */
static int buffer_ass_subscript(PyObject *o, PyObject *key, PyObject *value) {
    (void)o;
    (void)key;
    if (value == NULL)
        return 0;
    PyErr_SetString(PyExc_TypeError, "a C buffer takes no item assignment");
    return -1;
}

static PyObject *buffer_typecode(PyObject *o, void *closure) {
    (void)o;
    (void)closure;
    return PyUnicode_FromString("B");
}

static PyObject *buffer_itemsize(PyObject *o, void *closure) {
    (void)o;
    (void)closure;
    return PyLong_FromLong(1);
}

static PyMethodDef buffer_methods[] = {
    {"tobytes", buffer_tobytes, METH_NOARGS, NULL},
    {"frombytes", buffer_frombytes, METH_O, NULL},
    {NULL, NULL, 0, NULL},
};

static PyGetSetDef buffer_getset[] = {
    {"typecode", buffer_typecode, NULL, NULL, NULL},
    {"itemsize", buffer_itemsize, NULL, NULL, NULL},
    {NULL, NULL, NULL, NULL, NULL},
};

static PyMappingMethods buffer_as_mapping = {
    .mp_length = buffer_length,
    .mp_ass_subscript = buffer_ass_subscript,
};

static PyTypeObject BufferType = {
    PyVarObject_HEAD_INIT(&PyType_Type, 0)
    .tp_name = "_capi.buffer",
    .tp_basicsize = sizeof(Buffer),
    .tp_dealloc = buffer_dealloc,
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_as_mapping = &buffer_as_mapping,
    .tp_methods = buffer_methods,
    .tp_getset = buffer_getset,
};

static int set(PyObject *view, const char *name, PyObject *value) {
    if (!value)
        return -1;
    int r = PyObject_SetAttrString(view, name, value);
    Py_DECREF(value);
    return r;
}

/* The structure of the guest's memoryview: the struct format a memoryview unpacks with, the
   format it reports, the item size and count, the shape and the read-only flag. */
static int describe(PyObject *view, PyObject *exporter, Py_buffer *v) {
    const char *format = v->format ? v->format : "B";
    const char *fmt = (format[0] == '@' || format[0] == '=') ? format + 1 : format;
    Py_ssize_t itemsize = v->itemsize > 0 ? v->itemsize : 1;
    PyObject *shape;
    if (v->ndim == 1 || v->shape == NULL) {
        shape = Py_NewRef(Py_None);
    } else {
        shape = PyTuple_New(v->ndim);
        for (int d = 0; shape && d < v->ndim; d++)
            PyTuple_SET_ITEM(shape, d, PyLong_FromSsize_t(v->shape[d]));
    }
    if (set(view, "_fmt", PyUnicode_FromString(fmt)) < 0 ||
        set(view, "_format", PyUnicode_FromString(format)) < 0 ||
        set(view, "_itemsize", PyLong_FromSsize_t(itemsize)) < 0 ||
        set(view, "_n", PyLong_FromSsize_t(v->len / itemsize)) < 0 ||
        set(view, "_shape", shape) < 0 ||
        set(view, "_readonly", PyBool_FromLong(v->readonly)) < 0)
        return -1;
    return PyObject_SetAttrString(view, "_base", exporter);
}

/* `__buffer__` of a C type with `bf_getbuffer`: a memoryview of the export. */
PyObject *zembed_buffer_export(PyObject *exporter, PyObject *flags) {
    int how = PyLong_AsInt(flags);
    if (how == -1 && PyErr_Occurred())
        return NULL;
    if (PyType_Ready(&BufferType) < 0)
        return NULL;
    Buffer *b = PyObject_New(Buffer, &BufferType);
    if (!b)
        return NULL;
    b->held = 0;
    if (PyObject_GetBuffer(exporter, &b->view, how) < 0) {
        Py_DECREF(b);
        return NULL;
    }
    b->held = 1;
    PyObject *view = PyObject_CallOneArg((PyObject *)&PyMemoryView_Type, (PyObject *)b);
    if (view && describe(view, exporter, &b->view) < 0)
        Py_CLEAR(view);
    Py_DECREF(b);
    return view;
}

/* `__release_buffer__` of a C type with `bf_releasebuffer`: releases the export behind a
   memoryview that `__buffer__` returned. */
PyObject *zembed_buffer_release(PyObject *exporter, PyObject *view) {
    (void)exporter;
    PyObject *root = PyObject_GetAttrString(view, "_root");
    if (!root)
        return NULL;
    if (Py_IS_TYPE(root, &BufferType))
        buffer_release((Buffer *)root);
    Py_DECREF(root);
    Py_RETURN_NONE;
}
