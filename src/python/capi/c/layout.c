/* The sizes and offsets the C compiler gives CPython's structs, which the bridge compares
   with its own declarations in abi.zig when it starts (src/python/capi/types.zig). */
#include "Python.h"
#include "structmember.h"
#include <stddef.h>

const Py_ssize_t zembed_layout[] = {
    sizeof(PyObject),
    sizeof(PyTypeObject),
    offsetof(PyTypeObject, tp_flags),
    offsetof(PyTypeObject, tp_new),
    offsetof(PyTypeObject, tp_versions_used),
    sizeof(PyNumberMethods),
    sizeof(PySequenceMethods),
    sizeof(PyMappingMethods),
    sizeof(PyMethodDef),
    sizeof(PyMemberDef),
    sizeof(PyGetSetDef),
    sizeof(PyModuleDef),
    offsetof(PyModuleDef, m_methods),
    offsetof(PyLongObject, long_value.ob_digit),
    sizeof(PyFloatObject),
    sizeof(PyComplexObject),
    offsetof(PyBytesObject, ob_sval),
    offsetof(PyTupleObject, ob_item),
    sizeof(PyListObject),
    offsetof(PyDictObject, ma_used),
    sizeof(PyASCIIObject),
    sizeof(PyCompactUnicodeObject),
    sizeof(PySliceObject),
    -1,
};
