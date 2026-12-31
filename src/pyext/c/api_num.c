/* The number protocol of the C API, from src/python/capi/api_num.zig: ints, floats, complex numbers,
 * bools and the `PyNumber_*` operators. Constructors build values in the C heap with CPython's layouts,
 * readers read those layouts in place, and operators run in the guest through a helper of
 * `helpers.py`, so C sees the same semantics as Python code. */

/* `o`, or NULL with MemoryError set when the C heap had no room for it. */
static Object *or_memory(Bridge *b, Object *o) { return o != NULL ? o : no_memory(b); }

/* A new int, or NULL with the error indicator set. */
static Object *from_signed(i64 i) {
    Bridge *b = enter();
    return or_memory(b, new_long(b, i));
}

static Object *from_unsigned(u64 u) {
    Bridge *b = enter();
    return or_memory(b, long_from_u64(b, u, false, &PyLong_Type, VALUE));
}

Object *PyLong_FromLong(long v) { return from_signed(v); }
Object *PyLong_FromLongLong(long long v) { return from_signed(v); }
Object *PyLong_FromSsize_t(Ssize v) { return from_signed(v); }
Object *PyLong_FromSize_t(size_t v) { return from_unsigned(v); }
Object *PyLong_FromUnsignedLong(unsigned long v) { return from_unsigned(v); }
Object *PyLong_FromUnsignedLongLong(unsigned long long v) { return from_unsigned(v); }
#undef PyLong_FromInt32
#undef PyLong_FromInt64
#undef PyLong_FromUInt32
#undef PyLong_FromUInt64
Object *PyLong_FromInt32(int32_t v) { return from_signed(v); }
Object *PyLong_FromInt64(int64_t v) { return from_signed(v); }
Object *PyLong_FromUInt32(uint32_t v) { return from_unsigned(v); }
Object *PyLong_FromUInt64(uint64_t v) { return from_unsigned(v); }

Object *PyLong_FromDouble(double x) {
    OWNED f = PyFloat_FromDouble(x);
    return f == NULL ? NULL : HELP("int", f);
}

Object *PyLong_FromString(const char *str, char **end, int base) {
    OWNED text = PyUnicode_FromString(str);
    if (text == NULL) return NULL;
    OWNED n = PyLong_FromLong(base);
    if (n == NULL) return NULL;
    if (end != NULL) *end = (char *)str + strlen(str);
    return HELP("int", text, n);
}

/* Whether `o` lays out as a `PyLongObject`, which its type's flags say. */
static bool is_long(Object *o) { return Py_TYPE(o) != NULL && (Py_TYPE(o)->tp_flags & Py_TPFLAGS_LONG_SUBCLASS) != 0; }

/* The low bits of an int's magnitude and its sign, read in place. `wide` marks one past 64 bits, and
 * `huge` one past the 128 bits that Zig's bridge reads. */
typedef struct { u64 mag; bool negative, wide, huge; } Read;

static Read read_long(Object *o) {
    assert(is_long(o));
    size_t n = digit_count(o);
    const u32 *digits = ((PyLongObject *)o)->long_value.ob_digit;
    Read r = {.negative = is_negative(o), .huge = n > 5 || (n == 5 && digits[4] >> 8 != 0)};
    for (size_t d = n; d > 0; d--) {
        if (r.mag >> 34 != 0) r.wide = true;
        r.mag = r.mag << 30 | digits[d - 1];
    }
    return r;
}

/* A new reference to an int that `o` stands for through `__index__`, or NULL. */
static Object *as_index(Object *o) {
    if (!is_long(o)) return HELP("index", o);
    incref(o);
    return o;
}

/* The integers C reads, by their greatest value and by the name Zig's build prints for them. */
typedef struct { u64 max; const char *name; } Width;
#define WIDTH(T, max, name) ((Width){(u64)(max), name})

/* Whether `r` lies outside the signed type of `w`. */
static bool past_signed(Read r, Width w) { return r.wide || r.mag > w.max + (r.negative ? 1 : 0); }
static i64 signed_value(Read r) { return (i64)(r.negative ? 0 - r.mag : r.mag); }

static void too_large(Bridge *b, Width w) {
    raise_fmt(b, "OverflowError", "Python int too large to convert to C %s", w.name);
}

/* The value of `o` as the signed type of `w`, or -1 with OverflowError set. */
static i64 to_signed(Object *o, Width w) {
    OWNED i = as_index(o);
    if (i == NULL) return -1;
    Read r = read_long(i);
    if (!past_signed(r, w)) return signed_value(r);
    too_large(enter(), w);
    return -1;
}

/* The value of `o` as the unsigned type of `w`, or its greatest value with an exception set. */
static u64 to_unsigned(Object *o, Width w) {
    Bridge *b = enter();
    if (!is_long(o)) {
        raise_msg(b, "TypeError", "an integer is required");
        return w.max;
    }
    Read r = read_long(o);
    /* An int past 128 bits reads as a positive one, whatever its sign. */
    if (r.negative && !r.huge) {
        raise_msg(b, "OverflowError", "can't convert negative int to unsigned");
        return w.max;
    }
    if (!r.wide && r.mag <= w.max) return r.mag;
    too_large(b, w);
    return w.max;
}

/* The low bits of `o`, as CPython's mask readers return. */
static u64 to_mask(Object *o) {
    OWNED i = as_index(o);
    if (i == NULL) return UINT64_MAX;
    Read r = read_long(i);
    return r.negative ? 0 - r.mag : r.mag;
}

#define LONG WIDTH(long, LONG_MAX, "c_long")
#define LONGLONG WIDTH(long long, LLONG_MAX, "c_longlong")
#define SSIZE WIDTH(Ssize, PY_SSIZE_T_MAX, "isize")
#define SIZE WIDTH(size_t, SIZE_MAX, "usize")

long PyLong_AsLong(Object *o) { return (long)to_signed(o, LONG); }
long long PyLong_AsLongLong(Object *o) { return to_signed(o, LONGLONG); }
Ssize PyLong_AsSsize_t(Object *o) { return (Ssize)to_signed(o, SSIZE); }
#undef PyLong_AsInt
int PyLong_AsInt(Object *o) { return (int)to_signed(o, WIDTH(int, INT_MAX, "c_int")); }
size_t PyLong_AsSize_t(Object *o) { return (size_t)to_unsigned(o, SIZE); }
unsigned long PyLong_AsUnsignedLong(Object *o) {
    return (unsigned long)to_unsigned(o, WIDTH(unsigned long, ULONG_MAX, "c_ulong"));
}
unsigned long long PyLong_AsUnsignedLongLong(Object *o) {
    return to_unsigned(o, WIDTH(unsigned long long, ULLONG_MAX, "c_ulonglong"));
}
unsigned long PyLong_AsUnsignedLongMask(Object *o) { return (unsigned long)to_mask(o); }
unsigned long long PyLong_AsUnsignedLongLongMask(Object *o) { return to_mask(o); }

/* The value of `o`, or -1 with `flag` set to the sign of a value past the type. */
static i64 with_overflow(Object *o, int *flag, Width w) {
    *flag = 0;
    OWNED i = as_index(o);
    if (i == NULL) return -1;
    Read r = read_long(i);
    if (!past_signed(r, w)) return signed_value(r);
    *flag = r.negative ? -1 : 1;
    return -1;
}

long PyLong_AsLongAndOverflow(Object *o, int *flag) { return (long)with_overflow(o, flag, LONG); }
long long PyLong_AsLongLongAndOverflow(Object *o, int *flag) { return with_overflow(o, flag, LONGLONG); }

double PyLong_AsDouble(Object *o) {
    OWNED f = HELP("float", o);
    return f == NULL ? -1.0 : PyFloat_AsDouble(f);
}

void *PyLong_AsVoidPtr(Object *o) { return (void *)(uintptr_t)to_unsigned(o, SIZE); }
Object *PyLong_FromVoidPtr(void *p) { return from_unsigned((uintptr_t)p); }
Object *PyLong_GetInfo(void) { return PySys_GetObject("int_info"); }

Object *PyBool_FromLong(long v) { return v != 0 ? Py_True : Py_False; }

Object *PyFloat_FromDouble(double x) {
    Bridge *b = enter();
    return or_memory(b, new_float(b, x));
}

double PyFloat_AsDouble(Object *o) {
    if (Py_TYPE(o) == NULL) return -1.0;
    if (Py_TYPE(o) == &PyFloat_Type) return ((PyFloatObject *)o)->ob_fval;
    OWNED f = HELP("as_double", o);
    if (f == NULL) return -1.0;
    assert(Py_TYPE(f) == &PyFloat_Type);
    return ((PyFloatObject *)f)->ob_fval;
}

Object *PyFloat_FromString(Object *o) { return HELP("float", o); }
double PyFloat_GetMax(void) { return __DBL_MAX__; }
double PyFloat_GetMin(void) { return __DBL_MIN__; }

Object *PyComplex_FromDoubles(double real, double imag) {
    Bridge *b = enter();
    Object *o = new_object(b, sizeof(PyComplexObject), &PyComplex_Type, VALUE);
    if (o == NULL) return no_memory(b);
    ((PyComplexObject *)o)->cval.real = real;
    ((PyComplexObject *)o)->cval.imag = imag;
    return o;
}

/* A new reference to the complex number `o` stands for. */
static Object *as_complex(Object *o) {
    if (Py_TYPE(o) != &PyComplex_Type) return HELP("complex", o);
    incref(o);
    return o;
}

double PyComplex_RealAsDouble(Object *o) {
    OWNED c = as_complex(o);
    return c == NULL ? -1.0 : ((PyComplexObject *)c)->cval.real;
}

double PyComplex_ImagAsDouble(Object *o) {
    OWNED c = as_complex(o);
    return c == NULL ? -1.0 : ((PyComplexObject *)c)->cval.imag;
}

/* The guest's operators, each a helper. */
#define BINARY_OP(name, op) Object *PyNumber_##name(Object *a, Object *b) { return HELP(op, a, b); }
#define UNARY_OP(name, op) Object *PyNumber_##name(Object *a) { return HELP(op, a); }
BINARY_OP(Add, "add") BINARY_OP(Subtract, "sub") BINARY_OP(Multiply, "mul") BINARY_OP(MatrixMultiply, "matmul")
BINARY_OP(TrueDivide, "truediv") BINARY_OP(FloorDivide, "floordiv") BINARY_OP(Remainder, "mod")
BINARY_OP(Divmod, "divmod_") BINARY_OP(Lshift, "lshift") BINARY_OP(Rshift, "rshift") BINARY_OP(And, "and_")
BINARY_OP(Or, "or_") BINARY_OP(Xor, "xor") BINARY_OP(InPlaceAdd, "iadd") BINARY_OP(InPlaceSubtract, "isub")
BINARY_OP(InPlaceMultiply, "imul") BINARY_OP(InPlaceTrueDivide, "itruediv")
BINARY_OP(InPlaceFloorDivide, "ifloordiv") BINARY_OP(InPlaceRemainder, "imod") BINARY_OP(InPlaceLshift, "ilshift")
BINARY_OP(InPlaceRshift, "irshift") BINARY_OP(InPlaceAnd, "iand") BINARY_OP(InPlaceOr, "ior")
BINARY_OP(InPlaceXor, "ixor") BINARY_OP(InPlaceMatrixMultiply, "imatmul")
UNARY_OP(Negative, "neg") UNARY_OP(Positive, "pos") UNARY_OP(Absolute, "abs_") UNARY_OP(Invert, "invert")
UNARY_OP(Long, "int") UNARY_OP(Float, "float") UNARY_OP(Index, "index")

Object *PyNumber_Power(Object *a, Object *b, Object *c) { return HELP("pow_", a, b, c != NULL ? c : Py_None); }
Object *PyNumber_InPlacePower(Object *a, Object *b, Object *c) { return HELP("ipow", a, b, c != NULL ? c : Py_None); }

int PyNumber_Check(Object *o) {
    if (is_long(o) || Py_TYPE(o) == &PyFloat_Type || Py_TYPE(o) == &PyComplex_Type) return 1;
    return HELP_BOOL("is_number", o);
}

int PyIndex_Check(Object *o) { return is_long(o) ? 1 : HELP_BOOL("is_index", o); }

/* The index `o` stands for as a `Py_ssize_t`. Past the range, it clamps when `exc` is NULL and raises
 * `exc` otherwise. */
Ssize PyNumber_AsSsize_t(Object *o, Object *exc) {
    OWNED i = as_index(o);
    if (i == NULL) return -1;
    int flag = 0;
    Ssize v = (Ssize)with_overflow(i, &flag, SSIZE);
    if (flag == 0) return v;
    if (exc == NULL) return flag < 0 ? PY_SSIZE_T_MIN : PY_SSIZE_T_MAX;
    PyErr_SetString(exc, "cannot fit 'int' into an index-sized integer");
    return -1;
}

Object *PyNumber_ToBase(Object *o, int base) {
    OWNED n = PyLong_FromLong(base);
    return n == NULL ? NULL : HELP("to_base", o, n);
}
