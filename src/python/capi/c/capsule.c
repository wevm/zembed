/* Capsules: a C pointer with a name, a context and a destructor, which extensions pass to
   each other through module attributes. The type is a C type like an extension's, so its
   first use makes it a guest class, and the twin's death runs the destructor (law X3). */
#include "Python.h"
#include <string.h>

typedef struct {
    PyObject_HEAD
    void *pointer;
    const char *name;
    void *context;
    PyCapsule_Destructor destructor;
} Capsule;

static void capsule_dealloc(PyObject *o) {
    Capsule *c = (Capsule *)o;
    if (c->destructor)
        c->destructor(o);
    PyObject_Free(o);
}

static PyObject *capsule_repr(PyObject *o) {
    Capsule *c = (Capsule *)o;
    if (c->name)
        return PyUnicode_FromFormat("<capsule object \"%s\" at %p>", c->name, o);
    return PyUnicode_FromFormat("<capsule object NULL at %p>", o);
}

PyTypeObject PyCapsule_Type = {
    PyVarObject_HEAD_INIT(&PyType_Type, 0)
    .tp_name = "PyCapsule",
    .tp_basicsize = sizeof(Capsule),
    .tp_dealloc = capsule_dealloc,
    .tp_repr = capsule_repr,
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_doc = "Capsule objects let a C pointer pass through Python code.",
};

static int names_match(const char *a, const char *b) {
    if (!a || !b)
        return a == b;
    return strcmp(a, b) == 0;
}

/* The capsule `o` with a pointer, or NULL with ValueError set, as CPython reports. */
static Capsule *checked(PyObject *o, const char *what) {
    if (!o || !PyCapsule_CheckExact(o) || ((Capsule *)o)->pointer == NULL) {
        PyErr_Format(PyExc_ValueError, "%s called with invalid PyCapsule object", what);
        return NULL;
    }
    return (Capsule *)o;
}

PyObject *PyCapsule_New(void *pointer, const char *name, PyCapsule_Destructor destructor) {
    if (!pointer) {
        PyErr_SetString(PyExc_ValueError, "PyCapsule_New called with null pointer");
        return NULL;
    }
    if (PyType_Ready(&PyCapsule_Type) < 0)
        return NULL;
    Capsule *c = PyObject_New(Capsule, &PyCapsule_Type);
    if (!c)
        return NULL;
    c->pointer = pointer;
    c->name = name;
    c->context = NULL;
    c->destructor = destructor;
    return (PyObject *)c;
}

int PyCapsule_IsValid(PyObject *o, const char *name) {
    return o && PyCapsule_CheckExact(o) && ((Capsule *)o)->pointer != NULL &&
           names_match(((Capsule *)o)->name, name);
}

void *PyCapsule_GetPointer(PyObject *o, const char *name) {
    Capsule *c = checked(o, "PyCapsule_GetPointer");
    if (!c)
        return NULL;
    if (!names_match(c->name, name)) {
        PyErr_SetString(PyExc_ValueError, "PyCapsule_GetPointer called with incorrect name");
        return NULL;
    }
    return c->pointer;
}

const char *PyCapsule_GetName(PyObject *o) {
    Capsule *c = checked(o, "PyCapsule_GetName");
    return c ? c->name : NULL;
}

PyCapsule_Destructor PyCapsule_GetDestructor(PyObject *o) {
    Capsule *c = checked(o, "PyCapsule_GetDestructor");
    return c ? c->destructor : NULL;
}

void *PyCapsule_GetContext(PyObject *o) {
    Capsule *c = checked(o, "PyCapsule_GetContext");
    return c ? c->context : NULL;
}

int PyCapsule_SetPointer(PyObject *o, void *pointer) {
    if (!pointer) {
        PyErr_SetString(PyExc_ValueError, "PyCapsule_SetPointer called with null pointer");
        return -1;
    }
    Capsule *c = checked(o, "PyCapsule_SetPointer");
    if (!c)
        return -1;
    c->pointer = pointer;
    return 0;
}

int PyCapsule_SetName(PyObject *o, const char *name) {
    Capsule *c = checked(o, "PyCapsule_SetName");
    if (!c)
        return -1;
    c->name = name;
    return 0;
}

int PyCapsule_SetDestructor(PyObject *o, PyCapsule_Destructor destructor) {
    Capsule *c = checked(o, "PyCapsule_SetDestructor");
    if (!c)
        return -1;
    c->destructor = destructor;
    return 0;
}

int PyCapsule_SetContext(PyObject *o, void *context) {
    Capsule *c = checked(o, "PyCapsule_SetContext");
    if (!c)
        return -1;
    c->context = context;
    return 0;
}

/* The pointer of the capsule at the dotted path `name`: a module, then its attributes. */
void *zembed_datetime_capi(void);

void *PyCapsule_Import(const char *name, int no_block) {
    (void)no_block;
    /* The guest's datetime is pure Python, so the bridge supplies its capsule (datetime.c). */
    if (strcmp(name, "datetime.datetime_CAPI") == 0)
        return zembed_datetime_capi();
    size_t len = strlen(name);
    char *path = PyMem_Malloc(len + 1);
    if (!path)
        return PyErr_NoMemory();
    memcpy(path, name, len + 1);
    char *dot = strchr(path, '.');
    if (dot)
        *dot = '\0';
    PyObject *object = PyImport_ImportModule(path);
    while (object && dot) {
        char *part = dot + 1;
        dot = strchr(part, '.');
        if (dot)
            *dot = '\0';
        PyObject *next = PyObject_GetAttrString(object, part);
        Py_DECREF(object);
        object = next;
    }
    PyMem_Free(path);
    if (!object)
        return NULL;
    void *pointer = NULL;
    if (PyCapsule_IsValid(object, name))
        pointer = ((Capsule *)object)->pointer;
    else
        PyErr_Format(PyExc_AttributeError, "PyCapsule_Import \"%s\" is not valid", name);
    Py_DECREF(object);
    return pointer;
}
