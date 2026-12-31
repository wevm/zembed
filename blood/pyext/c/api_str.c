/* The text and bytes protocols of the C API, from src/python/capi/api_str.zig. A str or bytes that C
 * builds lives in the C heap with CPython's compact layout until it crosses, and a mirror of a guest str
 * holds the same layout with its UTF-8 cache filled. Codecs and text methods run in the guest through a
 * helper of `helpers.py`. */

static bool is_str(Object *o) { return Py_TYPE(o) != NULL && (Py_TYPE(o)->tp_flags & Py_TPFLAGS_UNICODE_SUBCLASS) != 0; }

/* The code points of the UTF-8 `s`, or -1 when it is not valid: no overlong form, no surrogate and
 * nothing past U+10FFFF. */
static i64 count_utf8(const u8 *s, size_t len) {
    static const u32 least[5] = {0, 0, 0x80, 0x800, 0x10000};
    i64 chars = 0;
    for (size_t i = 0; i < len; chars++) {
        u8 c = s[i];
        u32 n = c < 0x80 ? 1 : c < 0xC2 ? 0 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : c < 0xF5 ? 4 : 0;
        if (n == 0 || n > len - i) return -1;
        for (u32 k = 1; k < n; k++) if ((s[i + k] & 0xC0) != 0x80) return -1;
        u32 cp = next_cp(s, &i);
        if (n > 1 && (cp < least[n] || cp > 0x10FFFF || (cp >= 0xD800 && cp < 0xE000))) return -1;
    }
    return chars;
}

/* Marks a string C built so it becomes a guest value when it crosses. */
static Object *pending(Bridge *b, Object *o) {
    if (o == NULL) return no_memory(b);
    header(&b->heap, o)->kind = PENDING;
    return o;
}

/* A new str of the UTF-8 `bytes`, or NULL with UnicodeDecodeError set. */
static Object *from_utf8(Bridge *b, const char *bytes, size_t len) {
    i64 chars = count_utf8((const u8 *)bytes, len);
    if (chars >= 0) return pending(b, str_mirror(b, (const u8 *)bytes, len, (u32)chars, &PyUnicode_Type));
    OWNED raw = new_bytes(b, len, &PyBytes_Type, PENDING);
    if (raw == NULL) return no_memory(b);
    memcpy(bytes_data(raw), bytes, len);
    if (done(HELP("decode", raw, Py_None, Py_None))) raise_msg(b, "UnicodeDecodeError", "invalid UTF-8");
    return NULL;
}

Object *PyUnicode_FromString(const char *str) { return from_utf8(enter(), str, strlen(str)); }

static Object *new_pending(Bridge *b, size_t chars, u32 max, size_t utf8_len) {
    return or_memory(b, new_str(b, chars, max, utf8_len, &PyUnicode_Type, PENDING));
}

Object *PyUnicode_FromStringAndSize(const char *str, Ssize n) {
    Bridge *b = enter();
    if (n < 0) {
        raise_msg(b, "SystemError", "Negative size passed to PyUnicode_FromStringAndSize");
        return NULL;
    }
    return str == NULL ? new_pending(b, (size_t)n, 0x7F, 0) : from_utf8(b, str, (size_t)n);
}

Object *PyUnicode_DecodeUTF8(const char *str, Ssize n, const char *errors) {
    if (errors == NULL) return PyUnicode_FromStringAndSize(str, n);
    OWNED raw = PyBytes_FromStringAndSize(str, n);
    if (raw == NULL) return NULL;
    OWNED e = PyUnicode_FromString(errors);
    return e == NULL ? NULL : HELP("decode", raw, Py_None, e);
}

/* A new empty string of `size` code points up to `max`, which C fills before it crosses. */
Object *PyUnicode_New(Ssize size, Py_UCS4 max) {
    Bridge *b = enter();
    if (size < 0 || max > 0x10FFFF) {
        raise_msg(b, "SystemError", "invalid maximum character passed to PyUnicode_New");
        return NULL;
    }
    u8 scratch[4];
    return new_pending(b, (size_t)size, max, (size_t)size * encode_cp(max, scratch));
}

Object *PyUnicode_FromOrdinal(int cp) {
    Bridge *b = enter();
    if (cp < 0 || cp > 0x10FFFF) {
        raise_msg(b, "ValueError", "chr() arg not in range(0x110000)");
        return NULL;
    }
    u8 text[4];
    u32 n = encode_cp((u32)cp, text);
    return pending(b, str_mirror(b, text, n, 1, &PyUnicode_Type));
}

static u32 unit_at(int kind, const void *data, size_t i) {
    if (kind == 1) return ((const u8 *)data)[i];
    if (kind == 2) return ((const u16 *)data)[i];
    u32 cp = ((const u32 *)data)[i];
    return cp < 0x10FFFF ? cp : 0x10FFFF;
}

Object *PyUnicode_FromKindAndData(int kind, const void *data, Ssize size) {
    Bridge *b = enter();
    if (size < 0 || (kind != 1 && kind != 2 && kind != 4)) {
        raise_msg(b, "SystemError", "invalid kind");
        return NULL;
    }
    u32 max = 0;
    for (size_t i = 0; i < (size_t)size; i++) if (unit_at(kind, data, i) > max) max = unit_at(kind, data, i);
    Object *o = PyUnicode_New(size, max);
    if (o == NULL) return NULL;
    for (size_t i = 0; i < (size_t)size; i++) write_char(o, i, unit_at(kind, data, i));
    return o;
}

int PyUnicode_WriteChar(Object *o, Ssize i, Py_UCS4 cp) {
    Bridge *b = enter();
    if (!is_str(o) || !contains(&b->heap, o) || header(&b->heap, o)->kind != PENDING) {
        return refuse(b, "SystemError", "PyUnicode_WriteChar on a string that crossed");
    }
    if (i < 0 || (size_t)i >= str_len(o)) return refuse(b, "IndexError", "string index out of range");
    write_char(o, (size_t)i, cp);
    return 0;
}

static void encode_cache(Object *o) {
    PyCompactUnicodeObject *c = (PyCompactUnicodeObject *)o;
    size_t at = 0;
    for (size_t i = 0; i < str_len(o); i++) at += encode_cp(str_char(o, i), (u8 *)c->utf8 + at);
    assert(at <= str_len(o) * 4);
    c->utf8[at] = 0;
    c->utf8_length = (Ssize)at;
}

/* The UTF-8 of `o`, which the string keeps. A string C built encodes its code points into its cache
 * first, since C may have written them. */
const char *PyUnicode_AsUTF8AndSize(Object *o, Ssize *size) {
    Bridge *b = enter();
    if (!is_str(o)) {
        raise_msg(b, "TypeError", "bad argument type for built-in operation");
        return NULL;
    }
    if (is_ascii(o)) {
        if (size != NULL) *size = (Ssize)str_len(o);
        return str_data(o);
    }
    if (contains(&b->heap, o) && header(&b->heap, o)->kind == PENDING) encode_cache(o);
    PyCompactUnicodeObject *c = (PyCompactUnicodeObject *)o;
    if (size != NULL) *size = c->utf8_length;
    return c->utf8;
}

const char *PyUnicode_AsUTF8(Object *o) { return PyUnicode_AsUTF8AndSize(o, NULL); }

Ssize PyUnicode_GetLength(Object *o) {
    Bridge *b = enter();
    if (is_str(o)) return (Ssize)str_len(o);
    return refuse(b, "TypeError", "bad argument type for built-in operation");
}

Py_UCS4 PyUnicode_ReadChar(Object *o, Ssize i) {
    Bridge *b = enter();
    if (!is_str(o)) return (Py_UCS4)refuse(b, "TypeError", "bad argument type for built-in operation");
    if (i < 0 || (size_t)i >= str_len(o)) return (Py_UCS4)refuse(b, "IndexError", "string index out of range");
    return str_char(o, (size_t)i);
}

Py_UCS4 *PyUnicode_AsUCS4(Object *o, Py_UCS4 *out, Ssize len, int copy_null) {
    Bridge *b = enter();
    size_t n = str_len(o);
    if (len < (Ssize)n + (copy_null != 0)) {
        raise_msg(b, "SystemError", "string is longer than the buffer");
        return NULL;
    }
    for (size_t i = 0; i < n; i++) out[i] = str_char(o, i);
    if (copy_null != 0) out[n] = 0;
    return out;
}

Py_UCS4 *PyUnicode_AsUCS4Copy(Object *o) {
    Bridge *b = enter();
    size_t n = str_len(o);
    Py_UCS4 *out = heap_alloc(&b->heap, (n + 1) * 4);
    if (out == NULL) return no_memory(b), NULL;
    return PyUnicode_AsUCS4(o, out, (Ssize)n + 1, 1);
}

/* -1, 0 or 1 as `o` sorts before, equal to or after the ASCII `str`. */
int PyUnicode_CompareWithASCIIString(Object *o, const char *str) {
    size_t n = str_len(o), len = strlen(str);
    for (size_t i = 0; i < n && i < len; i++) {
        u32 a = str_char(o, i), c = (u8)str[i];
        if (a != c) return a < c ? -1 : 1;
    }
    return n == len ? 0 : n < len ? -1 : 1;
}

int PyUnicode_EqualToUTF8(Object *o, const char *str) {
    if (!is_str(o)) return 0;
    Ssize size = 0;
    const char *utf8 = PyUnicode_AsUTF8AndSize(o, &size);
    if (utf8 == NULL) return PyErr_Clear(), 0;
    return (size_t)size == strlen(str) && memcmp(utf8, str, (size_t)size) == 0;
}

/* An error and a smaller `a` both return -1, as CPython's do. */
int PyUnicode_Compare(Object *a, Object *b) {
    if (PyObject_RichCompareBool(a, b, Py_LT) != 0) return -1;
    int eq = PyObject_RichCompareBool(a, b, Py_EQ);
    return eq < 0 ? -1 : 1 - eq;
}

Object *PyUnicode_Concat(Object *a, Object *b) { return HELP("add", a, b); }
int PyUnicode_Contains(Object *container, Object *element) { return HELP_BOOL("contains", container, element); }
Object *PyUnicode_Format(Object *format, Object *args) { return HELP("format_str", format, args); }
Object *PyUnicode_Join(Object *sep, Object *seq) { return HELP("str_join", sep, seq); }

Object *PyUnicode_Split(Object *o, Object *sep, Ssize maxsplit) {
    OWNED m = PyLong_FromSsize_t(maxsplit);
    return m == NULL ? NULL : HELP("str_split", o, sep != NULL ? sep : Py_None, m);
}

Object *PyUnicode_Replace(Object *o, Object *old, Object *new, Ssize count) {
    OWNED c = PyLong_FromSsize_t(count);
    return c == NULL ? NULL : HELP("str_replace", o, old, new, c);
}

Object *PyUnicode_Substring(Object *o, Ssize start, Ssize end) { return get_slice(o, start, end); }

Ssize PyUnicode_Tailmatch(Object *o, Object *sub, Ssize start, Ssize end, int direction) {
    OWNED lo = PyLong_FromSsize_t(start);
    if (lo == NULL) return -1;
    OWNED hi = PyLong_FromSsize_t(end);
    return hi == NULL ? -1 : HELP_BOOL("tailmatch", o, sub, lo, hi, direction > 0 ? Py_True : Py_False);
}

Object *PyUnicode_FromObject(Object *o) {
    if (Py_TYPE(o) != &PyUnicode_Type) return HELP("str_exact", o);
    incref(o);
    return o;
}

/* An optional C string as an object, where NULL reads as None. */
static Object *optional(const char *text) { return text != NULL ? PyUnicode_FromString(text) : Py_None; }

/* Run the guest's `encode` or `decode` on `o` with optional encoding and error names. */
static Object *codec(const char *name, Object *o, const char *encoding, const char *errors) {
    OWNED e = optional(encoding);
    if (e == NULL) return NULL;
    OWNED r = optional(errors);
    return r == NULL ? NULL : HELP(name, o, e, r);
}

Object *PyUnicode_FromEncodedObject(Object *o, const char *encoding, const char *errors) {
    return codec("decode", o, encoding, errors);
}
Object *PyUnicode_AsEncodedString(Object *o, const char *encoding, const char *errors) {
    return codec("encode", o, encoding, errors);
}
Object *PyUnicode_AsUTF8String(Object *o) { return codec("encode", o, "utf-8", NULL); }
Object *PyUnicode_AsASCIIString(Object *o) { return codec("encode", o, "ascii", NULL); }
Object *PyUnicode_AsLatin1String(Object *o) { return codec("encode", o, "latin-1", NULL); }

Object *PyUnicode_Decode(const char *str, Ssize n, const char *encoding, const char *errors) {
    OWNED raw = PyBytes_FromStringAndSize(str, n);
    return raw == NULL ? NULL : codec("decode", raw, encoding, errors);
}

Object *PyUnicode_InternFromString(const char *str) { return PyUnicode_FromString(str); }
void PyUnicode_InternInPlace(Object **p) { (void)p; }

/* A character test of the guest for a code point past ASCII. */
static int char_test(Py_UCS4 cp, const char *name) {
    OWNED c = PyUnicode_FromOrdinal(cp < 0x10FFFF ? (int)cp : 0x10FFFF);
    if (c == NULL) return PyErr_Clear(), 0;
    OWNED n = PyUnicode_FromString(name);
    if (n == NULL) return PyErr_Clear(), 0;
    return quiet(HELP_BOOL("char_test", c, n));
}

static bool ascii_upper(Py_UCS4 cp) { return cp >= 'A' && cp <= 'Z'; }
static bool ascii_lower(Py_UCS4 cp) { return cp >= 'a' && cp <= 'z'; }
static bool ascii_digit(Py_UCS4 cp) { return cp >= '0' && cp <= '9'; }

int _PyUnicode_IsWhitespace(Py_UCS4 cp) { return cp < 0x80 ? _Py_ascii_whitespace[cp] : char_test(cp, "isspace"); }
int _PyUnicode_IsAlpha(Py_UCS4 cp) { return cp < 0x80 ? ascii_upper(cp) || ascii_lower(cp) : char_test(cp, "isalpha"); }
int _PyUnicode_IsDecimalDigit(Py_UCS4 cp) { return cp < 0x80 ? ascii_digit(cp) : char_test(cp, "isdecimal"); }
int _PyUnicode_IsDigit(Py_UCS4 cp) { return cp < 0x80 ? ascii_digit(cp) : char_test(cp, "isdigit"); }
int _PyUnicode_IsNumeric(Py_UCS4 cp) { return cp < 0x80 ? ascii_digit(cp) : char_test(cp, "isnumeric"); }
int _PyUnicode_IsLowercase(Py_UCS4 cp) { return cp < 0x80 ? ascii_lower(cp) : char_test(cp, "islower"); }
int _PyUnicode_IsUppercase(Py_UCS4 cp) { return cp < 0x80 ? ascii_upper(cp) : char_test(cp, "isupper"); }
int _PyUnicode_IsTitlecase(Py_UCS4 cp) { return cp < 0x80 ? ascii_upper(cp) : char_test(cp, "istitle"); }

Object *PyBytes_FromStringAndSize(const char *str, Ssize n) {
    Bridge *b = enter();
    if (n < 0) {
        raise_msg(b, "SystemError", "Negative size passed to PyBytes_FromStringAndSize");
        return NULL;
    }
    Object *o = new_bytes(b, (size_t)n, &PyBytes_Type, PENDING);
    if (o == NULL) return no_memory(b);
    if (str != NULL) memcpy(bytes_data(o), str, (size_t)n);
    return o;
}

Object *PyBytes_FromString(const char *str) { return PyBytes_FromStringAndSize(str, (Ssize)strlen(str)); }

Ssize PyBytes_Size(Object *o) {
    Bridge *b = enter();
    return has_bytes_layout(o) ? ((PyVarObject *)o)->ob_size : refuse(b, "TypeError", "expected bytes");
}

char *PyBytes_AsString(Object *o) {
    Bridge *b = enter();
    if (has_bytes_layout(o)) return bytes_data(o);
    raise_fmt(b, "TypeError", "expected bytes, %s found", Py_TYPE(o)->tp_name);
    return NULL;
}

int PyBytes_AsStringAndSize(Object *o, char **out, Ssize *len) {
    char *p = PyBytes_AsString(o);
    if (p == NULL) return -1;
    Ssize n = ((PyVarObject *)o)->ob_size;
    if (len != NULL) *len = n;
    else if (memchr(p, 0, (size_t)n) != NULL) return refuse(get(), "ValueError", "embedded null byte");
    *out = p;
    return 0;
}

void PyBytes_Concat(Object **p, Object *w) {
    Object *a = *p;
    if (a == NULL) return;
    Object *r = w != NULL ? HELP("add", a, w) : NULL;
    decref(a);
    *p = r;
}

void PyBytes_ConcatAndDel(Object **p, Object *w) {
    PyBytes_Concat(p, w);
    if (w != NULL) decref(w);
}

/* Make the helper's result the twin of `o`. A retry after a collection finds the fields filled. */
static Err adopt_twin(Bridge *b, Object *o) {
    Value made = value_of(b, RESULT_SLOT);
    if (!px_is_str(VM(b), made)) return px_raise(VM(b), "SystemError", "str.__new__ returned no string");
    if (Py_TYPE(o)->tp_basicsize < (Ssize)sizeof(PyUnicodeObject)) {
        return px_raise(VM(b), "SystemError", "a str subclass is smaller than str");
    }
    if (state_bits(o) == 0 && !fill_str(b, o, guest_str_mirror(b, made, &PyUnicode_Type))) return memory_error(b);
    return bind_twin(b, o, made);
}

/* `tp_new` of str. str itself and a guest subclass build the value through a call. A C subclass, such as
 * numpy's `str_`, receives the struct its `tp_alloc` returns as the twin of the instance `str.__new__`
 * makes, with the string's fields filled as CPython fills a subclass's, so its C fields and the string
 * stand for one value. */
Object *zembed_str_new(Type *subtype, Object *args, Object *kwargs) {
    Bridge *b = enter();
    TEMPS(b);
    Object *call_args[] = {(Object *)&PyUnicode_Type, (Object *)subtype, args ? args : Py_None, kwargs ? kwargs : Py_None};
    if (!is_c_type(b, subtype)) return call_helper(b, "subclass_new", call_args, 4);
    if (!call_helper_slot(b, "subclass_new", call_args, 4)) return NULL;
    Object *o = (Object *)CALL2(subtype->tp_alloc ? subtype->tp_alloc : PyType_GenericAlloc, subtype, 0);
    if (o != NULL && !GUEST(b, adopt_twin(b, o))) {
        decref(o);
        o = NULL;
    }
    set_value(b, RESULT_SLOT, NONE);
    return o;
}
