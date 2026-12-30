/* The buffer protocol of the C API, from src/python/capi/api_buffer.zig. A C type exports its memory
 * through `tp_as_buffer`, and a bytes object exports its bytes read-only. A bytearray exports the C copy
 * its mirror holds (`sync_byte_array`), since the guest's bytes move with each collection, so C's writes
 * through the export never reach the guest. Other guest objects export nothing. */

/* Fill `view` with `len` contiguous bytes at `buf` that `obj` owns, as one dimension of unsigned
 * bytes. */
int PyBuffer_FillInfo(Py_buffer *view, Object *o, void *buf, Ssize len, int readonly, int flags) {
    if (view == NULL) {
        raise_msg(enter(), "BufferError", "PyBuffer_FillInfo: view==NULL argument is obsolete");
        return -1;
    }
    if ((flags & PyBUF_WRITABLE) != 0 && readonly != 0) {
        raise_msg(enter(), "BufferError", "Object is not writable.");
        return -1;
    }
    assert(len >= 0);
    if (o != NULL) incref(o);
    *view = (Py_buffer){
        .buf = buf, .obj = o, .len = len, .itemsize = 1, .readonly = readonly, .ndim = 1,
        .format = (flags & PyBUF_FORMAT) != 0 ? "B" : NULL,
        .shape = (flags & PyBUF_ND) != 0 ? &view->len : NULL,
        .strides = (flags & PyBUF_STRIDES) == PyBUF_STRIDES ? &view->itemsize : NULL,
    };
    return 0;
}

/* The bytes of an empty bytearray, which C may read but never write. */
static char empty_bytes[1];
static char *start_of(PyByteArrayObject *ba) { return ba->ob_start != NULL ? ba->ob_start : empty_bytes; }

/* `o` as a bytearray mirror, or NULL for any other object. */
static PyByteArrayObject *byte_array(Object *o) {
    Bridge *b = enter();
    if (!contains(&b->heap, o)) return NULL;
    const Header *hd = header(&b->heap, o);
    return hd->kind == MIRROR && shape_of(hd) == SHAPE_BYTEARRAY ? (PyByteArrayObject *)o : NULL;
}

static bool has_bytes_layout(Object *o) { return Py_TYPE(o) != NULL && (Py_TYPE(o)->tp_flags & Py_TPFLAGS_BYTES_SUBCLASS) != 0; }

static int no_buffer(Object *o) {
    const char *name = Py_TYPE(o) != NULL ? Py_TYPE(o)->tp_name : "NULL";
    raise_fmt(enter(), "TypeError", "a bytes-like object is required, not '%s'", name);
    return -1;
}

int PyObject_GetBuffer(Object *o, Py_buffer *view, int flags) {
    Type *ty = Py_TYPE(o);
    if (ty == NULL) return no_buffer(o);
    if (ty->tp_as_buffer != NULL && ty->tp_as_buffer->bf_getbuffer != NULL) {
        return (int)CALL3(ty->tp_as_buffer->bf_getbuffer, o, view, flags);
    }
    if (has_bytes_layout(o)) return PyBuffer_FillInfo(view, o, bytes_data(o), ((PyVarObject *)o)->ob_size, 1, flags);
    PyByteArrayObject *ba = byte_array(o);
    if (ba == NULL) return no_buffer(o);
    if (PyBuffer_FillInfo(view, o, start_of(ba), ba->ob_base.ob_size, 0, flags) < 0) return -1;
    ba->ob_exports += 1;
    return 0;
}

char *PyByteArray_AsString(Object *o) {
    PyByteArrayObject *ba = byte_array(o);
    if (ba != NULL) return start_of(ba);
    raise_msg(enter(), "TypeError", "expected a bytearray");
    return NULL;
}

Ssize PyByteArray_Size(Object *o) {
    PyByteArrayObject *ba = byte_array(o);
    if (ba != NULL) return ba->ob_base.ob_size;
    raise_msg(enter(), "TypeError", "expected a bytearray");
    return -1;
}

int PyObject_CheckBuffer(Object *o) {
    Type *ty = Py_TYPE(o);
    if (ty == NULL) return 0;
    if (has_bytes_layout(o) || byte_array(o) != NULL) return 1;
    return ty->tp_as_buffer != NULL && ty->tp_as_buffer->bf_getbuffer != NULL;
}

void PyBuffer_Release(Py_buffer *view) {
    Object *o = view->obj;
    if (o == NULL) return;
    PyByteArrayObject *ba = byte_array(o);
    if (ba != NULL) {
        assert(ba->ob_exports > 0);
        ba->ob_exports -= 1;
    }
    Type *ty = Py_TYPE(o);
    if (ty != NULL && ty->tp_as_buffer != NULL && ty->tp_as_buffer->bf_releasebuffer != NULL) {
        CALL_VOID2(ty->tp_as_buffer->bf_releasebuffer, o, view);
    }
    view->obj = NULL;
    decref(o);
}

int PyBuffer_IsContiguous(const Py_buffer *view, char order) {
    (void)order;
    return view->strides == NULL || view->ndim <= 1;
}
