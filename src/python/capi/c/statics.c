/* The bridge's static objects: the builtin types, the exception types behind the PyExc_
   pointers, and the singletons. C declares them so the headers fix every layout. The bridge
   binds each type to a guest class when it starts (src/python/capi/types.zig), and the slot
   tables forward to the abstract API, which runs the operation in the guest. */
#include "Python.h"
#include <stddef.h>

/* The bridge's deallocator for mirrors and its generic allocator, in Zig. */
void zembed_mirror_dealloc(PyObject *op);

#define FWD_BINARY(name, api) \
    static PyObject *name(PyObject *a, PyObject *b) { return api(a, b); }
#define FWD_UNARY(name, api) \
    static PyObject *name(PyObject *a) { return api(a); }

FWD_BINARY(nb_add, PyNumber_Add)
FWD_BINARY(nb_subtract, PyNumber_Subtract)
FWD_BINARY(nb_multiply, PyNumber_Multiply)
FWD_BINARY(nb_remainder, PyNumber_Remainder)
FWD_BINARY(nb_divmod, PyNumber_Divmod)
FWD_BINARY(nb_lshift, PyNumber_Lshift)
FWD_BINARY(nb_rshift, PyNumber_Rshift)
FWD_BINARY(nb_and, PyNumber_And)
FWD_BINARY(nb_xor, PyNumber_Xor)
FWD_BINARY(nb_or, PyNumber_Or)
FWD_BINARY(nb_floor_divide, PyNumber_FloorDivide)
FWD_BINARY(nb_true_divide, PyNumber_TrueDivide)
FWD_BINARY(nb_matrix_multiply, PyNumber_MatrixMultiply)
FWD_UNARY(nb_negative, PyNumber_Negative)
FWD_UNARY(nb_positive, PyNumber_Positive)
FWD_UNARY(nb_absolute, PyNumber_Absolute)
FWD_UNARY(nb_invert, PyNumber_Invert)
FWD_UNARY(nb_int, PyNumber_Long)
FWD_UNARY(nb_float, PyNumber_Float)
FWD_UNARY(nb_index, PyNumber_Index)

static PyObject *nb_power(PyObject *a, PyObject *b, PyObject *c) { return PyNumber_Power(a, b, c); }
static int nb_bool(PyObject *a) { return PyObject_IsTrue(a); }

static PyObject *sq_concat(PyObject *a, PyObject *b) { return PySequence_Concat(a, b); }
static PyObject *sq_repeat(PyObject *a, Py_ssize_t n) { return PySequence_Repeat(a, n); }
static PyObject *sq_item(PyObject *a, Py_ssize_t i) { return PySequence_GetItem(a, i); }
static int sq_ass_item(PyObject *a, Py_ssize_t i, PyObject *v) {
    return v == NULL ? PySequence_DelItem(a, i) : PySequence_SetItem(a, i, v);
}
static int sq_contains(PyObject *a, PyObject *v) { return PySequence_Contains(a, v); }
static Py_ssize_t length(PyObject *a) { return PyObject_Size(a); }
static PyObject *mp_subscript(PyObject *a, PyObject *k) { return PyObject_GetItem(a, k); }
static int mp_ass_subscript(PyObject *a, PyObject *k, PyObject *v) {
    return v == NULL ? PyObject_DelItem(a, k) : PyObject_SetItem(a, k, v);
}

static PyObject *tp_repr(PyObject *a) { return PyObject_Repr(a); }
static PyObject *tp_str(PyObject *a) { return PyObject_Str(a); }
static Py_hash_t tp_hash(PyObject *a) { return PyObject_Hash(a); }
static PyObject *tp_call(PyObject *a, PyObject *args, PyObject *kwargs) {
    return PyObject_Call(a, args, kwargs);
}
static PyObject *tp_richcompare(PyObject *a, PyObject *b, int op) {
    return PyObject_RichCompare(a, b, op);
}
static PyObject *tp_iter(PyObject *a) { return PyObject_GetIter(a); }
static PyObject *tp_iternext(PyObject *a) { return PyIter_Next(a); }
static int tp_setattro(PyObject *a, PyObject *n, PyObject *v) { return PyObject_SetAttr(a, n, v); }

/* The full tables. Types whose guest class lacks a method get a copy without its entry. */
PyNumberMethods zembed_number = {
    .nb_add = nb_add, .nb_subtract = nb_subtract, .nb_multiply = nb_multiply,
    .nb_remainder = nb_remainder, .nb_divmod = nb_divmod, .nb_power = nb_power,
    .nb_negative = nb_negative, .nb_positive = nb_positive, .nb_absolute = nb_absolute,
    .nb_bool = nb_bool, .nb_invert = nb_invert, .nb_lshift = nb_lshift,
    .nb_rshift = nb_rshift, .nb_and = nb_and, .nb_xor = nb_xor, .nb_or = nb_or,
    .nb_int = nb_int, .nb_float = nb_float, .nb_floor_divide = nb_floor_divide,
    .nb_true_divide = nb_true_divide, .nb_index = nb_index,
    .nb_matrix_multiply = nb_matrix_multiply,
};
PySequenceMethods zembed_sequence = {
    .sq_length = length, .sq_concat = sq_concat, .sq_repeat = sq_repeat,
    .sq_item = sq_item, .sq_ass_item = sq_ass_item, .sq_contains = sq_contains,
};
PyMappingMethods zembed_mapping = {
    .mp_length = length, .mp_subscript = mp_subscript, .mp_ass_subscript = mp_ass_subscript,
};

/* The generic slots a type mirror takes when its guest class has the method. */
void *zembed_slots[] = {
    (void *)tp_repr, (void *)tp_str, (void *)tp_hash, (void *)tp_call,
    (void *)tp_richcompare, (void *)tp_iter, (void *)tp_iternext, (void *)PyObject_GetAttr,
    (void *)tp_setattro,
};

#define TYPE_INIT(text, layout, extra) \
    { \
        .ob_base = {{{_Py_IMMORTAL_REFCNT}, &PyType_Type}, 0}, \
        .tp_name = text, .tp_basicsize = sizeof(layout), \
        .tp_dealloc = zembed_mirror_dealloc, .tp_free = PyObject_Free, \
        .tp_alloc = PyType_GenericAlloc, .tp_getattro = PyObject_GenericGetAttr, \
        .tp_setattro = PyObject_GenericSetAttr, \
        .tp_flags = Py_TPFLAGS_READY | Py_TPFLAGS_IMMUTABLETYPE | (extra), \
    }

/* Each builtin type, its guest binding (a class of the interpreter or a helper's name), and
   its layout. */
#define BUILTIN_TYPES(X) \
    X(PyType_Type, "type", "type", PyHeapTypeObject, Py_TPFLAGS_TYPE_SUBCLASS | Py_TPFLAGS_BASETYPE) \
    X(PyBaseObject_Type, "object", "object", PyObject, Py_TPFLAGS_BASETYPE) \
    X(PyLong_Type, "int", "int", PyLongObject, Py_TPFLAGS_LONG_SUBCLASS | Py_TPFLAGS_BASETYPE) \
    X(PyBool_Type, "bool", "bool", PyLongObject, Py_TPFLAGS_LONG_SUBCLASS) \
    X(PyFloat_Type, "float", "float", PyFloatObject, Py_TPFLAGS_BASETYPE) \
    X(PyComplex_Type, "complex", "complex", PyComplexObject, Py_TPFLAGS_BASETYPE) \
    X(PyUnicode_Type, "str", "str", PyASCIIObject, Py_TPFLAGS_UNICODE_SUBCLASS | Py_TPFLAGS_BASETYPE) \
    X(PyBytes_Type, "bytes", "bytes", PyBytesObject, Py_TPFLAGS_BYTES_SUBCLASS | Py_TPFLAGS_BASETYPE) \
    X(PyByteArray_Type, "bytearray", "bytearray", PyByteArrayObject, Py_TPFLAGS_BASETYPE) \
    X(PyMemoryView_Type, "memoryview", "memoryview", PyObject, 0) \
    X(PyTuple_Type, "tuple", "tuple", PyTupleObject, Py_TPFLAGS_TUPLE_SUBCLASS | Py_TPFLAGS_BASETYPE) \
    X(PyList_Type, "list", "list", PyListObject, Py_TPFLAGS_LIST_SUBCLASS | Py_TPFLAGS_BASETYPE) \
    X(PyDict_Type, "dict", "dict", PyDictObject, Py_TPFLAGS_DICT_SUBCLASS | Py_TPFLAGS_BASETYPE) \
    X(PySet_Type, "set", "set", PyObject, Py_TPFLAGS_BASETYPE) \
    X(PyFrozenSet_Type, "frozenset", "frozenset", PyObject, Py_TPFLAGS_BASETYPE) \
    X(PySlice_Type, "slice", "slice", PySliceObject, 0) \
    X(PyRange_Type, "range", "range", PyObject, 0) \
    X(PyTraceBack_Type, "traceback", "traceback", PyObject, 0) \
    X(PyModule_Type, "module", "module", PyObject, Py_TPFLAGS_BASETYPE) \
    X(PyProperty_Type, "property", "property", PyObject, Py_TPFLAGS_BASETYPE) \
    X(PyCFunction_Type, "builtin_function_or_method", "builtin_function", PyObject, 0) \
    X(PyCMethod_Type, "builtin_method", "builtin_function", PyObject, 0) \
    X(PyMethod_Type, "method", "method", PyObject, 0) \
    X(PyMethodDescr_Type, "method_descriptor", "method_descriptor", PyObject, 0) \
    X(PyGetSetDescr_Type, "getset_descriptor", "getset_descriptor", PyObject, 0) \
    X(PyMemberDescr_Type, "member_descriptor", "member_descriptor", PyObject, 0) \
    X(PyGen_Type, "generator", "generator", PyObject, 0) \
    X(PyCoro_Type, "coroutine", "coroutine", PyObject, 0) \
    X(PyAsyncGen_Type, "async_generator", "async_generator", PyObject, 0) \
    X(PyStaticMethod_Type, "staticmethod", "staticmethod", PyObject, Py_TPFLAGS_BASETYPE) \
    X(PyClassMethod_Type, "classmethod", "classmethod", PyObject, Py_TPFLAGS_BASETYPE) \
    X(PyFunction_Type, "function", "function", PyObject, 0) \
    X(PyCode_Type, "code", "code", PyObject, 0) \
    X(PyFrame_Type, "frame", "frame", PyObject, 0) \
    X(PyCell_Type, "cell", "cell", PyObject, 0) \
    X(PySuper_Type, "super", "super", PyObject, Py_TPFLAGS_BASETYPE) \
    X(PyEnum_Type, "enumerate", "enumerate", PyObject, Py_TPFLAGS_BASETYPE) \
    X(PySeqIter_Type, "iterator", "iterator", PyObject, 0) \
    X(PyListIter_Type, "list_iterator", "list_iterator", PyObject, 0) \
    X(PyTupleIter_Type, "tuple_iterator", "tuple_iterator", PyObject, 0) \
    X(PyDictKeys_Type, "dict_keys", "dict_keys", PyObject, 0) \
    X(PyDictValues_Type, "dict_values", "dict_values", PyObject, 0) \
    X(PyDictItems_Type, "dict_items", "dict_items", PyObject, 0) \
    X(_PyNone_Type, "NoneType", "none_type", PyObject, 0) \
    X(PyEllipsis_Type, "ellipsis", "ellipsis", PyObject, 0) \
    X(_PyNotImplemented_Type, "NotImplementedType", "not_implemented_type", PyObject, 0) \
    X(PyDictProxy_Type, "mappingproxy", "helper:mappingproxy", PyObject, 0) \
    X(PyCallIter_Type, "callable_iterator", "helper:callable_iterator", PyObject, 0) \
    X(PyWrapperDescr_Type, "wrapper_descriptor", "helper:wrapper_descriptor", PyObject, 0) \
    X(PyClassMethodDescr_Type, "classmethod_descriptor", "helper:classmethod_descriptor", PyObject, 0) \
    X(Py_GenericAliasType, "types.GenericAlias", "helper:GenericAlias", PyObject, 0) \
    X(PyModuleDef_Type, "moduledef", "", PyModuleDef, 0)

#define DEFINE_TYPE(sym, text, bind, layout, flags) PyTypeObject sym = TYPE_INIT(text, layout, flags);
BUILTIN_TYPES(DEFINE_TYPE)

struct zembed_binding {
    PyTypeObject *type;
    const char *bind;
};

#define BIND_TYPE(sym, text, bind, layout, flags) {&sym, bind},
const struct zembed_binding zembed_types[] = {BUILTIN_TYPES(BIND_TYPE){NULL, NULL}};

/* Each exception the headers declare, by its guest class. */
#define EXCEPTIONS(X) \
    X(BaseException) X(Exception) X(BaseExceptionGroup) X(StopAsyncIteration) X(StopIteration) \
    X(GeneratorExit) X(ArithmeticError) X(LookupError) X(AssertionError) X(AttributeError) \
    X(BufferError) X(EOFError) X(FloatingPointError) X(OSError) X(ImportError) \
    X(ModuleNotFoundError) X(IndexError) X(KeyError) X(KeyboardInterrupt) X(MemoryError) \
    X(NameError) X(OverflowError) X(RuntimeError) X(RecursionError) X(NotImplementedError) \
    X(SyntaxError) X(IndentationError) X(TabError) X(ReferenceError) X(SystemError) \
    X(SystemExit) X(TypeError) X(UnboundLocalError) X(UnicodeError) X(UnicodeEncodeError) \
    X(UnicodeDecodeError) X(UnicodeTranslateError) X(ValueError) X(ZeroDivisionError) \
    X(BlockingIOError) X(BrokenPipeError) X(ChildProcessError) X(ConnectionError) \
    X(ConnectionAbortedError) X(ConnectionRefusedError) X(ConnectionResetError) \
    X(FileExistsError) X(FileNotFoundError) X(InterruptedError) X(IsADirectoryError) \
    X(NotADirectoryError) X(PermissionError) X(ProcessLookupError) X(TimeoutError) X(Warning) \
    X(UserWarning) X(DeprecationWarning) X(PendingDeprecationWarning) X(SyntaxWarning) \
    X(RuntimeWarning) X(FutureWarning) X(ImportWarning) X(UnicodeWarning) X(BytesWarning) \
    X(EncodingWarning) X(ResourceWarning) X(PythonFinalizationError)

#define DEFINE_EXC(name) \
    static PyTypeObject exc_##name = TYPE_INIT(#name, PyBaseExceptionObject, \
                                               Py_TPFLAGS_BASETYPE | Py_TPFLAGS_BASE_EXC_SUBCLASS); \
    PyObject *PyExc_##name = (PyObject *)&exc_##name;
EXCEPTIONS(DEFINE_EXC)

PyObject *PyExc_EnvironmentError = (PyObject *)&exc_OSError;
PyObject *PyExc_IOError = (PyObject *)&exc_OSError;

#define BIND_EXC(name) {&exc_##name, #name},
const struct zembed_binding zembed_exceptions[] = {EXCEPTIONS(BIND_EXC){NULL, NULL}};

#define SINGLETON(type) {{_Py_IMMORTAL_REFCNT}, &type}
PyObject _Py_NoneStruct = SINGLETON(_PyNone_Type);
PyObject _Py_EllipsisObject = SINGLETON(PyEllipsis_Type);
PyObject _Py_NotImplementedStruct = SINGLETON(_PyNotImplemented_Type);
PyLongObject _Py_FalseStruct = {SINGLETON(PyBool_Type), {1, {0}}};
PyLongObject _Py_TrueStruct = {SINGLETON(PyBool_Type), {1 << _PyLong_NON_SIZE_BITS, {1}}};

/* Whether each ASCII character is whitespace, which Py_UNICODE_ISSPACE reads inline: tab to
   carriage return, the four separators 0x1C to 0x1F, and space. */
const unsigned char _Py_ascii_whitespace[128] = {
    [0x09] = 1, [0x0A] = 1, [0x0B] = 1, [0x0C] = 1, [0x0D] = 1,
    [0x1C] = 1, [0x1D] = 1, [0x1E] = 1, [0x1F] = 1, [0x20] = 1,
};

/* The bytes of an empty bytearray, which PyByteArray_AS_STRING reads inline. */
char _PyByteArray_empty_string[] = "";
