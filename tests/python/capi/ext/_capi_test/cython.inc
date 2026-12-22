/* The C API functions that Cython's generated modules call beyond numpy's core. */

static PyObject *sets(PyObject *module, PyObject *items) {
    (void)module;
    PyObject *s = PySet_New(items);
    if (!s)
        return NULL;
    PyObject *one = PyLong_FromLong(1), *nine = PyLong_FromLong(9);
    int added = PySet_Add(s, nine);
    /* A tuple key stays one argument of `add`. */
    PyObject *pair = PyTuple_Pack(2, one, nine);
    if (!pair || PySet_Add(s, pair) < 0) {
        Py_XDECREF(pair);
        Py_DECREF(s);
        return NULL;
    }
    Py_DECREF(pair);
    int had = PySet_Contains(s, one);
    int gone = PySet_Discard(s, one);
    int again = PySet_Discard(s, one);
    Py_ssize_t size = PySet_Size(s);
    PyObject *frozen = PyFrozenSet_New(s);
    /* Cython fills a new frozenset of constants in place. */
    if (!frozen || PySet_Add(frozen, one) < 0) {
        Py_DECREF(s);
        Py_XDECREF(frozen);
        return NULL;
    }
    Py_DECREF(one);
    Py_DECREF(nine);
    PyObject *r = Py_BuildValue("(iiiinNN)", added, had, gone, again, size, s, frozen);
    return r;
}

static PyObject *weakrefs(PyObject *module, PyObject *target) {
    (void)module;
    PyObject *ref = PyWeakref_NewRef(target, NULL);
    if (!ref)
        return NULL;
    PyObject *alive = NULL;
    int found = PyWeakref_GetRef(ref, &alive);
    PyObject *r = Py_BuildValue("(iO)", found, alive == target ? Py_True : Py_False);
    Py_XDECREF(alive);
    Py_DECREF(ref);
    return r;
}

static PyObject *doubles(PyObject *module, PyObject *arg) {
    (void)module;
    double v = PyFloat_AsDouble(arg);
    if (v == -1.0 && PyErr_Occurred())
        return NULL;
    char *r = PyOS_double_to_string(v, 'r', 0, 0, NULL);
    char *f = PyOS_double_to_string(v, 'f', 2, Py_DTSF_SIGN, NULL);
    char *g = PyOS_double_to_string(v, 'g', 12, Py_DTSF_ADD_DOT_0, NULL);
    PyObject *out = r && f && g ? Py_BuildValue("(sss)", r, f, g) : NULL;
    PyMem_Free(r);
    PyMem_Free(f);
    PyMem_Free(g);
    return out;
}

static PyObject *strings(PyObject *module, PyObject *s) {
    (void)module;
    PyObject *sub = PyUnicode_FromString("an");
    Py_ssize_t find = PyUnicode_Find(s, sub, 0, PyUnicode_GetLength(s), 1);
    Py_ssize_t rfind = PyUnicode_Find(s, sub, 0, PyUnicode_GetLength(s), -1);
    Py_DECREF(sub);
    Py_ssize_t ch = PyUnicode_FindChar(s, 'a', 2, PyUnicode_GetLength(s), 1);
    Py_ssize_t rch = PyUnicode_FindChar(s, 'a', 0, -1, -1);
    wchar_t wide[] = {0x3b1, 0x3b2, 'c', 0};
    PyObject *w = PyUnicode_FromWideChar(wide, -1);
    PyObject *ascii = PyUnicode_DecodeASCII("plain", 5, NULL);
    PyObject *local = PyUnicode_DecodeLocale("caf\xc3\xa9", NULL);
    PyObject *back = local ? PyUnicode_EncodeLocale(local, NULL) : NULL;
    return Py_BuildValue("(nnnnNNNN)", find, rfind, ch, rch, w, ascii, local, back);
}

static PyObject *imports(PyObject *module, PyObject *name) {
    (void)module;
    PyObject *got = PyImport_GetModule(name);
    if (!got && PyErr_Occurred())
        return NULL;
    PyObject *missing_name = PyUnicode_FromString("no_such_module_here");
    PyObject *missing = PyImport_GetModule(missing_name);
    Py_DECREF(missing_name);
    PyObject *made = PyImport_AddModuleRef("_capi_made");
    PyObject *same = PyImport_AddModuleRef("_capi_made");
    PyObject *fromlist = Py_BuildValue("(s)", "join");
    PyObject *path = PyImport_ImportModuleLevelObject(name, NULL, NULL, fromlist, 0);
    Py_DECREF(fromlist);
    PyObject *modules = PyImport_GetModuleDict();
    PyObject *r = Py_BuildValue("(OOOOOO)", got ? Py_True : Py_False,
                                missing ? Py_True : Py_False, made == same ? Py_True : Py_False,
                                path ? path : Py_None,
                                modules && PyDict_Check(modules) ? Py_True : Py_False,
                                made ? made : Py_None);
    Py_XDECREF(got);
    Py_XDECREF(made);
    Py_XDECREF(same);
    Py_XDECREF(path);
    return r;
}

/* Saves the handled exception, replaces it, reads it back and restores it, as Cython's
   try statements do. */
static PyObject *exc_info(PyObject *module, PyObject *replacement) {
    (void)module;
    PyObject *t, *v, *tb;
    PyErr_GetExcInfo(&t, &v, &tb);
    PyObject *saved = v ? Py_NewRef(v) : Py_NewRef(Py_None);
    PyErr_SetHandledException(replacement);
    PyObject *now = PyErr_GetHandledException();
    PyObject *args = now ? PyException_GetArgs(now) : NULL;
    if (now)
        PyException_SetArgs(now, args);
    PyObject *trace = now ? PyException_GetTraceback(now) : NULL;
    PyErr_SetExcInfo(t, v, tb);
    PyObject *after = PyErr_GetHandledException();
    PyObject *r = Py_BuildValue("(NOOOO)", saved, args ? args : Py_None,
                                trace ? Py_True : Py_False, after ? after : Py_None,
                                now == replacement ? Py_True : Py_False);
    Py_XDECREF(now);
    Py_XDECREF(args);
    Py_XDECREF(trace);
    Py_XDECREF(after);
    return r;
}

static PyObject *bound_twice(PyObject *self, PyObject *arg) {
    return Py_BuildValue("(OO)", self ? self : Py_None, arg);
}

static PyMethodDef bound_def = {"bound_twice", bound_twice, METH_O, NULL};

static PyObject *methods(PyObject *module, PyObject *self) {
    (void)module;
    PyObject *name = PyUnicode_FromString("_capi_test");
    PyObject *f = PyCMethod_New(&bound_def, self, name, NULL);
    Py_DECREF(name);
    if (!f)
        return NULL;
    int same = PyCFunction_GetFunction(f) == (PyCFunction)bound_twice;
    return Py_BuildValue("(Ni)", f, same);
}

static PyObject *keywords(PyObject *module, PyObject *kwargs) {
    (void)module;
    int ok = PyArg_ValidateKeywordArguments(kwargs);
    if (!ok)
        return NULL;
    PyThread_type_lock lock = PyThread_allocate_lock();
    int first = PyThread_acquire_lock(lock, 1);
    int second = PyThread_acquire_lock(lock, 0);
    PyThread_release_lock(lock);
    int third = PyThread_acquire_lock(lock, 0);
    PyThread_free_lock(lock);
    return Py_BuildValue("(iiii)", ok, first, second, third);
}

static PyObject *evaluate(PyObject *module, PyObject *source) {
    (void)module;
    const char *text = PyUnicode_AsUTF8(source);
    if (!text)
        return NULL;
    PyObject *code = Py_CompileString(text, "<capi>", Py_eval_input);
    if (!code)
        return NULL;
    PyObject *globals = PyDict_New();
    PyObject *r = PyEval_EvalCode(code, globals, globals);
    Py_DECREF(globals);
    Py_DECREF(code);
    return r;
}

/* Creates class `Level(base)` with members LOW and HIGH as Cython does: the metaclass is
   the base's type, whose __prepare__ makes the namespace the call receives. */
static PyObject *make_class(PyObject *module, PyObject *base) {
    (void)module;
    PyObject *meta = (PyObject *)Py_TYPE(base);
    PyObject *bases = PyTuple_Pack(1, base);
    PyObject *name = PyUnicode_FromString("Level");
    PyObject *prepare = bases && name ? PyObject_GetAttrString(meta, "__prepare__") : NULL;
    PyObject *ns = prepare ? PyObject_CallFunctionObjArgs(prepare, name, bases, NULL) : NULL;
    PyObject *low = PyLong_FromLong(1), *high = PyLong_FromLong(5);
    PyObject *low_key = PyUnicode_FromString("LOW"), *high_key = PyUnicode_FromString("HIGH");
    PyObject *cls = NULL;
    if (ns && PyObject_SetItem(ns, low_key, low) == 0 &&
        PyObject_SetItem(ns, high_key, high) == 0)
        cls = PyObject_CallFunctionObjArgs(meta, name, bases, ns, NULL);
    Py_XDECREF(low_key);
    Py_XDECREF(high_key);
    Py_XDECREF(low);
    Py_XDECREF(high);
    Py_XDECREF(ns);
    Py_XDECREF(prepare);
    Py_XDECREF(name);
    Py_XDECREF(bases);
    return cls;
}

/* An error with the traceback entry that Cython's limited API adds: the frame of compiled
   `_getframe()` code, then the exception fetched with its traceback, which Cython releases
   without a check. */
static PyObject *traceback_here(PyObject *module, PyObject *filename) {
    (void)module;
    PyObject *code = Py_CompileString("_getframe()", PyUnicode_AsUTF8(filename), Py_eval_input);
    PyObject *d = code ? PyDict_New() : NULL;
    if (!d || PyDict_SetItemString(d, "_getframe", PySys_GetObject("_getframe")) < 0) {
        Py_XDECREF(code);
        Py_XDECREF(d);
        return NULL;
    }
    PyObject *frame = PyEval_EvalCode(code, d, d);
    Py_DECREF(code);
    Py_DECREF(d);
    if (!frame)
        return NULL;
    PyErr_SetString(PyExc_ValueError, "parse failed");
    PyTraceBack_Here((PyFrameObject *)frame);
    Py_DECREF(frame);
    PyObject *exc = PyErr_GetRaisedException();
    PyObject *tb = PyException_GetTraceback(exc);
    if (!tb) {
        Py_DECREF(exc);
        Py_RETURN_NONE;
    }
    PyObject *r = Py_BuildValue("(NN)", exc, tb);
    return r;
}

#define CYTHON_METHODS                                  \
    {"traceback_here", traceback_here, METH_O, NULL},   \
    {"make_class", make_class, METH_O, NULL},           \
    {"sets", sets, METH_O, NULL},                       \
    {"weakrefs", weakrefs, METH_O, NULL},               \
    {"doubles", doubles, METH_O, NULL},                 \
    {"strings", strings, METH_O, NULL},                 \
    {"imports", imports, METH_O, NULL},                 \
    {"exc_info", exc_info, METH_O, NULL},               \
    {"methods", methods, METH_O, NULL},                 \
    {"keywords", keywords, METH_O, NULL},               \
    {"evaluate", evaluate, METH_O, NULL},
