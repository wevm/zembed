"""The Python half of the builtins. The machine runs this module once at init. Natives call
its underscore helpers for the slow paths of the data model, and `_export` installs the
public names in the builtins module."""


def _export(f):
    setattr(_B, f.__name__, f)
    return f


# The descriptors `type.__new__` puts in a class that adds an instance dict or weak
# references, one of each shared by every such class, as CPython's are.
_dict_descr = _native.getset_new("__dict__", object, _native.instance_dict,
                                 _native.instance_dict_set, _native.instance_dict_del)
_weakref_descr = _native.getset_new("__weakref__", object, _native.instance_weakref, None, None)


# Classes.

def _f():
    pass


def _resolve_bases(bases):
    out = []
    changed = False
    for b in bases:
        if isinstance(b, type):
            out.append(b)
            continue
        m = getattr(b, "__mro_entries__", None)
        if m is None:
            out.append(b)
            continue
        new = m(bases)
        if not isinstance(new, tuple):
            raise TypeError("__mro_entries__ must return a tuple")
        out.extend(new)
        changed = True
    if not changed:
        return bases
    return tuple(out)


def _calculate_meta(meta, bases):
    winner = meta
    for b in bases:
        bm = type(b)
        if issubclass(winner, bm):
            continue
        if issubclass(bm, winner):
            winner = bm
            continue
        raise TypeError("metaclass conflict: the metaclass of a derived class must be a "
                        "(non-strict) subclass of the metaclasses of all its bases")
    return winner


def __build_class__(func, name, *bases, metaclass=None, **kwds):
    if type(func) is not _function_type:
        raise TypeError("__build_class__: func must be a function")
    if not isinstance(name, str):
        raise TypeError("__build_class__: name is not a string")
    orig_bases = bases
    bases = _resolve_bases(bases)
    if metaclass is None:
        meta = type(bases[0]) if bases else type
        is_class = True
    else:
        meta = metaclass
        is_class = isinstance(meta, type)
    if is_class:
        meta = _calculate_meta(meta, bases)
    prepare = getattr(meta, "__prepare__", None)
    if prepare is not None:
        ns = prepare(name, bases, **kwds)
    else:
        ns = {}
    _native.class_body(func, ns)
    if bases is not orig_bases:
        ns["__orig_bases__"] = orig_bases
    return meta(name, bases, ns, **kwds)


def _class_hooks(cls):
    return _class_hooks_kw(cls, None)


def _class_hooks_kw(cls, kw):
    # CPython's `type_new_set_names` walks a copy, so a hook may change the class dict.
    for k, v in list(_native.class_dict(cls).items()):
        f = _lookup(type(v), "__set_name__", _MISSING)
        if f is not _MISSING:
            try:
                f(v, cls, k)
            except BaseException as e:
                e.add_note("Error calling __set_name__ on '%s' instance '%s' in '%s'" % (_tname(v), k, cls.__name__))
                raise
    sup = super(cls, cls).__init_subclass__
    if kw:
        sup(**kw)
    else:
        sup()
    return cls


def _type_call(cls, args, kwargs):
    new = cls.__new__
    if kwargs is None:
        kwargs = {}
    obj = new(cls, *args, **kwargs)
    if not isinstance(obj, cls):
        return obj
    init = _lookup(type(obj), "__init__", _MISSING)
    if init is not _MISSING and init is not _object_init:
        r = _call_dunder(init, obj, *args, **kwargs)
        if r is not None:
            raise TypeError("__init__() should return None, not '%s'" % _tname(r))
    return obj



def _tname(o):
    return _native.tp_name(type(o))


def _tfull(o):
    # The fully qualified name of CPython's %T, which leaves out builtins and __main__.
    t = type(o)
    m = t.__module__
    if m in ("builtins", "__main__") or not isinstance(m, str):
        return t.__qualname__
    return "%s.%s" % (m, t.__qualname__)


def _exc_line(e):
    t = type(e)
    name = t.__qualname__
    mod = t.__module__
    if mod not in ("builtins", "__main__") and isinstance(mod, str):
        name = mod + "." + name
    if isinstance(e, SyntaxError) and len(e.args) == 2:
        msg = e.args[0]
    else:
        try:
            msg = str(e)
        except BaseException:
            msg = "<exception str() failed>"
    if msg:
        return name + ": " + msg
    return name


def _format_tb(e, out):
    tb = e.__traceback__
    entries = _native.traceback_entries(tb)
    shown = []
    for filename, line, name in entries:
        if filename == "<prelude>":
            continue
        shown.append((filename, line, name))
    if not shown:
        shown = entries
    if shown:
        out.append("Traceback (most recent call last):\n")
        for filename, line, name in shown:
            out.append('  File "%s", line %d, in %s\n' % (filename, line, name))
    if isinstance(e, SyntaxError) and len(e.args) == 2:
        details = e.args[1]
        if isinstance(details, tuple) and len(details) >= 4:
            out.append('  File "%s", line %s\n' % (details[0], details[1]))
            text = details[3]
            if text:
                out.append("    " + text.strip() + "\n")
    out.append(_exc_line(e) + "\n")
    notes = e.__dict__.get("__notes__") if hasattr(e, "__dict__") else None
    if isinstance(notes, list):
        for n in notes:
            out.append(str(n) + "\n")


def _format_chain(e, out, seen):
    seen.append(e)
    cause = e.__cause__
    ctx = e.__context__
    if cause is not None and not _in(cause, seen):
        _format_chain(cause, out, seen)
        out.append("\nThe above exception was the direct cause of the following exception:\n\n")
    elif ctx is not None and not e.__suppress_context__ and not _in(ctx, seen):
        _format_chain(ctx, out, seen)
        out.append("\nDuring handling of the above exception, another exception occurred:\n\n")
    _format_tb(e, out)


def _in(x, items):
    for i in items:
        if i is x:
            return True
    return False


def _report(e):
    out = []
    try:
        _format_chain(e, out, [])
    except BaseException as inner:
        out.append(type(e).__name__ + "\n")
    try:
        sys.stdout.flush()
    except BaseException:
        pass
    _native.write(2, "".join(out))


def _exit_hooks():
    # The end of the run, as CPython's finalization: `threading._shutdown` runs its atexit
    # calls and waits for the threads that are not daemons, then the atexit callbacks run.
    mods = sys.modules
    threading = mods.get("threading")
    if threading is not None:
        try:
            threading._shutdown()
        except BaseException as e:
            out = ["Exception ignored on threading shutdown:\n"]
            _format_chain(e, out, [])
            _native.write(2, "".join(out))
    atexit = mods.get("atexit")
    if atexit is not None:
        try:
            atexit._run_exitfuncs()
        except BaseException:
            pass


def _report_exit(code):
    try:
        sys.stdout.flush()
    except BaseException:
        pass
    _native.write(2, str(code) + "\n")


def _print(args, sep, end, file):
    if sep is None:
        sep = " "
    elif not isinstance(sep, str):
        raise TypeError("sep must be None or a string, not " + _tname(sep))
    if end is None:
        end = "\n"
    elif not isinstance(end, str):
        raise TypeError("end must be None or a string, not " + _tname(end))
    if file is None:
        file = sys.stdout
        if file is None:
            return
    write = file.write
    first = True
    for a in args:
        if not first:
            write(sep)
        first = False
        write(str(a))
    write(end)


# Operators.

_BIN = (
    ("__add__", "__radd__", "__iadd__", "+"),
    ("__sub__", "__rsub__", "__isub__", "-"),
    ("__mul__", "__rmul__", "__imul__", "*"),
    ("__matmul__", "__rmatmul__", "__imatmul__", "@"),
    ("__truediv__", "__rtruediv__", "__itruediv__", "/"),
    ("__floordiv__", "__rfloordiv__", "__ifloordiv__", "//"),
    ("__mod__", "__rmod__", "__imod__", "%"),
    ("__pow__", "__rpow__", "__ipow__", "**"),
    ("__lshift__", "__rlshift__", "__ilshift__", "<<"),
    ("__rshift__", "__rrshift__", "__irshift__", ">>"),
    ("__or__", "__ror__", "__ior__", "|"),
    ("__xor__", "__rxor__", "__ixor__", "^"),
    ("__and__", "__rand__", "__iand__", "&"),
)


def _call_dunder(f, obj, /, *args, **kwargs):
    # Class attributes found by `_lookup` bind as an instance attribute would.
    t = type(f)
    if t is _function_type or t is _method_descriptor_type:
        return f(obj, *args, **kwargs)
    if t is staticmethod:
        return f.__func__(*args, **kwargs)
    if t is classmethod:
        return f.__func__(type(obj), *args, **kwargs)
    get = _lookup(t, "__get__", _MISSING)
    if get is not _MISSING:
        return get(f, obj, type(obj))(*args, **kwargs)
    return f(*args, **kwargs)


def _binary_first(f, x, y, a, b, op, inplace, stage):
    # `ops.binary` found `f` as the protocol's first plain method, at `stage` of `_binary`.
    r = f(x, y)
    if r is NotImplemented:
        return _binary(a, b, op, inplace, stage)
    return r


def _binary(a, b, op, inplace, stage=0):
    # Stages up to `stage` already ran and returned NotImplemented: 1 is the inplace method,
    # 2 a subclass's reflected method and 3 the left operand's method.
    name, rname, iname, sym = _BIN[op]
    ta = type(a)
    tb = type(b)
    if inplace and stage < 1:
        f = _lookup(ta, iname, _MISSING)
        if f is not _MISSING and f is not None:
            r = _call_dunder(f, a, b)
            if r is not NotImplemented:
                return r
    fa = _lookup(ta, name, _MISSING)
    fb = _MISSING
    if tb is not ta:
        fb = _lookup(tb, rname, _MISSING)
        if fb is not _MISSING and fb is _lookup(ta, rname, _MISSING):
            fb = _MISSING
    if fb is not _MISSING and fb is not None and issubclass(tb, ta):
        if stage < 2:
            r = _call_dunder(fb, b, a)
            if r is not NotImplemented:
                return r
        fb = _MISSING
    if fa is not _MISSING and fa is not None and stage < 3:
        r = _call_dunder(fa, a, b)
        if r is not NotImplemented:
            return r
    if fb is not _MISSING and fb is not None:
        r = _call_dunder(fb, b, a)
        if r is not NotImplemented:
            return r
    if op == 2 or op == 6:
        pass
    if inplace:
        sym = sym + "="
    elif op == 7:
        sym = "** or pow()"
    if op == 9 and ta is _builtin_type and getattr(a, "__name__", "") == "print":
        raise TypeError("unsupported operand type(s) for >>: 'builtin_function_or_method' and '%s'. "
                        "Did you mean \"print(<message>, file=<output_stream>)\"?" % tb.__name__)
    raise TypeError("unsupported operand type(s) for %s: '%s' and '%s'" % (sym, _native.tp_name(ta), _native.tp_name(tb)))


_CMP = (
    ("__lt__", "__gt__", "<"),
    ("__le__", "__ge__", "<="),
    ("__eq__", "__eq__", "=="),
    ("__ne__", "__ne__", "!="),
    ("__gt__", "__lt__", ">"),
    ("__ge__", "__le__", ">="),
)


def _compare_first(f, x, y, a, b, op, stage):
    # `ops.compare` found `f` as the protocol's first plain method, at `stage` of `_compare`.
    r = f(x, y)
    if r is NotImplemented:
        return _compare(a, b, op, stage)
    return r


def _compare(a, b, op, stage=0):
    # Stages up to `stage` already ran and returned NotImplemented: 1 is a subclass's
    # reflected method, 2 the left operand's method and 3 the reflected method.
    name, rname, sym = _CMP[op]
    ta = type(a)
    tb = type(b)
    checked = False
    if ta is not tb and issubclass(tb, ta):
        f = _lookup(tb, rname, _MISSING)
        if f is not _MISSING and f is not None:
            checked = True
            if stage < 1:
                r = _call_dunder(f, b, a)
                if r is not NotImplemented:
                    return r
    f = _lookup(ta, name, _MISSING)
    if f is not _MISSING and f is not None and stage < 2:
        r = _call_dunder(f, a, b)
        if r is not NotImplemented:
            return r
    if not checked and stage < 3:
        f = _lookup(tb, rname, _MISSING)
        if f is not _MISSING and f is not None:
            r = _call_dunder(f, b, a)
            if r is not NotImplemented:
                return r
    if op == 2:
        return a is b
    if op == 3:
        return a is not b
    raise TypeError("'%s' not supported between instances of '%s' and '%s'" % (sym, ta.__name__, tb.__name__))


def _ne_from_eq(a, b):
    f = _lookup(type(a), "__eq__", _MISSING)
    r = _call_dunder(f, a, b)
    if r is NotImplemented:
        return r
    return not r


_UNARY = (("__neg__", "-"), ("__pos__", "+"), ("__invert__", "~"))


def _unary(v, op):
    name, sym = _UNARY[op]
    f = _lookup(type(v), name, _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("bad operand type for unary %s: '%s'" % (sym, _tname(v)))
    return _call_dunder(f, v)


def _truth(v):
    t = type(v)
    f = _lookup(t, "__bool__", _MISSING)
    if f is not _MISSING and f is not None:
        r = f(v) if type(f) is _function_type else _call_dunder(f, v)
        if type(r) is not bool:
            raise TypeError("__bool__ should return bool, returned " + _tname(r))
        return r
    f = _lookup(t, "__len__", _MISSING)
    if f is not _MISSING and f is not None:
        return _len(v) != 0
    return True


def _not(v):
    if _truth(v):
        return False
    return True


def _index(v):
    if type(v) is int:
        return v
    if isinstance(v, int):
        return int.__index__(v)
    f = _lookup(type(v), "__index__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("'%s' object cannot be interpreted as an integer" % _tname(v))
    r = _call_dunder(f, v)
    if not isinstance(r, int):
        raise TypeError("__index__ returned non-int (type %s)" % _tname(r))
    return r


def _len(v):
    f = _lookup(type(v), "__len__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("object of type '%s' has no len()" % _tname(v))
    n = _call_dunder(f, v)
    if not isinstance(n, int):
        f = _lookup(type(n), "__index__", _MISSING)
        if f is _MISSING:
            raise TypeError("'%s' object cannot be interpreted as an integer" % _tname(n))
        n = _index(n)
    if n < 0:
        raise ValueError("__len__() should return >= 0")
    return int(n)


def _repr(v):
    f = _lookup(type(v), "__repr__", _MISSING)
    r = _call_dunder(f, v)
    if not isinstance(r, str):
        raise TypeError("__repr__ returned non-string (type %s)" % _tname(r))
    return r


def _str_of(v):
    f = _lookup(type(v), "__str__", _MISSING)
    if f is _MISSING:
        f = _lookup(type(v), "__repr__", _MISSING)
    r = _call_dunder(f, v)
    if not isinstance(r, str):
        raise TypeError("__str__ returned non-string (type %s)" % _tname(r))
    return r


def _str_slow(cls, x):
    # `str(x)` returns what `__str__` returns, a subclass included, as CPython's does. A
    # subclass of str starts from an exact copy.
    r = _str_of(x)
    if cls is str:
        return r
    return str.__new__(cls, r if type(r) is str else str.__str__(r))


def _hash_slow(v):
    # `_hash` (`_native.hash_call`) calls a Python `__hash__` itself and leaves the rest here.
    f = _lookup(type(v), "__hash__", _MISSING)
    if f is None or f is _MISSING:
        raise TypeError("unhashable type: '%s'" % _tname(v))
    r = f(v) if type(f) is _function_type else _call_dunder(f, v)
    return _hash_result(r)


def _hash_result(r):
    h = _native.hash_int(r)
    if h is not None:
        return h
    if not isinstance(r, int):
        raise TypeError("__hash__ method should return an integer")
    # A result that fits a machine word is the hash, as CPython's `slot_tp_hash` takes it.
    if -0x8000000000000000 <= r <= 0x7FFFFFFFFFFFFFFF:
        return -2 if r == -1 else int(r)
    return int.__hash__(r)


def _hash_tuple(t):
    # CPython's tuple hash: xxHash's lane mixing over the item hashes.
    acc = 0x27D4EB2F165667C5
    for x in t:
        lane = hash(x) & _M64
        acc = (acc + lane * 0xC2B2AE3D27D4EB4F) & _M64
        acc = ((acc << 31) | (acc >> 33)) & _M64
        acc = (acc * 0x9E3779B185EBCA87) & _M64
    acc = (acc + (len(t) ^ (0x27D4EB2F165667C5 ^ 3527539))) & _M64
    if acc == _M64:
        return 1546275796
    if acc >= 1 << 63:
        acc -= 1 << 64
    return acc


def _mapping_only(t):
    # The C API bridge marks a C type whose __getitem__ is a mapping's subscript alone.
    for k in t.__mro__:
        d = _native.class_dict(k)
        if "__getitem__" in d:
            return "__zembed_mapping__" in d
    return False


def _iter(v):
    t = type(v)
    f = _lookup(t, "__iter__", _MISSING)
    if f is None:
        raise TypeError("'%s' object is not iterable" % _native.tp_name(t))
    if f is _MISSING:
        g = _lookup(t, "__getitem__", _MISSING)
        if g is _MISSING or g is None or _mapping_only(t):
            raise TypeError("'%s' object is not iterable" % _native.tp_name(t))
        return _SeqIter(v)
    r = _call_dunder(f, v)
    if _lookup(type(r), "__next__", _MISSING) is _MISSING:
        raise TypeError("iter() returned non-iterator of type '%s'" % _tname(r))
    return r


def _next(it):
    f = _lookup(type(it), "__next__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("'%s' object is not an iterator" % _tname(it))
    return _call_dunder(f, it)


def _next_default(it, default):
    f = _lookup(type(it), "__next__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("'%s' object is not an iterator" % _tname(it))
    try:
        return _call_dunder(f, it)
    except StopIteration:
        return default






def _callable_iterator(f, sentinel):
    if not callable(f):
        raise TypeError("iter(v, w): v must be callable")
    return _CallableIter(f, sentinel)


def _getitem(o, k):
    if isinstance(o, type):
        g = _lookup(o, "__class_getitem__", _MISSING)
        if g is not _MISSING:
            return getattr(o, "__class_getitem__")(k)
        f = _lookup(type(o), "__getitem__", _MISSING)
        if f is not _MISSING:
            return _call_dunder(f, o, k)
        raise TypeError("type '%s' is not subscriptable" % o.__name__)
    f = _lookup(type(o), "__getitem__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("'%s' object is not subscriptable" % _tname(o))
    return _call_dunder(f, o, k)


def _setitem(o, k, v):
    f = _lookup(type(o), "__setitem__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("'%s' object does not support item assignment" % _tname(o))
    _call_dunder(f, o, k, v)


def _delitem(o, k):
    f = _lookup(type(o), "__delitem__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("'%s' object doesn't support item deletion" % _tname(o))
    _call_dunder(f, o, k)


def _contains(c, item):
    f = _lookup(type(c), "__contains__", _MISSING)
    if f is not _MISSING and f is not None:
        return bool(_call_dunder(f, c, item))
    t = type(c)
    if _lookup(t, "__iter__", _MISSING) is _MISSING and _lookup(t, "__getitem__", _MISSING) is _MISSING:
        raise TypeError("argument of type '%s' is not a container or iterable" % _native.tp_name(t))
    for x in c:
        if x is item or x == item:
            return True
    return False


def _contains_slow(c, item):
    # A dict or set finds a key whose hash runs in Python by its hash, never by a scan.
    if isinstance(c, (dict, set, frozenset)):
        return _key_in(c, item, _hash(item)) is not _MISSING
    for x in c:
        if x is item or x == item:
            return True
    return False


def _descr_get(attr, obj, cls):
    return _lookup(type(attr), "__get__", _MISSING)(attr, obj, cls)


def _descr_set(attr, obj, value):
    f = _lookup(type(attr), "__set__", _MISSING)
    if f is _MISSING:
        raise AttributeError("__set__")
    f(attr, obj, value)


def _descr_delete(attr, obj):
    f = _lookup(type(attr), "__delete__", _MISSING)
    if f is _MISSING:
        raise AttributeError("__delete__")
    f(attr, obj)


def _format(v, spec):
    f = _lookup(type(v), "__format__", _MISSING)
    r = _call_dunder(f, v, spec)
    if not isinstance(r, str):
        raise TypeError("__format__ must return a str, not " + _tname(r))
    return r


def _format_value(v, conv, spec):
    if conv == 1:
        v = str(v)
    elif conv == 2:
        v = repr(v)
    elif conv == 3:
        v = ascii(v)
    return format(v, "" if spec is None else spec)


def _getattr_default(o, name, default):
    try:
        return getattr(o, name)
    except AttributeError:
        return default


def _hasattr(o, name):
    try:
        getattr(o, name)
    except AttributeError:
        return False
    return True


def _isinstance(obj, spec):
    if type(spec) is tuple:
        for s in spec:
            if isinstance(obj, s):
                return True
        return False
    if type(spec) is _UnionType:
        return isinstance(obj, spec.__args__)
    f = _lookup(type(spec), "__instancecheck__", _MISSING)
    if f is _MISSING:
        raise TypeError("isinstance() arg 2 must be a type, a tuple of types, or a union")
    return bool(_call_dunder(f, spec, obj))


def _special_bound(target, /, *args, **kwargs):
    # A special method that a descriptor other than a function provides binds through its
    # `__get__` and then runs.
    descr, obj, cls = target
    return _descr_get(descr, obj, cls)(*args, **kwargs)


def _isinstance_class(obj, cls):
    # The type check failed, so the object's own `__class__` answers, as in CPython.
    try:
        icls = obj.__class__
    except AttributeError:
        return False
    return icls is not type(obj) and isinstance(icls, type) and type.__subclasscheck__(cls, icls)


def _issubclass(c, spec):
    if type(spec) is tuple:
        for s in spec:
            if issubclass(c, s):
                return True
        return False
    if type(spec) is _UnionType:
        return issubclass(c, spec.__args__)
    f = _lookup(type(spec), "__subclasscheck__", _MISSING)
    if f is _MISSING:
        raise TypeError("issubclass() arg 2 must be a class, a tuple of classes, or a union")
    return bool(_call_dunder(f, spec, c))


def _call(f, *args):
    return f(*args)


def _unpack(seq, before, after):
    try:
        it = iter(seq)
    except TypeError:
        if _lookup(type(seq), "__iter__", _MISSING) is _MISSING:
            raise TypeError("cannot unpack non-iterable %s object" % _tname(seq)) from None
        raise
    if after is None:
        items = []
        for x in it:
            if len(items) == before:
                raise ValueError("too many values to unpack (expected %d)" % before)
            items.append(x)
        if len(items) < before:
            raise ValueError("not enough values to unpack (expected %d, got %d)" % (before, len(items)))
        return items
    items = list(it)
    if len(items) < before + after:
        raise ValueError("not enough values to unpack (expected at least %d, got %d)" % (before + after, len(items)))
    return items


def _abstract_error(cls):
    names = sorted(cls.__abstractmethods__)
    n = len(names)
    raise TypeError("Can't instantiate abstract class %s without an implementation for abstract method%s %s"
                    % (cls.__name__, "" if n == 1 else "s", ", ".join("'%s'" % x for x in names)))


def _is_abstract(f):
    return bool(getattr(f, "__isabstractmethod__", False))


def _property_abstract(p):
    for f in (p.fget, p.fset, p.fdel):
        if f is not None and getattr(f, "__isabstractmethod__", False):
            return True
    return False


def _method_repr(m):
    f = m.__func__
    s = m.__self__
    name = getattr(f, "__qualname__", None) or getattr(f, "__name__", "?")
    return "<bound method %s of %s>" % (name, repr(s))




def _mappingproxy(d):
    return _MappingProxy(d)




def _union(a, b):
    # The `|` of a type or a generic alias builds an unchecked union of unionable operands.
    if not _unionable(a) or not _unionable(b):
        return NotImplemented
    return _union_make((a, b), False)




def _class_getitem(cls, args):
    return _GenericAlias(cls, args)


# Generators.

def _g():
    yield


def _gen_close(g):
    "close() -> raise GeneratorExit inside generator."
    state = _native.gen_state(g)
    if state == 0 or state == 3:
        _native.gen_close(g)
        return None
    if state == 2:
        raise ValueError("generator already executing")
    # The native `throw` closes the delegate of a `yield from` or `await` first, and an
    # exception its close raises enters the generator in place of GeneratorExit, as CPython's
    # `gen_close` does.
    try:
        g.throw(GeneratorExit)
    except GeneratorExit:
        return None
    except StopIteration as e:
        return e.value
    raise RuntimeError("generator ignored GeneratorExit")


def _gen_exc_value(typ, val):
    if isinstance(val, BaseException):
        exc = val
    elif val is None:
        exc = typ()
    elif isinstance(val, tuple):
        exc = typ(*val)
    else:
        exc = typ(val)
    if not isinstance(exc, BaseException):
        raise TypeError("calling %r should have returned an instance of BaseException, not %s"
                        % (typ, _tname(exc)))
    return exc


def _gen_throw_warn(g, args):
    import types, warnings
    warnings.warn("the (type, exc, tb) signature of throw() is deprecated, use the single-arg "
                  "signature instead.", DeprecationWarning, stacklevel=2)
    typ, val = args[0], args[1]
    tb = args[2] if len(args) > 2 else None
    if tb is not None and type(tb) is not types.TracebackType:
        raise TypeError("throw() third argument must be a traceback object")
    if isinstance(typ, BaseException) and val is not None:
        raise TypeError("instance exception may not have a separate value")
    return type(g)._throw(g, *args)


def _gen_throw_value(g, typ, val):
    return g.throw(_gen_exc_value(typ, val))


def _gen_exc(args):
    # The exception the arguments of `throw` name, as CPython's `_gen_throw` builds it.
    typ = args[0]
    val = args[1] if len(args) > 1 else None
    if isinstance(typ, BaseException):
        if val is not None:
            raise TypeError("instance exception may not have a separate value")
        return typ
    if isinstance(typ, type) and issubclass(typ, BaseException):
        return _gen_exc_value(typ, val)
    raise TypeError("exceptions must be classes or instances deriving from BaseException, "
                    "not %s" % _tname(typ))


def _gen_close_iter(it):
    try:
        close = it.close
    except AttributeError:
        return
    close()


def _gen_throw_yf(yf, args):
    # Runs in the frame of a generator suspended at a `yield from` or `await` on `yf`, as
    # CPython's `_gen_throw` treats a delegate that is not a suspended generator. A
    # GeneratorExit closes the delegate, and other exceptions go to its `throw`. A value
    # `throw` returns leaves through the frame's yield and abandons this generator. A
    # StopIteration ends the delegation with its value, as CLEANUP_THROW does, and any other
    # exception raises at the delegation. The TypeError of arguments that name no exception
    # raises there too, where CPython raises it from `throw` and leaves the frame suspended.
    typ = args[0]
    if isinstance(typ, GeneratorExit) or (isinstance(typ, type) and issubclass(typ, GeneratorExit)):
        exc = None
        try:
            _gen_close_iter(yf)
        except BaseException as e:
            exc = e
        if exc is None:
            exc = _gen_exc(args)
    else:
        try:
            meth = yf.throw
        except AttributeError:
            meth = None
        if meth is None:
            exc = _gen_exc(args)
        else:
            exc = None
            try:
                value = meth(*args)
            except BaseException as e:
                exc = e
            if exc is None:
                yield value
    if isinstance(exc, StopIteration):
        return exc.value
    raise exc


def _raise_from(exc, cause, has_cause):
    if isinstance(exc, type):
        exc = exc()
    if not isinstance(exc, BaseException):
        raise TypeError("exceptions must derive from BaseException")
    if has_cause:
        if isinstance(cause, type):
            cause = cause()
        if cause is not None and not isinstance(cause, BaseException):
            raise TypeError("exception causes must derive from BaseException")
        exc.__cause__ = cause
    raise exc


# Containers.

def _key_in(c, key, h):
    for k in _native.candidates(c, h):
        if k is key or k == key:
            return k
    return _MISSING


def _setitem_slow(d, key, value):
    h = _hash(key)
    k = _key_in(d, key, h)
    _native.dict_set_hashed(d, key if k is _MISSING else k, value, h)


def _dict_lookup(d, key):
    h = _hash(key)
    k = _key_in(d, key, h)
    if k is _MISSING:
        return _MISSING
    return _native.dict_get_hashed(d, k, h, _MISSING)


def _dict_getitem_slow(d, key):
    v = _dict_lookup(d, key)
    if v is _MISSING:
        if type(d) is not dict:
            m = _lookup(type(d), "__missing__", _MISSING)
            if m is not _MISSING:
                return _call_dunder(m, d, key)
        raise KeyError(key)
    return v


def _dict_get_slow(d, key, default):
    v = _dict_lookup(d, key)
    return default if v is _MISSING else v


def _dict_delete(d, key):
    h = _hash(key)
    k = _key_in(d, key, h)
    if k is _MISSING:
        return False
    return _native.dict_delete_hashed(d, k, h)


def _dict_pop_slow(d, key, default, has_default):
    v = _dict_lookup(d, key)
    if v is _MISSING:
        if has_default:
            return default
        raise KeyError(key)
    _dict_delete(d, key)
    return v


def _dict_setdefault_slow(d, key, default):
    v = _dict_lookup(d, key)
    if v is _MISSING:
        _setitem_slow(d, key, default)
        return default
    return v


def _dict_update(d, other):
    if hasattr(other, "keys"):
        for k in other.keys():
            d[k] = other[k]
        return
    i = 0
    for item in other:
        try:
            pair = list(item)
        except TypeError:
            raise TypeError("cannot convert dictionary update sequence element #%d to a sequence" % i) from None
        if len(pair) != 2:
            raise ValueError("dictionary update sequence element #%d has length %d; 2 is required" % (i, len(pair)))
        d[pair[0]] = pair[1]
        i += 1


def _dict_update_kw(d, other, kw):
    if other is not None:
        _dict_update(d, other)
    if kw:
        for k in kw:
            d[k] = kw[k]


def _dict_merge(d, other):
    if not hasattr(other, "keys"):
        raise TypeError("Value after ** must be a mapping, not %s" % _tname(other))
    for k in other.keys():
        if not isinstance(k, str):
            raise TypeError("keywords must be strings")
        if k in d:
            raise TypeError("got multiple values for keyword argument '%s'" % k)
        d[k] = other[k]


def _dict_from_pairs(t):
    d = {}
    i = 0
    n = len(t)
    while i < n:
        d[t[i]] = t[i + 1]
        i += 2
    return d


def _set_add_slow(s, key):
    h = _hash(key)
    for k in _native.candidates(s, h):
        if k is key or k == key:
            return
    _native.set_add_hashed(s, key, h)


def _set_update(s, other):
    for x in other:
        _set_add_slow(s, x)


def _set_from(t):
    s = set()
    for x in t:
        _set_add_slow(s, x)
    return s


def _frozenset_fill(s, it):
    for x in it:
        _set_add_slow(s, x)
    return s


def _set_discard_slow(s, key, must):
    h = _hash(key)
    k = _key_in(s, key, h)
    if k is _MISSING:
        if must:
            raise KeyError(key)
        return
    _native.set_discard_hashed(s, k, h)


def _set_isdisjoint(s, other):
    for x in other:
        if x in s:
            return False
    return True


def _container_eq(x, y, op):
    eq = _container_equal(x, y)
    return eq if op == 2 else not eq


def _container_equal(x, y):
    if len(x) != len(y):
        return False
    if isinstance(x, dict):
        for k in x:
            v = _dict_lookup(y, k) if type(y) is dict else y.get(k, _MISSING)
            if v is _MISSING:
                return False
            a = x[k]
            if not (a is v or a == v):
                return False
        return True
    for k in x:
        if k not in y:
            return False
    return True


def _seq_compare(x, y, op):
    nx = len(x)
    ny = len(y)
    i = 0
    while i < nx and i < ny:
        a = x[i]
        b = y[i]
        if not (a is b or a == b):
            if op == 2:
                return False
            if op == 3:
                return True
            return _compare(a, b, op) if True else None
        i += 1
    if op == 0:
        return nx < ny
    if op == 1:
        return nx <= ny
    if op == 2:
        return nx == ny
    if op == 3:
        return nx != ny
    if op == 4:
        return nx > ny
    return nx >= ny


_repr_stack = []


def _repr_container(v):
    for x in _repr_stack:
        if x is v:
            if isinstance(v, list):
                return "[...]"
            if isinstance(v, dict):
                return "{...}"
            return "%s(...)" % _tname(v)
    _repr_stack.append(v)
    try:
        return _repr_items(v)
    finally:
        _repr_stack.pop()


def _repr_items(v):
    # A subclass's `__iter__` and `__getitem__` do not change the repr of its items.
    if isinstance(v, list):
        return "[" + ", ".join([repr(x) for x in list.__iter__(v)]) + "]"
    if isinstance(v, tuple):
        if len(v) == 1:
            return "(" + repr(tuple.__getitem__(v, 0)) + ",)"
        return "(" + ", ".join([repr(x) for x in tuple.__iter__(v)]) + ")"
    if isinstance(v, dict):
        return "{" + ", ".join([repr(k) + ": " + repr(x) for k, x in dict.items(v)]) + "}"
    if isinstance(v, (set, frozenset)):
        name = _tname(v)
        if not v:
            return name + "()"
        it = set.__iter__(v) if isinstance(v, set) else frozenset.__iter__(v)
        body = "{" + ", ".join([repr(x) for x in it]) + "}"
        if type(v) is set:
            return body
        return name + "(" + body + ")"
    t = _tname(v)
    if t in ("dict_keys", "dict_values", "dict_items"):
        return t + "(" + repr(list(v)) + ")"
    return object.__repr__(v)


def _list_extend(l, it):
    for x in it:
        list.append(l, x)


def _star_extend(l, it):
    try:
        i = iter(it)
    except TypeError:
        t = type(it)
        if _lookup(t, "__iter__", _MISSING) is _MISSING and \
                _lookup(t, "__getitem__", _MISSING) is _MISSING:
            raise TypeError("Value after * must be an iterable, not %s" % _tname(it)) from None
        raise
    for x in i:
        list.append(l, x)


def _list_iadd(l, it):
    _list_extend(l, it)
    return l


def _list_remove(l, x, start):
    i = start
    n = len(l)
    while i < n:
        y = list.__getitem__(l, i)
        if y is x or y == x:
            list.__delitem__(l, i)
            return None
        i += 1
    raise ValueError("list.remove(x): x not in list")


def _seq_index(s, x, start, stop):
    i = start
    n = len(s)
    if stop < n:
        n = stop
    while i < n:
        y = s[i]
        if y is x or y == x:
            return i
        i += 1
    if isinstance(s, tuple):
        raise ValueError("tuple.index(x): x not in tuple")
    raise ValueError("list.index(x): x not in list")


def _seq_count(s, x):
    n = 0
    for y in s:
        if y is x or y == x:
            n += 1
    return n


def _merge_sort(keys, order):
    # Stable bottom-up merge sort of the index list `order`, comparing keys with `<` only.
    n = len(order)
    width = 1
    src = order
    while width < n:
        dst = []
        i = 0
        while i < n:
            mid = i + width
            if mid > n:
                mid = n
            end = mid + width
            if end > n:
                end = n
            a = i
            b = mid
            while a < mid and b < end:
                if keys[src[b]] < keys[src[a]]:
                    dst.append(src[b])
                    b += 1
                else:
                    dst.append(src[a])
                    a += 1
            while a < mid:
                dst.append(src[a])
                a += 1
            while b < end:
                dst.append(src[b])
                b += 1
            i = end
        src = dst
        width *= 2
    return src


def _list_sort(l, key, reverse):
    # CPython computes the keys in list order, then sorts stably, and a reversed sort keeps
    # equal keys in list order too.
    items = list(l)
    if key is None:
        keys = items
    else:
        keys = [key(x) for x in items]
        if _native.sort(items, keys, reverse):
            _native.list_set_items(l, items)
            return
    order = list(range(len(items)))
    if reverse:
        order.reverse()
    order = _merge_sort(keys, order)
    if reverse:
        order.reverse()
    _native.list_set_items(l, [items[i] for i in order])


def _tuple_new(cls, it):
    items = list(it)
    if cls is tuple:
        return tuple(items)
    return tuple.__new__(cls, items)


def _seq_base(o):
    for t in (list, tuple, str, bytes, bytearray, range, dict):
        if isinstance(o, t):
            return t
    return None


def _index_key(o, base, k):
    if isinstance(k, slice):
        return slice(None if k.start is None else _index(k.start), None if k.stop is None else _index(k.stop),
                     None if k.step is None else _index(k.step))
    if _lookup(type(k), "__index__", _MISSING) is _MISSING:
        if base is str:
            raise TypeError("string indices must be integers, not '%s'" % _tname(k))
        if base is bytes:
            raise TypeError("byte indices must be integers or slices, not %s" % _tname(k))
        raise TypeError("%s indices must be integers or slices, not %s" % (_INDEX_NAMES.get(base, base.__name__), _tname(k)))
    return _index(k)


def _slice_indices_big(s, length):
    # `slice.indices` for a length past 64 bits or an `__index__` object, as CPython's
    # `_PySlice_GetLongIndices`.
    length = _index(length)
    if length < 0:
        raise ValueError("length should not be negative")

    def conv(v):
        if _lookup(type(v), "__index__", _MISSING) is _MISSING:
            raise TypeError("slice indices must be integers or None or have an __index__ method")
        return _index(v)

    step = 1 if s.step is None else conv(s.step)
    if step == 0:
        raise ValueError("slice step cannot be zero")
    lower, upper = (-1, length - 1) if step < 0 else (0, length)
    out = []
    for v, default in ((s.start, upper if step < 0 else lower),
                       (s.stop, lower if step < 0 else upper)):
        if v is None:
            out.append(default)
            continue
        v = conv(v)
        if v < 0:
            v = max(v + length, lower)
        else:
            v = min(v, upper)
        out.append(v)
    return (out[0], out[1], step)


def _range_getitem_big(r, k):
    # A range whose bounds or length pass 64 bits, in Python ints as CPython's range does.
    start, step, n = r.start, r.step, _range_len(r)
    if isinstance(k, slice):
        lo, hi, st = k.indices(n)
        if st > 0:
            m = (hi - lo + st - 1) // st if hi > lo else 0
        else:
            m = (lo - hi - st - 1) // -st if lo > hi else 0
        return _native.range_raw(start + lo * step, start + hi * step, step * st, m)
    i = _index(k)
    if i < 0:
        i += n
    if not 0 <= i < n:
        raise IndexError("range object index out of range")
    return start + i * step


def _index_getitem(o, k):
    base = _seq_base(o)
    if base is dict:
        return _dict_getitem_slow(o, k)
    if base is range and (isinstance(k, slice) or _lookup(type(k), "__index__", _MISSING)
                          is not _MISSING):
        return _range_getitem_big(o, k)
    return base.__getitem__(o, _index_key(o, base, k))


def _index_setitem(o, k, v):
    base = _seq_base(o)
    if base is dict:
        return _setitem_slow(o, k, v)
    k = _index_key(o, base, k)
    # The native assignment takes a slice's items from a list or a tuple only.
    if isinstance(k, slice) and type(v) is not list and type(v) is not tuple:
        if base is bytearray and isinstance(v, int):
            raise TypeError("can assign only bytes, buffers, or iterables of ints in range(0, 256)")
        if base is list and not hasattr(v, "__iter__") and not hasattr(v, "__getitem__"):
            raise TypeError("must assign iterable to extended slice" if k.step not in (None, 1)
                            else "can only assign an iterable")
        v = list(v) if base is list else bytearray(v)
    base.__setitem__(o, k, v)


def _index_delitem(o, k):
    base = _seq_base(o)
    if base is dict:
        if not _dict_delete(o, k):
            raise KeyError(k)
        return
    base.__delitem__(o, _index_key(o, base, k))


def _range_new(args):
    if not 1 <= len(args) <= 3:
        if not args:
            raise TypeError("range expected at least 1 argument, got 0")
        raise TypeError("range expected at most 3 arguments, got %d" % len(args))
    return range(*[_index(a) for a in args])


def _range_big(args):
    vals = [_index(a) for a in args[1:]]
    if len(vals) == 1:
        start, stop, step = 0, vals[0], 1
    else:
        start, stop = vals[0], vals[1]
        step = vals[2] if len(vals) > 2 else 1
    if step == 0:
        raise ValueError("range() arg 3 must not be zero")
    if step > 0:
        n = (stop - start + step - 1) // step if stop > start else 0
    else:
        n = (start - stop - step - 1) // -step if start > stop else 0
    return _native.range_raw(start, stop, step, n)


def _range_iter(r):
    return longrange_iterator(r.start, r.step, len(range(0)) if False else _range_len(r))


def _range_len(r):
    start, stop, step = r.start, r.stop, r.step
    if step > 0:
        return (stop - start + step - 1) // step if stop > start else 0
    return (start - stop - step - 1) // -step if start > stop else 0


def _match_keys(subject, keys):
    get = subject.get
    out = []
    seen = []
    for k in keys:
        if k in seen:
            raise ValueError("mapping pattern checks duplicate key (%r)" % (k,))
        seen.append(k)
        v = get(k, _MISSING)
        if v is _MISSING:
            return None
        out.append(v)
    return tuple(out)


def _match_class(subject, cls, nargs, names):
    if not isinstance(cls, type):
        raise TypeError("called match pattern must be a class")
    if not isinstance(subject, cls):
        return None
    attrs = []
    pos = []
    if nargs:
        match_args = getattr(cls, "__match_args__", _MISSING)
        if match_args is _MISSING:
            self_match = False
            for t in _SELF_MATCH:
                if issubclass(cls, t):
                    self_match = True
            if not self_match:
                raise TypeError("%s() accepts 0 positional sub-patterns (%d given)" % (cls.__name__, nargs))
            if nargs > 1:
                raise TypeError("%s() accepts 1 positional sub-pattern (%d given)" % (cls.__name__, nargs))
            attrs.append(subject)
        else:
            if type(match_args) is not tuple:
                raise TypeError("%s.__match_args__ must be a tuple (got %s)" % (cls.__name__, _tname(match_args)))
            if nargs > len(match_args):
                n = len(match_args)
                raise TypeError("%s() accepts %d positional sub-pattern%s (%d given)" % (cls.__name__, n, "" if n == 1 else "s", nargs))
            pos = list(match_args[:nargs])
    seen = []
    for name in pos + list(names):
        if name in seen:
            raise TypeError("%s() got multiple sub-patterns for attribute %r" % (cls.__name__, name))
        seen.append(name)
        v = getattr(subject, name, _MISSING)
        if v is _MISSING:
            return None
        attrs.append(v)
    return tuple(attrs)


# Imports.

# The bootstrap that imports go through, installed once as CPython's frozen one is.
_import_boot = [None]


def _importlib():
    # Once `importlib` has loaded its bootstrap, imports go through it, as in CPython. A fresh
    # copy that a test imports later stays a module and never joins `sys.meta_path`.
    if _import_boot[0] is not None:
        return _import_boot[0]
    boot = sys.modules.get("importlib._bootstrap")
    if boot is None:
        return None
    external = getattr(boot, "_bootstrap_external", None)
    if external is None:
        return None
    if not getattr(boot, "_zembed_installed", False):
        boot._zembed_installed = True
        import _imp
        boot._install(sys, _imp)
        external._install(boot)
        # The packed standard modules come after the path, as CPython's Lib does.
        sys.meta_path.append(_StdlibImporter)
        # Modules imported before the bootstrap came from source files, as CPython's are.
        for name, module in list(sys.modules.items()):
            path = getattr(module, "__file__", None)
            if name == "__main__" or getattr(module, "__spec__", 0) is not None or not path:
                continue
            spec = external.spec_from_file_location(name, path)
            if spec is not None:
                module.__spec__ = spec
                if getattr(module, "__loader__", 0) is None:
                    module.__loader__ = spec.loader
        # The installed bootstrap stands for CPython's frozen one, which `zipimport` imports.
        # CPython puts `zipimport` first on `sys.path_hooks` and goes on without it if it fails.
        sys.modules.setdefault("_frozen_importlib", boot)
        sys.modules.setdefault("_frozen_importlib_external", external)
        try:
            import zipimport
        except ImportError:
            pass
        else:
            sys.path_hooks.insert(0, zipimport.zipimporter)
        # CPython looks up its UTF-8 codec at startup, so reading a source never imports.
        try:
            import _codecs
            _codecs.lookup("utf-8")
        except (ImportError, LookupError):
            pass
    _import_boot[0] = boot
    return boot


def _boot_import(boot, name, globals, fromlist, level):
    try:
        return boot.__import__(name, globals, None, () if fromlist is None else fromlist, level)
    except BaseException as e:
        _remove_importlib_frames(e, boot)
        raise


def _import(name, globals=None, fromlist=None, level=0):
    boot = _importlib()
    if boot is not None:
        return _boot_import(boot, name, globals, fromlist, level)
    while True:
        r = _native.import_step(name, globals, fromlist, level)
        if type(r) is not tuple:
            return r
        module = r[0]
        try:
            exec(r[1], module.__dict__)
        except BaseException:
            _native.forget_module(module.__name__)
            raise
        # `importlib.import_module` runs the bootstrap at once, so it installs now, and the
        # rest of the import goes through it.
        if module.__name__ == "importlib":
            boot = _importlib()
            if boot is not None:
                return _boot_import(boot, name, globals, fromlist, level)


def _remove_importlib_frames(e, boot):
    # Each run of importlib's own frames leaves the traceback: all of them for an ImportError,
    # and otherwise those that end in `_call_with_frames_removed`, as CPython's import.c does.
    external = getattr(boot, "_bootstrap_external", None)
    files = (getattr(boot, "__file__", None), getattr(external, "__file__", None))
    always = isinstance(e, ImportError)
    head = e.__traceback__
    tb = head
    prev = None
    outer = None
    inside = False
    while tb is not None:
        nxt = tb.tb_next
        code = tb.tb_frame.f_code
        now = code.co_filename in files
        if now and not inside:
            outer = prev
        inside = now
        if inside and (always or code.co_name == "_call_with_frames_removed"):
            if outer is None:
                head = nxt
            else:
                outer.tb_next = nxt
            prev = outer
        else:
            prev = tb
        tb = nxt
    if head is not e.__traceback__:
        e.__traceback__ = head


def _import_star(ns, module):
    names = getattr(module, "__all__", None)
    skip = names is None
    if skip:
        names = list(module.__dict__)
    for n in names:
        if not isinstance(n, str):
            mod_name = module.__name__
            if not isinstance(mod_name, str):
                raise TypeError("module __name__ must be a string, not %s" % _tname(mod_name))
            if skip:
                raise TypeError("Key in %s.__dict__ must be str, not %s" % (mod_name, _tname(n)))
            raise TypeError("Item in %s.__all__ must be str, not %s" % (mod_name, _tname(n)))
        if skip and n.startswith("_"):
            continue
        ns[n] = getattr(module, n)


# Numbers.

def _box(cls, base, v):
    if cls is base:
        return v
    return _native.box(cls, v)


def _int_slow(cls, x, base):
    if base is None:
        t = type(x)
        f = _lookup(t, "__int__", _MISSING)
        if f is not _MISSING and f is not None:
            r = _call_dunder(f, x)
            if not isinstance(r, int):
                raise TypeError("__int__ returned non-int (type %s)" % _tname(r))
        else:
            f = _lookup(t, "__index__", _MISSING)
            if f is not _MISSING and f is not None:
                r = _call_dunder(f, x)
                if not isinstance(r, int):
                    raise TypeError("__index__ returned non-int (type %s)" % _tname(r))
            elif isinstance(x, (str, bytes, bytearray)):
                r = _native.int_from_str(x, 10)
            else:
                f = _lookup(t, "__buffer__", _MISSING)
                if f is not _MISSING:
                    r = _native.int_from_str(bytes(x), 10)
                else:
                    raise TypeError("int() argument must be a string, a bytes-like object or a real number, not '%s'" % t.__name__)
    else:
        base = _index(base)
        if not isinstance(x, (str, bytes, bytearray)):
            raise TypeError("int() can't convert non-string with explicit base")
        r = _native.int_from_str(x, base)
    return _box(cls, int, _native.unbox(r) if type(r) is not int else r)


def _float_slow(cls, x):
    t = type(x)
    f = _lookup(t, "__float__", _MISSING)
    if f is not _MISSING and f is not None:
        r = _call_dunder(f, x)
        if not isinstance(r, float):
            raise TypeError("%s.__float__ returned non-float (type %s)" % (t.__name__, _tname(r)))
        r = _native.unbox(r)
    else:
        f = _lookup(t, "__index__", _MISSING)
        if f is not _MISSING and f is not None:
            r = float(_index(x))
        elif isinstance(x, (str, bytes, bytearray)):
            r = _native.float_from_str(x)
        else:
            raise TypeError("float() argument must be a string or a real number, not '%s'" % t.__name__)
    return _box(cls, float, r)


def _complex_part(v, name):
    t = type(v)
    f = _lookup(t, "__complex__", _MISSING)
    if f is not _MISSING:
        r = _call_dunder(f, v)
        if not isinstance(r, complex):
            raise TypeError("__complex__ returned non-complex (type %s)" % _tname(r))
        return r
    f = _lookup(t, "__float__", _MISSING)
    if f is not _MISSING:
        return complex(float(v), 0.0)
    f = _lookup(t, "__index__", _MISSING)
    if f is not _MISSING:
        return complex(float(_index(v)), 0.0)
    raise TypeError("complex() %s must be a number, not '%s'" % (name, t.__name__))


def _complex_float_end(s, i):
    # The end of the float that starts at `s[i]`, without its sign, or `i` when none does.
    n = len(s)
    low = s[i:i + 8].lower()
    for word in ("infinity", "inf", "nan"):
        if low.startswith(word):
            return i + len(word)
    j = i
    while j < n and "0" <= s[j] <= "9":
        j += 1
    digits = j > i
    if j < n and s[j] == ".":
        k = j + 1
        while k < n and "0" <= s[k] <= "9":
            k += 1
        digits = digits or k > j + 1
        j = k
    if not digits:
        return i
    if j < n and s[j] in "eE":
        k = j + 1
        if k < n and s[k] in "+-":
            k += 1
        e = k
        while k < n and "0" <= s[k] <= "9":
            k += 1
        if k > e:
            j = k
    return j


def _complex_from_str(v):
    # CPython's complex_from_string_inner, after the underscore and digit normalization.
    orig = str.__str__(v)
    s = "".join([str(int(c)) if c.isdecimal() and not c.isascii() else
                 " " if c.isspace() else c for c in orig])
    if "_" in s:
        out = []
        prev = ""
        for k, c in enumerate(s):
            if c == "_":
                nxt = s[k + 1] if k + 1 < len(s) else ""
                if not ("0" <= prev <= "9" and "0" <= nxt <= "9"):
                    raise ValueError("could not convert string to complex: %r" % orig)
            else:
                out.append(c)
            prev = c
        s = "".join(out)
    bad = "complex() arg is a malformed string"
    s = s.strip(" ")
    if s.startswith("("):
        if not s.endswith(")"):
            raise ValueError(bad)
        s = s[1:-1].strip(" ")
    n = len(s)
    i = 0
    sign = 1.0
    if i < n and s[i] in "+-":
        sign = -1.0 if s[i] == "-" else 1.0
        i += 1
    end = _complex_float_end(s, i)
    if end == i:
        # A bare `j`, with an optional sign.
        if s[i:] in ("j", "J"):
            return complex(0.0, sign)
        raise ValueError(bad)
    x = sign * float(s[i:end])
    i = end
    if i == n:
        return complex(x, 0.0)
    if s[i] in "jJ" and i + 1 == n:
        return complex(0.0, x)
    if s[i] not in "+-":
        raise ValueError(bad)
    sign = -1.0 if s[i] == "-" else 1.0
    i += 1
    end = _complex_float_end(s, i)
    y = sign * (float(s[i:end]) if end > i else 1.0)
    if s[end:] not in ("j", "J"):
        raise ValueError(bad)
    return complex(x, y)


def _complex_new(cls, re, im, has_re, has_im):
    if has_re and isinstance(re, str):
        if has_im:
            raise TypeError("complex() can't take second arg if first is a string")
        r = _complex_from_str(re)
    else:
        r = _complex_part(re, "first argument") if has_re else 0j
        if has_im:
            if isinstance(im, str):
                raise TypeError("complex() second arg can't be a string")
            i = _complex_part(im, "second argument")
            r = complex(r.real - i.imag, r.imag + i.real)
    if cls is complex:
        return r
    return complex.__new__(cls, r.real, r.imag)


def _complex_format(c, spec):
    if not spec:
        return str(c)
    raise ValueError("Invalid format specifier '%s' for object of type 'complex'" % spec)


def _abs(v):
    f = _lookup(type(v), "__abs__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("bad operand type for abs(): '%s'" % _tname(v))
    return _call_dunder(f, v)


def _divmod(a, b):
    ta = type(a)
    tb = type(b)
    f = _lookup(ta, "__divmod__", _MISSING)
    g = _lookup(tb, "__rdivmod__", _MISSING) if tb is not ta else _MISSING
    if g is not _MISSING and issubclass(tb, ta):
        r = _call_dunder(g, b, a)
        if r is not NotImplemented:
            return r
        g = _MISSING
    if f is not _MISSING:
        r = _call_dunder(f, a, b)
        if r is not NotImplemented:
            return r
    if g is not _MISSING:
        r = _call_dunder(g, b, a)
        if r is not NotImplemented:
            return r
    raise TypeError("unsupported operand type(s) for divmod(): '%s' and '%s'" % (_native.tp_name(ta), _native.tp_name(tb)))


def _pow2(base, exp):
    return _binary(base, exp, 7, False)


def _int_pow_mod(base, exp, mod):
    base = int(base)
    exp = int(exp)
    mod = int(mod)
    if mod == 0:
        raise ValueError("pow() 3rd argument cannot be 0")
    m = -mod if mod < 0 else mod
    if exp < 0:
        base = _mod_inverse(base % m, m)
        exp = -exp
    r = 1 % m
    b = base % m
    while exp:
        if exp & 1:
            r = r * b % m
        exp >>= 1
        if exp:
            b = b * b % m
    if mod < 0 and r:
        r -= m
    return r


def _mod_inverse(a, m):
    # The extended Euclidean algorithm; a and m are coprime exactly when the gcd is 1.
    x0, x1, r0, r1 = 0, 1, m, a
    while r1:
        q = r0 // r1
        r0, r1 = r1, r0 - q * r1
        x0, x1 = x1, x0 - q * x1
    if r0 != 1:
        raise ValueError("base is not invertible for the given modulus")
    return x0 % m


def _pow3(base, exp, mod):
    # The exponent's `__rpow__` takes the modulus too, first when its type subclasses the
    # base's, as CPython's `ternary_op` does since 3.14.
    tb = type(base)
    te = type(exp)
    f = _lookup(tb, "__pow__", _MISSING)
    g = _MISSING
    if te is not tb:
        g = _lookup(te, "__rpow__", _MISSING)
        if g is _lookup(tb, "__rpow__", _MISSING):
            g = _MISSING
    if g is not _MISSING and issubclass(te, tb):
        r = _call_dunder(g, exp, base, mod)
        if r is not NotImplemented:
            return r
        g = _MISSING
    if f is not _MISSING:
        r = _call_dunder(f, base, exp, mod)
        if r is not NotImplemented:
            return r
    if g is not _MISSING:
        r = _call_dunder(g, exp, base, mod)
        if r is not NotImplemented:
            return r
    if all(isinstance(v, (int, float)) for v in (base, exp, mod)):
        raise TypeError("pow() 3rd argument not allowed unless all arguments are integers")
    raise TypeError("unsupported operand type(s) for ** or pow(): '%s', '%s', '%s'" % (_tname(base), _tname(exp), _tname(mod)))


def _round(x, nd):
    f = _lookup(type(x), "__round__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("type %s doesn't define __round__ method" % _tname(x))
    if nd is None:
        return _call_dunder(f, x)
    return _call_dunder(f, x, nd)


def _chr(v):
    return chr(_index(v))


def _index_text(v, base):
    n = _index(v)
    if base == 16:
        return hex(n)
    if base == 8:
        return oct(n)
    return bin(n)


def _int_from_iterable_bytes(cls, src, little, signed):
    return cls.from_bytes(bytes(src), "little" if little else "big", signed=signed)


def _call_method(o, name, *args):
    f = _lookup(type(o), name, _MISSING)
    return _call_dunder(f, o, *args)


# Text.

def _str_join(sep, it):
    items = list(it)
    i = 0
    for x in items:
        if not isinstance(x, str):
            raise TypeError("sequence item %d: expected str instance, %s found" % (i, _tname(x)))
        i += 1
    return str.join(sep, [str.__str__(x) for x in items])


def _str_rsplit(s, sep, maxsplit):
    if sep is None:
        parts = s.split()
        # With splits to spare, every word stands alone. Otherwise the last piece keeps
        # its leading whitespace.
        if maxsplit < 0 or maxsplit >= len(parts):
            return parts
        # Split from the right on runs of whitespace.
        out = []
        rest = s.rstrip()
        while maxsplit > 0:
            j = len(rest)
            while j > 0 and not rest[j - 1].isspace():
                j -= 1
            if j == 0:
                break
            out.append(rest[j:])
            rest = rest[:j].rstrip()
            maxsplit -= 1
        if rest:
            out.append(rest)
        out.reverse()
        return out
    if not isinstance(sep, str):
        raise TypeError("must be str or None, not %s" % _tname(sep))
    if not sep:
        raise ValueError("empty separator")
    out = []
    rest = s
    while maxsplit != 0:
        j = rest.rfind(sep)
        if j < 0:
            break
        out.append(rest[j + len(sep):])
        rest = rest[:j]
        maxsplit -= 1
    out.append(rest)
    out.reverse()
    return out


def _str_decode(cls, x, encoding, errors):
    if encoding is not None and not isinstance(encoding, str):
        raise TypeError("str() argument 'encoding' must be str, not %s" % _tname(encoding))
    if errors is not None and not isinstance(errors, str):
        raise TypeError("str() argument 'errors' must be str, not %s" % _tname(errors))
    if isinstance(x, str):
        raise TypeError("decoding str is not supported")
    if not isinstance(x, (bytes, bytearray)):
        f = _lookup(type(x), "__buffer__", _MISSING)
        if f is _MISSING:
            raise TypeError("decoding to str: need a bytes-like object, %s found" % _tname(x))
        x = bytes(x)
    r = _decode(x, "utf-8" if encoding is None else encoding, "strict" if errors is None else errors)
    if cls is str:
        return r
    return str.__new__(cls, r)


def _encode(s, encoding, errors):
    import _codecs
    return _codecs._str_encode(s, "utf-8" if encoding is None else encoding, errors)


def _decode(b, encoding, errors):
    import _codecs
    return _codecs._bytes_decode(b, encoding, errors)


def _bytes_add_buffer(a, b):
    # `bytes + b` for an instance `b`, which concatenates when `b` exports a buffer.
    if _lookup(type(b), "__buffer__", _MISSING) is _MISSING:
        return NotImplemented
    with memoryview(b) as m:
        return a + m.tobytes()


def _bytes_contains_buffer(c, item):
    # `item in c` for a bytes `c` and an instance `item`, which must export a buffer.
    if _lookup(type(item), "__buffer__", _MISSING) is _MISSING:
        raise TypeError("a bytes-like object is required, not '%s'" % _tname(item))
    with memoryview(item) as m:
        return m.tobytes() in c


def _bytes_items(x):
    t = type(x)
    f = _lookup(t, "__bytes__", _MISSING)
    if f is not _MISSING:
        r = _call_dunder(f, x)
        if not isinstance(r, bytes):
            raise TypeError("__bytes__ returned non-bytes (type %s)" % _tname(r))
        return r
    if isinstance(x, str):
        raise TypeError("string argument without an encoding")
    if _lookup(t, "__buffer__", _MISSING) is not _MISSING:
        with memoryview(x) as m:
            return m.tobytes()
    f = _lookup(t, "__index__", _MISSING)
    if f is not _MISSING:
        n = _index(x)
        if n < 0:
            raise ValueError("negative count")
        if n > 0x7FFFFFFFFFFFFFFF:
            raise OverflowError("cannot fit 'int' into an index-sized integer")
        if n > 0xFFFFFFFF:
            # A bytes object holds at most 2**32 - 1 bytes, which the native count takes.
            raise MemoryError()
        return bytes(n)
    if _lookup(t, "__iter__", _MISSING) is _MISSING and _lookup(t, "__getitem__", _MISSING) is _MISSING:
        raise TypeError("cannot convert '%s' object to bytes" % t.__name__)
    out = []
    for v in x:
        if _lookup(type(v), "__index__", _MISSING) is _MISSING:
            raise TypeError("'%s' object cannot be interpreted as an integer" % _tname(v))
        v = _index(v)
        if not 0 <= v < 256:
            raise ValueError("bytes must be in range(0, 256)")
        out.append(v)
    return _native.bytes_from_list(out)


def _bytes_new(cls, x, enc, errors):
    if isinstance(x, str):
        r = _encode(x, "utf-8" if enc is None else enc, errors)
    else:
        if enc is not None or errors is not None:
            raise TypeError("encoding without a string argument" if enc is not None else "errors without a string argument")
        r = _bytes_items(x)
    if cls is bytes:
        return r
    return bytes.__new__(cls, r)


def _bytearray_new(cls, x, enc, errors):
    if isinstance(x, str):
        if enc is None:
            raise TypeError("string argument without an encoding")
        r = _encode(x, enc, errors)
    else:
        r = _bytes_items(x)
    b = bytearray.__new__(cls)
    _native.bytearray_set(b, r)
    return b


def _bytearray_extend(b, other):
    if isinstance(other, str):
        raise TypeError("expected iterable of integers; got: 'str'")
    if _lookup(type(other), "__iter__", _MISSING) is _MISSING and _lookup(type(other), "__buffer__", _MISSING) is _MISSING:
        raise TypeError("can't extend bytearray with %s" % _tname(other))
    b += _bytes_items(other)


def _bytes_affix(b, prefix, end, start, stop):
    if start is None:
        start = 0
    s = b[start:] if stop is None else b[start:stop]
    if isinstance(prefix, tuple):
        for p in prefix:
            if (s.endswith(p) if end else s.startswith(p)):
                return True
        return False
    return s.endswith(prefix) if end else s.startswith(prefix)


def _bytes_hex_sep(b, sep, per):
    h = bytes(b).hex()
    if isinstance(sep, (bytes, bytearray)):
        if len(sep) != 1:
            raise ValueError("sep must be length 1.")
        sep = chr(sep[0])
    elif not isinstance(sep, str):
        raise TypeError("sep must be str or bytes.")
    if len(sep) != 1:
        raise ValueError("sep must be length 1.")
    if ord(sep) > 127:
        raise ValueError("sep must be ASCII.")
    per = _index(per)
    pairs = [h[i:i + 2] for i in range(0, len(h), 2)]
    if per == 0:
        return "".join(pairs)
    n = abs(per)
    groups = []
    if per > 0:
        k = len(pairs) % n
        if k:
            groups.append("".join(pairs[:k]))
        for i in range(k, len(pairs), n):
            groups.append("".join(pairs[i:i + n]))
    else:
        for i in range(0, len(pairs), n):
            groups.append("".join(pairs[i:i + n]))
    return sep.join(groups)


def _exc_set_args(e, v):
    e.args = tuple(v)


# Percent formatting.

def _str_mod(fmt, args):
    return _percent(fmt, args, False)


def _bytes_mod(fmt, args):
    return _percent(fmt, args, True)


def _bytearray_mod(fmt, args):
    return bytearray(_percent(fmt, args, True))


def _pct_int(v, conv, label):
    t = type(v)
    if conv in "xXo":
        if _lookup(t, "__index__", _MISSING) is _MISSING:
            raise TypeError("%s: %%%s requires an integer, not %s" % (label, conv, _tfull(v)))
        return _index(v)
    if isinstance(v, int):
        return int.__index__(v)
    if isinstance(v, float):
        return int(v)
    if _lookup(t, "__index__", _MISSING) is not _MISSING:
        return _index(v)
    if _lookup(t, "__int__", _MISSING) is not _MISSING:
        return int(v)
    raise TypeError("%s: %%%s requires a real number, not %s" % (label, conv, _tfull(v)))


def _pct_float(v, conv, label):
    if isinstance(v, float):
        return float.__float__(v)
    t = type(v)
    if _lookup(t, "__float__", _MISSING) is not _MISSING:
        return float(v)
    if _lookup(t, "__index__", _MISSING) is not _MISSING:
        return float(_index(v))
    raise TypeError("%s: %%%s requires a real number, not %s" % (label, conv, _tfull(v)))


def _pct_unexpected(c, is_bytes):
    # Names an unexpected conversion character as CPython's error messages do.
    o = ord(c)
    if 0x20 <= o < 0x7F:
        return repr(c)
    if is_bytes:
        return "with code 0x%02x" % o
    if o > 0x7F and c.isprintable():
        return "%r (U+%04X)" % (c, o)
    return "U+%04X" % o


def _pct_star(items, ai, at, what):
    # Reads the `*` width or precision at `items[ai]` for the specifier at `at`.
    if ai >= len(items):
        raise TypeError("not enough arguments for format string (got %d)" % len(items))
    v = items[ai]
    if not isinstance(v, int):
        raise TypeError("format argument %d: * requires int, not %s" % (ai + 1, _tname(v)))
    big = v > 2147483647 or v < -2147483648 if what == "precision" else v > sys.maxsize or v < -sys.maxsize
    if big:
        raise OverflowError("format argument %d: too big for %s" % (ai + 1, what))
    return int.__index__(v)


def _pct_digits(fmt, i, n, at, what):
    # Returns (number, end) for the decimal digits at `fmt[i:]`.
    k = i
    while i < n and "0" <= fmt[i] <= "9":
        i += 1
    v = int(fmt[k:i]) if i > k else None
    if v is not None and v > (2147483647 if what == "precision" else sys.maxsize):
        raise ValueError("%s too big at position %d" % (what, at))
    return v, i


def _percent(fmt, args, is_bytes):
    if is_bytes:
        fmt = bytes(fmt).decode("latin-1")
    mapping = None
    if isinstance(args, tuple):
        items = args
    else:
        items = (args,)
        excluded = (str, bytes, bytearray) if is_bytes else (str,)
        if not isinstance(args, excluded) and _lookup(type(args), "__getitem__", _MISSING) is not _MISSING:
            mapping = args
    star_ok = isinstance(args, tuple)
    out = []
    n = len(fmt)
    i = 0
    ai = 0
    keyed = False
    while i < n:
        j = fmt.find("%", i)
        if j < 0:
            out.append(fmt[i:])
            break
        if j > i:
            out.append(fmt[i:j])
        i = j + 1
        stray = "stray % at position " + str(j)
        key = None
        if i < n and fmt[i] == "(":
            if mapping is None:
                raise TypeError("format requires a mapping, not %s" % _tname(args))
            depth = 1
            k = i + 1
            while k < n and depth:
                if fmt[k] == "(":
                    depth += 1
                elif fmt[k] == ")":
                    depth -= 1
                k += 1
            if depth:
                raise ValueError("stray %% or incomplete format key at position %d" % j)
            key = fmt[i + 1:k - 1]
            i = k
            keyed = True
            v = mapping[key.encode("latin-1") if is_bytes else key]
        flags = ""
        while i < n and fmt[i] in "-+ #0":
            flags += fmt[i]
            i += 1
        width = None
        if i < n and fmt[i] == "*":
            if key is not None:
                raise ValueError("* cannot be used with a parenthesised mapping key at position %d" % j)
            if not star_ok:
                raise TypeError("not enough arguments for format string (got 1)")
            width = _pct_star(items, ai, j, "width")
            ai += 1
            if width < 0:
                flags += "-"
                width = -width
            i += 1
        else:
            width, i = _pct_digits(fmt, i, n, j, "width")
        prec = None
        if i < n and fmt[i] == ".":
            i += 1
            if i < n and fmt[i] == "*":
                if key is not None:
                    raise ValueError("* cannot be used with a parenthesised mapping key at position %d" % j)
                if not star_ok:
                    raise TypeError("not enough arguments for format string (got 1)")
                prec = max(_pct_star(items, ai, j, "precision"), 0)
                ai += 1
                i += 1
            else:
                prec, i = _pct_digits(fmt, i, n, j, "precision")
                if prec is None:
                    prec = 0
        if i < n and fmt[i] in "hlL":
            i += 1
        if i >= n:
            raise ValueError(stray)
        conv = fmt[i]
        i += 1
        if conv == "%" and i == j + 2:
            out.append("%")
            continue
        if key is not None:
            label = "format argument " + repr(key.encode("latin-1") if is_bytes else key)
        else:
            if keyed and mapping is not None:
                raise ValueError("format requires a parenthesised mapping key at position %d" % j)
            if ai >= len(items):
                raise TypeError("not enough arguments for format string (got %d)" % len(items))
            v = items[ai]
            ai += 1
            label = "format argument " + str(ai) if star_ok else "format argument"
        if conv not in ("sradiuoxXeEfFgGcb" if is_bytes else "sradiuoxXeEfFgGc"):
            if "a" <= conv <= "z" or "A" <= conv <= "Z":
                raise ValueError("unsupported format %%%s at position %d" % (conv, j))
            raise ValueError("%s or unexpected format character %s at position %d"
                             % (stray, _pct_unexpected(conv, is_bytes), i - 1))
        out.append(_pct_one(v, conv, flags, width, prec, is_bytes, label))
    if ai < len(items) and mapping is None:
        raise TypeError("not all arguments converted during %s formatting (required %d, got %d)"
                        % ("bytes" if is_bytes else "string", ai, len(items)))
    s = "".join(out)
    if is_bytes:
        return s.encode("latin-1")
    return s


def _pct_bytes(v, label):
    # The bytes that `%b` and `%s` insert, decoded as latin-1.
    if isinstance(v, (bytes, bytearray)):
        return bytes(v).decode("latin-1")
    t = type(v)
    if isinstance(v, memoryview) or _lookup(t, "__bytes__", _MISSING) is not _MISSING or \
            _lookup(t, "__buffer__", _MISSING) is not _MISSING:
        return bytes(v).decode("latin-1")
    raise TypeError("%s: %%b requires a bytes-like object, or an object that implements __bytes__, not %s"
                    % (label, _tname(v)))


def _pct_char(v, is_bytes, label):
    if is_bytes:
        if isinstance(v, (bytes, bytearray)):
            if len(v) == 1:
                return chr(v[0])
            raise TypeError("%s: %%c requires an integer in range(256) or a single byte, not a %s object of length %d"
                            % (label, _tname(v), len(v)))
        if _lookup(type(v), "__index__", _MISSING) is _MISSING:
            raise TypeError("%s: %%c requires an integer in range(256) or a single byte, not %s"
                            % (label, _tfull(v)))
        o = _index(v)
        if not 0 <= o < 256:
            raise OverflowError("%s: %%c argument not in range(256)" % label)
        return chr(o)
    if isinstance(v, str):
        if len(v) != 1:
            raise TypeError("%s: %%c requires an integer or a unicode character, not a string of length %d"
                            % (label, len(v)))
        return str.__str__(v)
    if _lookup(type(v), "__index__", _MISSING) is _MISSING:
        raise TypeError("%s: %%c requires an integer or a unicode character, not %s" % (label, _tfull(v)))
    o = _index(v)
    if not 0 <= o <= 0x10FFFF:
        raise OverflowError("%s: %%c argument not in range(0x110000)" % label)
    return chr(o)


def _pct_one(v, conv, flags, width, prec, is_bytes, label):
    left = "-" in flags
    if conv in "srab":
        if conv == "r" or conv == "a":
            s = ascii(v) if (conv == "a" or is_bytes) else repr(v)
        elif is_bytes:
            s = _pct_bytes(v, label)
        else:
            s = str(v)
        if prec is not None:
            s = s[:prec]
    elif conv in "diu":
        s = _pct_num(_pct_int(v, conv, label), "d", flags, prec)
    elif conv in "xXo":
        s = _pct_num(_pct_int(v, conv, label), conv, flags, prec)
    elif conv in "eEfFgG":
        x = _pct_float(v, conv, label)
        spec = ""
        if "+" in flags:
            spec += "+"
        elif " " in flags:
            spec += " "
        if "#" in flags:
            spec += "#"
        spec += "." + str(6 if prec is None else prec) + conv
        s = format(x, spec)
    else:
        s = _pct_char(v, is_bytes, label)
    if width is not None and len(s) < width:
        pad = width - len(s)
        if left:
            s = s + " " * pad
        elif "0" in flags and conv not in "srabc":
            sign = ""
            body = s
            if body[:1] in "+- ":
                sign = body[0]
                body = body[1:]
            prefix = ""
            if body[:2] in ("0x", "0X", "0o"):
                prefix = body[:2]
                body = body[2:]
            s = sign + prefix + "0" * pad + body
        else:
            s = " " * pad + s
    return s


def _pct_num(n, conv, flags, prec):
    neg = n < 0
    if neg:
        n = -n
    if conv == "d":
        digits = str(n)
    elif conv == "o":
        digits = oct(n)[2:]
    else:
        digits = hex(n)[2:]
        if conv == "X":
            digits = digits.upper()
    if prec is not None and len(digits) < prec:
        digits = "0" * (prec - len(digits)) + digits
    if "#" in flags:
        if conv == "o":
            digits = "0o" + digits
        elif conv == "x":
            digits = "0x" + digits
        elif conv == "X":
            digits = "0X" + digits
    sign = "-" if neg else ("+" if "+" in flags else (" " if " " in flags else ""))
    return sign + digits


def _minmax(name, args, key, default, better):
    if not args:
        raise TypeError("%s expected at least 1 argument, got 0" % name)
    if len(args) == 1:
        it = iter(args[0])
    else:
        if default is not _MISSING:
            raise TypeError("Cannot specify a default for %s() with multiple positional arguments" % name)
        it = iter(args)
    best = _MISSING
    best_key = None
    for x in it:
        k = x if key is None else key(x)
        if best is _MISSING or better(k, best_key):
            best = x
            best_key = k
    if best is _MISSING:
        if default is not _MISSING:
            return default
        raise ValueError("%s() iterable argument is empty" % name)
    return best


def _gt(a, b):
    return a > b


def _lt(a, b):
    return a < b


def _fsum_from(f, x, it):
    # Neumaier's compensated sum, as CPython's sum() adds floats. The caller found `x` an int
    # or a float. One loop drains `it`, since each `for` over a Python iterator calls __iter__.
    c = 0.0
    x = float(x)
    t = f + x
    if (f if f >= 0.0 else -f) >= (x if x >= 0.0 else -x):
        c += (f - t) + x
    else:
        c += (x - t) + f
    f = t
    for x in it:
        tx = type(x)
        if tx is int:
            x = float(x)
        elif tx is not float:
            if c and c - c == 0.0:
                f += c
            result = f + x
            for y in it:
                result = result + y
            return result
        t = f + x
        if (f if f >= 0.0 else -f) >= (x if x >= 0.0 else -x):
            c += (f - t) + x
        else:
            c += (x - t) + f
        f = t
    if c and c - c == 0.0:
        f += c
    return f


def _dir_names(o):
    names = set()
    d = getattr(o, "__dict__", None)
    if isinstance(d, (dict, _MappingProxy)):
        names.update(d.keys())
    classes = o.__mro__ if isinstance(o, type) else type(o).__mro__
    for c in classes:
        names.update(_native.class_dict(c).keys())
    return list(names)


def _object_dir(o):
    return _dir_names(o)


async def _anext_default(aw, default):
    try:
        return await aw
    except StopAsyncIteration:
        return default


def _awaitable(v):
    # A generator whose code carries CO_ITERABLE_COROUTINE awaits as it is (`types.coroutine`).
    if type(v) is _generator_type and v.gi_code.co_flags & 0x100:
        return v
    f = _lookup(type(v), "__await__", _MISSING)
    if f is _MISSING:
        raise TypeError("'%s' object can't be awaited" % _tname(v))
    r = _call_dunder(f, v)
    if _lookup(type(r), "__next__", _MISSING) is _MISSING:
        raise TypeError("__await__() returned non-iterator of type '%s'" % _tname(r))
    return r


def _anext_awaitable(v):
    f = _lookup(type(v), "__anext__", _MISSING)
    if f is _MISSING:
        raise TypeError("'async for' requires an iterator with __anext__ method, got " + _tname(v))
    return _call_dunder(f, v)


# Exceptions.

def _exc_repr(e):
    name = type(e).__name__
    a = e.args
    if len(a) == 1:
        return "%s(%r)" % (name, a[0])
    return name + repr(a)


def _exc_add_note(e, note):
    if not isinstance(note, str):
        raise TypeError("note must be a str, not '%s'" % _tname(note))
    notes = e.__dict__.get("__notes__") if True else None
    if notes is None:
        notes = []
        e.__notes__ = notes
    notes.append(note)


def _attr_or(e, name, default):
    return e.__dict__.get(name, default)


def _oserror_init(self, *args):
    BaseException.__init__(self, *args)
    d = _native.exc_attrs(self)
    if 2 <= len(args) <= 5:
        d["errno"] = args[0]
        d["strerror"] = args[1]
        if len(args) >= 3 and args[2] is not None:
            if isinstance(self, BlockingIOError) and _lookup(type(args[2]), "__index__", _MISSING) is not _MISSING:
                d["characters_written"] = _index(args[2])
            else:
                d["filename"] = args[2]
                self.args = args[:2]
        if len(args) >= 5:
            d["filename2"] = args[4]


def _oserror_str(self):
    d = _native.exc_attrs(self)
    if "strerror" in d:
        if d.get("filename2") is not None:
            return "[Errno %s] %s: %r -> %r" % (d["errno"], d["strerror"], d.get("filename"), d["filename2"])
        if d.get("filename") is not None:
            return "[Errno %s] %s: %r" % (d["errno"], d["strerror"], d["filename"])
        return "[Errno %s] %s" % (d["errno"], d["strerror"])
    return BaseException.__str__(self)


def _oserror_new(cls, *args, **kw):
    if cls is OSError and 2 <= len(args) <= 5:
        sub = _ERRNO_CLASS.get(args[0])
        if sub is not None:
            cls = sub
    return BaseException.__new__(cls, *args, **kw)


def _ue_init(self, *args):
    translate = isinstance(self, UnicodeTranslateError)
    n = 4 if translate else 5
    if len(args) != n:
        raise TypeError("function takes exactly %d arguments (%d given)" % (n, len(args)))
    if not translate:
        encoding, obj, start, end, reason = args
        if not isinstance(encoding, str):
            raise TypeError("argument 1 must be str, not %s" % _tname(encoding))
    else:
        obj, start, end, reason = args
        encoding = None
    if isinstance(self, UnicodeDecodeError):
        if isinstance(obj, str) or _lookup(type(obj), "__buffer__", _MISSING) is _MISSING and not isinstance(obj, (bytes, bytearray)):
            raise TypeError("a bytes-like object is required, not '%s'" % _tname(obj))
        obj = bytes(obj)
    elif not isinstance(obj, str):
        raise TypeError("argument %d must be str, not %s" % (n - 3, _tname(obj)))
    for v in (start, end):
        if not isinstance(v, int):
            raise TypeError("'%s' object cannot be interpreted as an integer" % _tname(v))
    if not isinstance(reason, str):
        raise TypeError("argument %d must be str, not %s" % (n, _tname(reason)))
    BaseException.__init__(self, *args)
    self.encoding, self.object, self.start, self.end, self.reason = encoding, obj, start, end, reason


def _ute_str(self):
    if self.end == self.start + 1 and 0 <= self.start < len(self.object):
        o = ord(self.object[self.start])
        ch = "\\x%02x" % o if o < 0x100 else "\\u%04x" % o if o < 0x10000 else "\\U%08x" % o
        return "can't translate character '%s' in position %d: %s" % (ch, self.start, self.reason)
    return "can't translate characters in position %d-%d: %s" % (self.start, self.end - 1, self.reason)


def _uee_str(self):
    s = self.object
    if self.end == self.start + 1 and 0 <= self.start < len(s):
        o = ord(s[self.start])
        if o < 0x100:
            ch = "\\x%02x" % o
        elif o < 0x10000:
            ch = "\\u%04x" % o
        else:
            ch = "\\U%08x" % o
        return "'%s' codec can't encode character '%s' in position %d: %s" % (self.encoding, ch, self.start, self.reason)
    return "'%s' codec can't encode characters in position %d-%d: %s" % (self.encoding, self.start, self.end - 1, self.reason)


def _ude_str(self):
    if self.end == self.start + 1 and 0 <= self.start < len(self.object):
        return "'%s' codec can't decode byte 0x%02x in position %d: %s" % (self.encoding, self.object[self.start], self.start, self.reason)
    return "'%s' codec can't decode bytes in position %d-%d: %s" % (self.encoding, self.start, self.end - 1, self.reason)


def _syntax_init(self, *args):
    BaseException.__init__(self, *args)
    self.msg = args[0] if args else None
    if len(args) == 2:
        d = tuple(args[1])
        if len(d) < 4:
            raise TypeError("function takes at least 4 arguments (%d given)" % len(d))
        if len(d) > 6:
            raise TypeError("function takes at most 6 arguments (%d given)" % len(d))
        names = ("filename", "lineno", "offset", "text", "end_lineno", "end_offset")
        for i in range(len(names)):
            setattr(self, names[i], d[i] if i < len(d) else None)


def _syntax_str(self):
    msg = self.args[0] if self.args else ""
    if len(self.args) == 2 and isinstance(self.args[1], tuple):
        fname = self.args[1][0]
        line = self.args[1][1]
        if fname is not None and line is not None:
            return "%s (%s, line %s)" % (msg, fname.rsplit("/", 1)[-1], line)
    return str(msg)


def _import_error_str(self):
    if len(self.args) == 1 or not self.args:
        return BaseException.__str__(self) if self.args else ""
    return BaseException.__str__(self)


def _exc_attr(name):
    # A slot attribute of an exception, None until set, which `__dict__` leaves out.
    def get(self):
        return _native.exc_attrs(self).get(name)

    def set(self, v):
        _native.exc_attrs(self)[name] = v

    def delete(self):
        _native.exc_attrs(self).pop(name, None)
    return property(get, set, delete)




def _str_format(self, /, *args, **kwargs):
    if not isinstance(self, str):
        raise TypeError("descriptor 'format' for 'str' objects doesn't apply to a '%s' object" % _tname(self))
    return _vformat(self, args, kwargs, [0, 0], 2)


def _str_format_map(self, mapping):
    if not isinstance(self, str):
        raise TypeError("descriptor 'format_map' for 'str' objects doesn't apply to a '%s' object" % _tname(self))
    return _vformat(self, (), mapping, [0, 0], 2)


def _vformat(s, args, kwargs, auto, depth):
    # `auto` holds the next automatic index and the numbering mode: 0 unset, 1 automatic,
    # 2 manual, which a format string may not mix.
    if depth < 0:
        raise ValueError("Max string recursion exceeded")
    out = []
    i = 0
    n = len(s)
    while i < n:
        c = s[i]
        if c == "{":
            if i + 1 < n and s[i + 1] == "{":
                out.append("{")
                i += 2
                continue
            if i + 1 == n:
                raise ValueError("Single '{' encountered in format string")
            j = i + 1
            level = 1
            while j < n:
                if s[j] == "{":
                    level += 1
                elif s[j] == "}":
                    level -= 1
                    if level == 0:
                        break
                j += 1
            if level:
                raise ValueError("expected '}' before end of string")
            out.append(_format_field(s[i + 1:j], args, kwargs, auto, depth))
            i = j + 1
        elif c == "}":
            if i + 1 < n and s[i + 1] == "}":
                out.append("}")
                i += 2
                continue
            raise ValueError("Single '}' encountered in format string")
        else:
            j = i
            while j < n and s[j] != "{" and s[j] != "}":
                j += 1
            out.append(s[i:j])
            i = j
    return "".join(out)


def _format_field(field, args, kwargs, auto, depth):
    n = len(field)
    i = 0
    while i < n and field[i] != "!" and field[i] != ":":
        if field[i] == "[":
            while i < n and field[i] != "]":
                i += 1
            if i == n:
                raise ValueError("Missing ']' in format string")
        i += 1
    name = field[:i]
    conv = None
    spec = ""
    if i < n and field[i] == "!":
        if i + 1 >= n:
            raise ValueError("end of string while looking for conversion specifier")
        conv = field[i + 1]
        if i + 2 < n and field[i + 2] != ":":
            raise ValueError("expected ':' after conversion specifier")
        spec = field[i + 3:]
    elif i < n:
        spec = field[i + 1:]
    obj = _format_lookup(name, args, kwargs, auto)
    if conv is not None:
        if conv == "r":
            obj = repr(obj)
        elif conv == "s":
            obj = str(obj)
        elif conv == "a":
            obj = ascii(obj)
        else:
            raise ValueError("Unknown conversion specifier %s" % conv)
    if "{" in spec:
        spec = _vformat(spec, args, kwargs, auto, depth - 1)
    return format(obj, spec)


def _format_lookup(name, args, kwargs, auto):
    n = len(name)
    i = 0
    while i < n and name[i] != "." and name[i] != "[":
        i += 1
    first = name[:i]
    if first == "":
        if auto[1] == 2:
            raise ValueError("cannot switch from manual field specification to automatic field numbering")
        auto[1] = 1
        index = auto[0]
        auto[0] += 1
        obj = _format_positional(args, index)
    elif first.isdigit():
        if auto[1] == 1:
            raise ValueError("cannot switch from automatic field numbering to manual field specification")
        auto[1] = 2
        obj = _format_positional(args, int(first))
    else:
        obj = kwargs[first]
    while i < n:
        if name[i] == ".":
            j = i + 1
            while j < n and name[j] != "." and name[j] != "[":
                j += 1
            attr = name[i + 1:j]
            if attr == "":
                raise ValueError("Empty attribute in format string")
            obj = getattr(obj, attr)
            i = j
        elif name[i] == "[":
            j = name.find("]", i)
            if j < 0:
                raise ValueError("Missing ']' in format string")
            key = name[i + 1:j]
            if key == "":
                raise ValueError("Empty attribute in format string")
            obj = obj[int(key)] if key.isdigit() else obj[key]
            i = j + 1
            if i < n and name[i] != "." and name[i] != "[":
                raise ValueError("Only '.' or '[' may follow ']' in format field specifier")
        else:
            raise ValueError("Only '.' or '[' may follow ']' in format field specifier")
    return obj


def _format_positional(args, index):
    if index >= len(args):
        raise IndexError("Replacement index %d out of range for positional args tuple" % index)
    return args[index]


def _set_base(self):
    return set if isinstance(self, set) else frozenset


def _set_union(self, *others):
    r = set(self)
    for o in others:
        for x in o:
            r.add(x)
    return r if isinstance(self, set) else frozenset(r)


def _set_intersection(self, *others):
    r = set(self)
    for o in others:
        o = o if isinstance(o, (set, frozenset)) else set(o)
        r = {x for x in r if x in o}
    return r if isinstance(self, set) else frozenset(r)


def _set_difference(self, *others):
    r = set(self)
    for o in others:
        for x in o:
            r.discard(x)
    return r if isinstance(self, set) else frozenset(r)


def _set_symmetric_difference(self, other):
    r = set(self)
    for x in set(other):
        if x in r:
            r.discard(x)
        else:
            r.add(x)
    return r if isinstance(self, set) else frozenset(r)


def _set_issubset(self, other):
    if not isinstance(other, (set, frozenset)):
        other = set(other)
    return len(self) <= len(other) and all(x in other for x in self)


def _set_issuperset(self, other):
    if not isinstance(other, (set, frozenset)):
        other = set(other)
    return all(x in self for x in other)


def _set_update(self, *others):
    for o in others:
        for x in o:
            self.add(x)


def _set_intersection_update(self, *others):
    r = _set_intersection(self, *others)
    self.clear()
    _set_update(self, r)


def _set_difference_update(self, *others):
    for o in others:
        for x in list(o):
            self.discard(x)


def _set_symmetric_difference_update(self, other):
    for x in set(other):
        if x in self:
            self.discard(x)
        else:
            self.add(x)


def _set_binop(a, b, op, inplace):
    # Set algebra for sets whose keys compare in Python. `op` indexes `_BIN`.
    sym = _BIN[op][3]
    if sym not in ("|", "&", "-", "^"):
        return _binary(a, b, op, inplace)
    if inplace and isinstance(a, set):
        if sym == "|":
            _set_update(a, b)
        elif sym == "&":
            _set_intersection_update(a, b)
        elif sym == "-":
            _set_difference_update(a, b)
        else:
            _set_symmetric_difference_update(a, b)
        return a
    if sym == "|":
        return _set_union(a, b)
    if sym == "&":
        return _set_intersection(a, b)
    if sym == "-":
        return _set_difference(a, b)
    return _set_symmetric_difference(a, b)


def _set_compare(a, b, op):
    # Comparisons of sets whose keys compare in Python. `op` indexes `_CMP`.
    sym = _CMP[op][2]
    if sym == "==":
        return _container_equal(a, b)
    if sym == "!=":
        return not _container_equal(a, b)
    if sym == "<=":
        return _set_issubset(a, b)
    if sym == "<":
        return len(a) < len(b) and _set_issubset(a, b)
    if sym == ">=":
        return _set_issuperset(a, b)
    return len(a) > len(b) and _set_issuperset(a, b)


def _dict_fromkeys(cls, iterable, value=None):
    d = cls()
    for k in iterable:
        d[k] = value
    return d


def _view_repr(self):
    return "%s(%r)" % (type(self).__name__, list(self))


def _slice_repr(self):
    return "slice(%r, %r, %r)" % (self.start, self.stop, self.step)


# Bytes methods run the str method on a text whose bytes above 127 map to private-use
# characters, which have no case and are neither letters, digits nor spaces. So do the
# separators 0x1C to 0x1F, which str counts as whitespace and bytes does not.
def _b2s(b):
    return "".join([chr(c) if c < 128 and not 0x1C <= c <= 0x1F else chr(0xE000 + c)
                    for c in b])


# Bytes split lines only at \n and \r, where str also splits at \v and \f.
_BYTES_LINES = {0x0B: 0xE00B, 0x0C: 0xE00C}


def _s2b(s, cls):
    r = bytes([o if o < 128 else o - 0xE000 for o in [ord(c) for c in s]])
    return bytearray(r) if cls is bytearray else r


def _bytes_arg(a):
    if isinstance(a, (bytes, bytearray, memoryview)):
        return _b2s(bytes(a))
    if isinstance(a, str):
        raise TypeError("a bytes-like object is required, not 'str'")
    if isinstance(a, tuple):
        return tuple([_bytes_arg(x) for x in a])
    return a


def _bytes_back(r, cls):
    if isinstance(r, str):
        return _s2b(r, cls)
    if isinstance(r, list):
        return [_bytes_back(x, cls) for x in r]
    if isinstance(r, tuple):
        return tuple([_bytes_back(x, cls) for x in r])
    return r


_BYTE_NEEDLE = ("find", "rfind", "index", "rindex", "count")


_STRIPS = frozenset(("strip", "lstrip", "rstrip"))


def _bytes_method(name):
    def method(self, *args, **kwargs):
        cls = bytearray if isinstance(self, bytearray) else bytes
        s = _b2s(self)
        if name == "splitlines":
            s = s.translate(_BYTES_LINES)
        args = tuple([_bytes_arg(a) for a in args])
        # A search takes a byte value as its needle.
        if name in _BYTE_NEEDLE and args and not isinstance(args[0], str):
            n = _index(args[0])
            if not 0 <= n < 256:
                raise ValueError("byte must be in range(0, 256)")
            args = (chr(n),) + args[1:]
        for k in kwargs:
            kwargs[k] = _bytes_arg(kwargs[k])
        return _bytes_back(getattr(s, name)(*args, **kwargs), cls)
    method.__name__ = name
    if name not in _STRIPS:
        return method

    def strip(self, *args, **kwargs):
        # CPython's strip methods return an exact bytes object itself when nothing strips.
        r = method(self, *args, **kwargs)
        if type(self) is bytes and len(r) == len(self):
            return self
        return r
    strip.__name__ = name
    return strip


def _bytes_join(self, items):
    cls = bytearray if isinstance(self, bytearray) else bytes
    parts = []
    i = 0
    for x in items:
        if not isinstance(x, (bytes, bytearray, memoryview)):
            raise TypeError("sequence item %d: expected a bytes-like object, %s found" % (i, _tname(x)))
        parts.append(bytes(x))
        i += 1
    r = []
    first = True
    for p in parts:
        if not first:
            r.extend(self)
        r.extend(p)
        first = False
    return cls(r)


def _bytes_fromhex(cls, s):
    if not isinstance(s, str):
        if isinstance(s, (bytes, bytearray)) or _lookup(type(s), "__buffer__", _MISSING) is not _MISSING:
            s = bytes(memoryview(s)).decode("latin-1")
        else:
            raise TypeError("fromhex() argument must be str or bytes-like, not %s" % _tname(s))
    # Only ASCII whitespace separates digits, as CPython's Py_ISSPACE.
    out = []
    i = 0
    n = len(s)
    while i < n:
        if s[i] in " \t\n\r\x0b\x0c":
            i += 1
            continue
        top = _HEX_DIGITS.find(s[i].lower()) if s[i].isascii() else -1
        if top < 0:
            raise ValueError("non-hexadecimal number found in fromhex() arg at position %d" % i)
        if i + 1 >= n:
            raise ValueError("fromhex() arg must contain an even number of hexadecimal digits")
        bot = _HEX_DIGITS.find(s[i + 1].lower()) if s[i + 1].isascii() else -1
        if bot < 0:
            raise ValueError("non-hexadecimal number found in fromhex() arg at position %d" % (i + 1))
        out.append(top * 16 + bot)
        i += 2
    return cls(bytes(out))


_HEX_DIGITS = "0123456789abcdef"


def _exec_buffer(src, g, l, is_eval):
    if isinstance(src, (bytes, bytearray)):
        src = _source_text(bytes(src), "<string>")
    elif not isinstance(src, memoryview):
        raise TypeError("%s() arg 1 must be a string, bytes or code object" % ("eval" if is_eval else "exec"))
    else:
        src = src.tobytes()
    if is_eval:
        return eval(src, g, l)
    return exec(src, g, l)


def _compile_bytes(src, filename, mode, flags, dont_inherit, optimize):
    name = filename if isinstance(filename, str) else bytes(filename).decode("utf-8", "surrogateescape")
    text = _source_text(bytes(src), name)
    return compile(text, filename, mode, flags, dont_inherit, optimize)


def _source_normal_name(name):
    # The names CPython's tokenizer treats as UTF-8 and Latin-1, from its first 12 characters.
    buf = name[:12].replace("_", "-").lower()
    if buf == "utf-8" or buf.startswith("utf-8-"):
        return "utf-8"
    if buf in ("latin-1", "iso-8859-1", "iso-latin-1") or buf.startswith(
            ("latin-1-", "iso-8859-1-", "iso-latin-1-")):
        return "iso-8859-1"
    return name


def _source_cookie(line):
    # The encoding a comment line declares, as PEP 263's `coding[:=]name`, or None.
    i = 0
    n = len(line)
    while i < n and line[i] in b" \t\x0c":
        i += 1
    if i == n or line[i] != 35:
        return None
    at = line.find(b"coding")
    while at >= 0:
        k = at + 6
        if k < n and line[k] in b":=":
            k += 1
            while k < n and line[k] in b" \t":
                k += 1
            start = k
            while k < n and (line[k:k + 1].isalnum() or line[k] in b"-_."):
                k += 1
            if k > start:
                return _source_normal_name(line[start:k].decode("ascii"))
        at = line.find(b"coding", at + 1)
    return None


def _source_blank(line):
    # Whether a line holds only a comment or blanks, after which the next may declare.
    stripped = line.lstrip(b" \t\x0c")
    return not stripped or stripped[:1] in (b"#", b"\r")


def _source_error(msg, filename, data, lineno, bom):
    line = data.split(b"\n")[lineno - 1] if lineno else b""
    text = line.decode("utf-8", "replace")
    if bom and lineno == 1:
        text = text.removeprefix("\ufeff")
    return SyntaxError(msg, (filename, lineno, None, text))


def _source_text(data, filename):
    # A source's text, decoded as CPython's tokenizer decodes bytes: a UTF-8 BOM, else the
    # encoding a comment in the first two lines declares, else UTF-8.
    bom = data.startswith(b"\xef\xbb\xbf")
    body = data[3:] if bom else data
    lines = body.split(b"\n", 2)
    enc = _source_cookie(lines[0])
    lineno = 1
    if enc is None and len(lines) > 1 and _source_blank(lines[0]):
        enc = _source_cookie(lines[1])
        lineno = 2
    if bom and enc is not None and enc != "utf-8":
        raise _source_error("encoding problem: %s with BOM" % enc, filename, data, lineno, bom)
    if enc is None or enc == "utf-8":
        try:
            return body.decode("utf-8")
        except UnicodeDecodeError as e:
            line = body.count(b"\n", 0, e.start) + 1
            msg = ("Non-UTF-8 code starting with '\\x%02x' on line %d, but no encoding declared; "
                   "see https://peps.python.org/pep-0263/ for details" % (body[e.start], line))
            raise _source_error(msg, filename, data, line, bom) from None
    where = (filename, 0, -1, None)
    try:
        return body.decode(enc)
    except (LookupError, UnicodeDecodeError) as e:
        raise SyntaxError(str(e), where) from None


def _sys_exit(code=None, /):
    # The status becomes the exception's arguments as CPython's `PyErr_SetObject` builds them.
    if code is None:
        raise SystemExit
    if type(code) is tuple:
        raise SystemExit(*code)
    raise SystemExit(code)


def _sys_intern(s):
    if type(s) is not str:
        raise TypeError("intern() argument must be str, not %s" % _tname(s))
    return _native.str_intern(s)


# The limit `sys.setrecursionlimit` set last, which the machine bounds at its own depth.
_recursion_limit = [1000]


def _sys_getrecursionlimit():
    return _recursion_limit[0]


def _sys_setrecursionlimit(n):
    if not isinstance(n, int):
        raise TypeError("'%s' object cannot be interpreted as an integer" % _tname(n))
    if n < 1:
        raise ValueError("recursion limit must be greater or equal than 1")
    _native.recursion_limit(min(n, 1 << 30))
    _recursion_limit[0] = n


def _sys_exc_info():
    e = sys.exception()
    if e is None:
        return (None, None, None)
    return (type(e), e, e.__traceback__)


def _sys_exception():
    return _native.exc_get()


# Setup, after every helper exists.

_B = _native.builtins
sys = _native.sys
_lookup = _native.lookup
_hash = _native.hash_call
_MISSING = object()
len = len
repr = repr
str = str
iter = iter
getattr = getattr


_function_type = type(_f)
_builtin_type = type(len)
_method_descriptor_type = type(list.append)


_export(__build_class__)


_object_init = _lookup(object, "__init__", _MISSING)


_M64 = (1 << 64) - 1


# Lazy imports (PEP 810). A `lazy import` binds a `lazy_import` object, and the machine imports
# it when a global or module attribute read finds it, then stores the result in its place.

# Whether `sys.set_lazy_imports("all")` holds, the mode's name, and the filter.
_lazy_state = [False, "normal", None]


class lazy_import:
    __slots__ = ("_lz_name", "_lz_globals", "_lz_fromlist", "_lz_level", "_lz_parent",
                 "_lz_attr", "_lz_full", "_lz_tracked")

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create 'lazy_import' instances")

    def __repr__(self):
        return "<lazy_import %r>" % self._lz_full

    def __getattr__(self, name):
        raise AttributeError("cannot access attribute %r on unresolved lazy import %r"
                             % (name, self._lz_full))

    def resolve(self):
        """Imports the module or name and returns it."""
        chain = []
        o = self
        while o._lz_parent is not None:
            chain.append(o)
            o = o._lz_parent
        # One thread resolves at a time, so another one waits for a module being imported. A
        # resolution that reaches its own object again is a cycle.
        with _lazy_get_lock():
            if _lazy_is_busy(self):
                raise ImportError("cannot import name %r (most likely due to a circular import)"
                                  % o._lz_full)
            _lazy_busy.append(self)
            try:
                imp = _lazy_import_func(o._lz_globals)
                value = imp(o._lz_name, o._lz_globals, None, o._lz_fromlist, o._lz_level)
                _lazy_untrack(o)
                for link in reversed(chain):
                    value = _lazy_attr(value, link._lz_attr)
                    _lazy_untrack(link)
            except Exception as e:
                _lazy_blame(e, self, o)
                raise
            finally:
                _lazy_busy.remove(self)
        return value


_lazy_type = lazy_import
del lazy_import
# The lock of resolutions, made on first use, and the objects being resolved.
_lazy_lock = [None]
_lazy_busy = []


def _lazy_get_lock():
    lock = _lazy_lock[0]
    if lock is None:
        import _thread
        lock = _lazy_lock[0] = _thread.RLock()
    return lock


def _lazy_import_func(globals):
    b = globals.get("__builtins__", _B) if type(globals) is dict else _B
    f = b.get("__import__") if type(b) is dict else getattr(b, "__import__", None)
    return __import__ if f is None else f


def _lazy_blame(e, lazy, root):
    # A failed resolution names the lazy import: as the error's cause, or in a note when the
    # error already chains another one.
    if e.__cause__ is None and e.__context__ is None and not e.__suppress_context__:
        e.__cause__ = ImportError("lazy import of %r raised an exception during resolution"
                                  % lazy._lz_full)
        return
    g = root._lz_globals
    where = g.get("__file__") or g.get("__name__") or "<unknown>"
    e.add_note("lazy import of %r declared in %s" % (lazy._lz_full, where))


def _lazy_attr(value, attr):
    # An attribute that is not there yet may be a submodule, as `from m import sub` finds it.
    try:
        return getattr(value, attr)
    except AttributeError:
        pass
    name = getattr(value, "__name__", None)
    if type(name) is str:
        full = name + "." + attr
        if full not in sys.modules:
            try:
                __import__(full)
            except ModuleNotFoundError as e:
                if e.name != full:
                    raise
        if full in sys.modules:
            return sys.modules[full]
    file = getattr(value, "__file__", None)
    raise ImportError("cannot import name %r from %r (%s)"
                      % (attr, name, file or "unknown location"), name=name)


def _lazy_module_getattr(module, key):
    # A module attribute read that misses: a pending lazy submodule imports now, before the
    # module's own `__getattr__` runs.
    d = module.__dict__
    name = d.get("__name__")
    full = name + "." + key if type(name) is str else None
    if full is not None and "__path__" in d and full in sys.lazy_modules:
        try:
            __import__(full)
            return sys.modules[full]
        except ModuleNotFoundError as e:
            if e.name != full:
                raise
    hook = d.get("__getattr__")
    if hook is not None:
        return hook(key)
    _module_getattr_error(module, key)


def _lazy_untrack(o):
    # The names this object tracked, and every tracked module some import loaded since.
    for name in o._lz_tracked:
        sys.lazy_modules.discard(name)
    for name in [n for n in sys.lazy_modules if type(n) is str and n in sys.modules]:
        sys.lazy_modules.discard(name)


def _lazy_new(name, globals, fromlist, level, parent, attr, full):
    o = object.__new__(_lazy_type)
    o._lz_name = name
    o._lz_globals = globals
    o._lz_fromlist = fromlist
    o._lz_level = level
    o._lz_parent = parent
    o._lz_attr = attr
    o._lz_full = full
    o._lz_tracked = ()
    return o


def _lazy_resolved_name(name, globals, level):
    if level == 0:
        return name
    package = globals.get("__package__") if type(globals) is dict else None
    if package is None and type(globals) is dict:
        spec = globals.get("__spec__")
        package = spec.parent if spec is not None else globals.get("__name__", "")
    base = package.rsplit(".", level - 1)
    if len(base) < level:
        raise ImportError("attempted relative import beyond top-level package")
    return base[0] + "." + name if name else base[0]


def _lazy_track(o, full, top):
    # Each module of the name that is not loaded yet, past the top one of a dotted name.
    parts = full.split(".")
    tracked = []
    for i in range(1 if top or len(parts) == 1 else 2, len(parts) + 1):
        prefix = ".".join(parts[:i])
        if prefix not in sys.modules:
            sys.lazy_modules.add(prefix)
            tracked.append(prefix)
    o._lz_tracked = tuple(tracked)


@_export
def __lazy_import__(name, globals=None, locals=None, fromlist=(), level=0):
    """Lazily imports a module.

Returns either the module to be imported or a imp.lazy_module object
which indicates the module to be lazily imported."""
    if type(name) is not str:
        raise TypeError("module name must be a string, not %s" % _tname(name))
    if globals is not None and type(globals) is not dict:
        raise TypeError("globals must be a dict, not %s" % _tname(globals))
    if level < 0:
        raise ValueError("level must be >= 0")
    if type(fromlist) is str:
        fromlist = (fromlist,)
    if fromlist:
        for item in fromlist:
            if type(item) is not str:
                raise TypeError("Item in ``from list'' must be str, not %s" % _tname(item))
    g = {} if globals is None else globals
    full = _lazy_resolved_name(name, g, level)
    filt = _lazy_state[2]
    if filt is not None and not filt(g.get("__name__"), full, fromlist or None):
        return _lazy_import_func(g)(name, globals, locals, fromlist, level)
    o = _lazy_new(name, g, tuple(fromlist) if fromlist else None, level, None, None, full)
    _lazy_track(o, full, bool(fromlist))
    return o


def _lazy_import_name(name, globals, locals, fromlist, level, explicit):
    # The import statement's step: a lazy object, or the module when the import is eager.
    if explicit and locals is not None and locals is not globals:
        raise SyntaxError("'lazy import' is only allowed at module level")
    if not explicit and not _lazy_state[0]:
        modules = globals.get("__lazy_modules__")
        if modules is None or _lazy_resolved_name(name, globals, level) not in modules:
            return _lazy_import_func(globals)(name, globals, locals, fromlist, level)
    return __lazy_import__(name, globals, locals, fromlist if fromlist is not None else (), level)


def _lazy_from(lazy, attr):
    # `from` on a lazy module: a lazy name, which imports the module when read.
    if lazy._lz_fromlist is None:
        return _lazy_new(None, None, None, 0, lazy, attr, lazy._lz_full)
    full = lazy._lz_full + "." + attr
    o = _lazy_new(None, None, None, 0, lazy, attr, full)
    module = sys.modules.get(lazy._lz_full)
    if module is None or not hasattr(module, attr):
        _lazy_track(o, full, True)
        o._lz_tracked = tuple(n for n in o._lz_tracked if n not in lazy._lz_tracked)
    return o


def _lazy_is_busy(lazy):
    # Whether a resolution in progress covers `lazy`: it, or the module it reads from.
    for o in _lazy_busy:
        p = o
        while p is not None:
            if p is lazy:
                return True
            p = p._lz_parent
        p = lazy
        while p is not None:
            if p is o:
                return True
            p = p._lz_parent
    return False


def _lazy_reify_attr(d, key, lazy):
    # A module attribute that a resolution in progress binds is not there yet, so an import's
    # `from` list goes on to load the submodule, which replaces it.
    # The lock holds while another thread resolves, so the objects being resolved are this
    # thread's.
    with _lazy_get_lock():
        if _lazy_is_busy(lazy):
            raise AttributeError("module %r has no attribute %r" % (d.get("__name__"), key))
        return _lazy_reify(d, key, lazy)


def _lazy_reify(ns, key, lazy):
    # A read found the lazy object: import it and store the result under the same key.
    value = lazy.resolve()
    if ns.get(key) is lazy:
        ns[key] = value
    return value


class _SeqIter:
    def __init__(self, seq):
        self._seq = seq
        self._i = 0

    def __iter__(self):
        return self

    def __next__(self):
        if self._seq is None:
            raise StopIteration
        try:
            v = self._seq[self._i]
        except (IndexError, StopIteration):
            self._seq = None
            raise StopIteration
        self._i += 1
        return v


_SeqIter.__name__ = _SeqIter.__qualname__ = "iterator"


class _CallableIter:
    def __init__(self, f, sentinel):
        self._f = f
        self._s = sentinel

    def __iter__(self):
        return self

    def __next__(self):
        if self._f is None:
            raise StopIteration
        v = self._f()
        if v == self._s:
            self._f = None
            raise StopIteration
        return v


_CallableIter.__name__ = _CallableIter.__qualname__ = "callable_iterator"


class _MappingProxy:
    __slots__ = ("_d",)

    def __init__(self, d):
        object.__setattr__(self, "_d", d)

    def __getitem__(self, k):
        return self._d[k]

    def get(self, k, default=None):
        return self._d.get(k, default)

    def __contains__(self, k):
        return k in self._d

    def __iter__(self):
        return iter(self._d)

    def __len__(self):
        return len(self._d)

    def keys(self):
        return self._d.keys()

    def values(self):
        return self._d.values()

    def items(self):
        return self._d.items()

    def copy(self):
        return dict(self._d)

    def __repr__(self):
        return "mappingproxy(%r)" % (self._d,)

    def __eq__(self, other):
        return self._d == other

    def __or__(self, other):
        return dict(self._d) | other

    def __setitem__(self, k, v):
        raise TypeError("'mappingproxy' object does not support item assignment")


_MappingProxy.__name__ = _MappingProxy.__qualname__ = "mappingproxy"


# Unions follow CPython's Objects/unionobject.c. `typing.Union` and `types.UnionType` name
# this one class, and `int | str` returns an instance of it.

def _unionable(obj):
    # The `_typing` module defines TypeAliasType after the prelude, so its name identifies it.
    t = type(obj)
    return (obj is None or isinstance(obj, type) or isinstance(obj, _GenericAlias)
            or t is Union or t is sentinel
            or (t.__qualname__ == "TypeAliasType" and t.__module__ == "typing"))


def _union_type_check(arg):
    # A unionable argument skips `typing._type_check`, which would import typing.
    if _unionable(arg):
        return arg
    typing = __import__("typing")
    return typing._type_check(arg, "Union[arg, ...]: each arg must be a type.")


def _union_make(items, checked):
    # Members of a nested union are already flat, so one pass flattens every operand.
    flat = []
    for x in items:
        if type(x) is Union:
            flat.extend(x._args)
        else:
            flat.append(x)
    args = []
    hashable = set()
    unhashable = None
    for x in flat:
        if x is None:
            x = type(None)
        elif checked:
            x = _union_type_check(x)
        try:
            hash(x)
        except Exception:
            if unhashable is None:
                unhashable = []
            elif x in unhashable:
                continue
            unhashable.append(x)
        else:
            if x in hashable:
                continue
            hashable.add(x)
        args.append(x)
    if not args:
        raise TypeError("Cannot take a Union of no types.")
    if len(args) == 1:
        return args[0]
    u = object.__new__(Union)
    u._args = tuple(args)
    u._hashable = frozenset(hashable)
    u._unhashable = None if unhashable is None else tuple(unhashable)
    u._parameters = None
    return u


def _union_from_tuple(args):
    if type(args) is tuple:
        return _union_make(args, True)
    return _union_make((args,), True)


def _typing_type_repr(p):
    if p is Ellipsis:
        return "..."
    if p is type(None):
        return "None"
    if hasattr(p, "__origin__") and hasattr(p, "__args__"):
        return repr(p)
    qualname = getattr(p, "__qualname__", None)
    if qualname is None:
        return repr(p)
    module = getattr(p, "__module__", None)
    if module is None:
        return repr(p)
    if isinstance(module, str) and module == "builtins":
        return str(qualname)
    return "%s.%s" % (module, qualname)


def _type_full_name(t):
    if t.__module__ == "builtins":
        return t.__qualname__
    return "%s.%s" % (t.__module__, t.__qualname__)


def _index_of(seq, item):
    # Parameters match by identity, as CPython's `tuple_index` does.
    for i, x in enumerate(seq):
        if x is item:
            return i
    return -1


def _make_parameters(args):
    # A stack of iterators walks nested lists and tuples in order without recursion.
    params = []
    stack = [iter(args)]
    while stack:
        t = next(stack[-1], _MISSING)
        if t is _MISSING:
            stack.pop()
            continue
        if isinstance(t, type):
            continue
        if hasattr(t, "__typing_subst__"):
            if _index_of(params, t) < 0:
                params.append(t)
            continue
        sub = getattr(t, "__parameters__", _MISSING)
        if sub is _MISSING and isinstance(t, (tuple, list)):
            stack.append(iter(t))
            continue
        if isinstance(sub, tuple):
            for t2 in sub:
                if _index_of(params, t2) < 0:
                    params.append(t2)
    return tuple(params)


def _unpack_args(item):
    out = []
    for it in (item if isinstance(item, tuple) else (item,)):
        if not isinstance(it, type):
            sub = getattr(it, "__typing_unpacked_tuple_args__", None)
            if isinstance(sub, tuple) and not (sub and sub[-1] is Ellipsis):
                out.extend(sub)
                continue
        out.append(it)
    return tuple(out)


def _subs_tvars(obj, params, argitems):
    sub = getattr(obj, "__parameters__", None)
    if not isinstance(sub, tuple) or not sub:
        return obj
    subargs = []
    for a in sub:
        i = _index_of(params, a)
        if i >= 0:
            param = params[i]
            a = argitems[i]
            if _lookup(type(param), "__iter__", _MISSING) is not _MISSING and isinstance(a, tuple):
                subargs.extend(a)
                continue
        subargs.append(a)
    return obj[tuple(subargs)]


def _subs_arg(arg, parameters, argitems, out):
    unpack = False
    if not isinstance(arg, type):
        flag = getattr(arg, "__typing_is_unpacked_typevartuple__", False)
        unpack = bool(flag)
    original = arg
    subst = getattr(arg, "__typing_subst__", _MISSING)
    if subst is not _MISSING:
        i = _index_of(parameters, arg)
        if i < 0:
            raise TypeError("argument %r with __typing_subst__ was not found in __parameters__"
                            % (arg,))
        arg = subst(argitems[i])
    else:
        arg = _subs_tvars(arg, parameters, argitems)
    if not unpack:
        out.append(arg)
        return
    if not isinstance(arg, tuple):
        raise TypeError("expected __typing_subst__ of %s objects to return a tuple, not %s"
                        % (_type_full_name(type(original)), _type_full_name(type(arg))))
    out.extend(arg)


def _subs_parameters(alias, args, parameters, item):
    # Each frame holds a sequence, its next index, its results, and whether it was a list.
    nparams = len(parameters)
    if nparams == 0:
        raise TypeError("%r is not a generic class" % (alias,))
    item = _unpack_args(item)
    for param in parameters:
        prepare = getattr(param, "__typing_prepare_subst__", None)
        if prepare is not None:
            item = prepare(alias, item if isinstance(item, tuple) else (item,))
    argitems = item if isinstance(item, tuple) else (item,)
    if len(argitems) != nparams:
        raise TypeError("Too %s arguments for %r; actual %d, expected %d"
                        % ("many" if len(argitems) > nparams else "few", alias,
                           len(argitems), nparams))
    frames = [[tuple(args), 0, [], False]]
    while True:
        frame = frames[-1]
        seq = frame[0]
        i = frame[1]
        out = frame[2]
        if i == len(seq):
            frames.pop()
            if not frames:
                return tuple(out)
            frames[-1][2].append(list(out) if frame[3] else tuple(out))
            continue
        frame[1] = i + 1
        arg = seq[i]
        if isinstance(arg, type):
            out.append(arg)
        elif isinstance(arg, (tuple, list)):
            frames.append([tuple(arg), 0, [], not isinstance(arg, tuple)])
        else:
            _subs_arg(arg, parameters, argitems, out)


class Union:
    """Represent a union type

E.g. for int | str"""

    __module__ = "typing"

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create 'typing.Union' instances")

    def __init_subclass__(cls, **kwargs):
        raise TypeError("type 'typing.Union' is not an acceptable base type")

    @classmethod
    def __class_getitem__(cls, args):
        """Create a union containing the given types"""
        return _union_from_tuple(args)

    @property
    def __args__(self):
        return self._args

    # A union's `__name__` equals the class's, so a plain string serves both.
    __name__ = "Union"

    def __getattr__(self, name):
        # The class statement consumes `__qualname__`, so an instance answers it here.
        if name == "__qualname__":
            return "Union"
        raise AttributeError("'typing.Union' object has no attribute '%s'" % name)

    @property
    def __origin__(self):
        return Union

    @property
    def __parameters__(self):
        if self._parameters is None:
            self._parameters = _make_parameters(self._args)
        return self._parameters

    def __repr__(self):
        return " | ".join(_typing_type_repr(a) for a in self._args)

    def __or__(self, other):
        return _union_make((self, other), True)

    def __ror__(self, other):
        return _union_make((other, self), True)

    def __eq__(self, other):
        if type(other) is not Union:
            return NotImplemented
        if self._hashable != other._hashable:
            return False
        a = self._unhashable
        b = other._unhashable
        if a is None or b is None:
            return a is None and b is None
        if len(a) != len(b):
            return False
        for x in a:
            if x not in b:
                return False
        for x in b:
            if x not in a:
                return False
        return True

    def __hash__(self):
        # Any unhashable member makes the union unhashable, so equal unions hash equally.
        if self._unhashable is not None:
            for x in self._unhashable:
                hash(x)
            raise TypeError("union contains %d unhashable elements" % len(self._unhashable))
        return hash(self._hashable)

    def __getitem__(self, item):
        newargs = _subs_parameters(self, self._args, self.__parameters__, item)
        return _union_from_tuple(newargs)

    # CPython's union subscripts as a mapping, so `__getitem__` makes no sequence to iterate.
    __iter__ = None

    def __mro_entries__(self, bases):
        raise TypeError("Cannot subclass %r" % (self,))


_UnionType = Union


# Parameterized generics follow CPython's Objects/genericaliasobject.c. Attribute reads other
# than these go to the origin, as its `ga_getattro` does.
_GA_OWN = frozenset(("__class__", "__bases__", "__origin__", "__args__", "__unpacked__",
                     "__parameters__", "__typing_unpacked_tuple_args__", "__mro_entries__",
                     "__reduce_ex__", "__reduce__", "__copy__", "__deepcopy__"))


class _GenericAlias:
    __slots__ = ("__origin__", "__args__", "_parameters", "_starred", "__weakref__")

    def __new__(cls, origin, args, /, **kwargs):
        if kwargs:
            raise TypeError("GenericAlias() takes no keyword arguments")
        self = object.__new__(cls)
        object.__setattr__(self, "__origin__", origin)
        object.__setattr__(self, "__args__", args if type(args) is tuple else (args,))
        object.__setattr__(self, "_parameters", None)
        object.__setattr__(self, "_starred", False)
        return self

    def __getattribute__(self, name):
        if name in _GA_OWN:
            return object.__getattribute__(self, name)
        return getattr(object.__getattribute__(self, "__origin__"), name)

    @property
    def __parameters__(self):
        params = object.__getattribute__(self, "_parameters")
        if params is None:
            params = _make_parameters(self.__args__)
            object.__setattr__(self, "_parameters", params)
        return params

    @property
    def __unpacked__(self):
        return object.__getattribute__(self, "_starred")

    @property
    def __typing_unpacked_tuple_args__(self):
        if self.__unpacked__ and self.__origin__ is tuple:
            return self.__args__
        return None

    def __repr__(self):
        args = self.__args__
        parts = []
        for a in args:
            if isinstance(a, list):
                parts.append("[%s]" % ", ".join(_typing_type_repr(x) for x in a))
            else:
                parts.append(_typing_type_repr(a))
        star = "*" if self.__unpacked__ else ""
        inner = ", ".join(parts) if args else "()"
        return "%s%s[%s]" % (star, _typing_type_repr(self.__origin__), inner)

    def __call__(self, *a, **k):
        obj = self.__origin__(*a, **k)
        try:
            obj.__orig_class__ = self
        except Exception:
            pass
        return obj

    def __eq__(self, other):
        if not isinstance(other, _GenericAlias):
            return NotImplemented
        if self.__unpacked__ != other.__unpacked__:
            return False
        return self.__origin__ == other.__origin__ and self.__args__ == other.__args__

    def __hash__(self):
        return hash(self.__origin__) ^ hash(self.__args__)

    def __or__(self, other):
        return _union(self, other)

    def __ror__(self, other):
        return _union(other, self)

    def __getitem__(self, item):
        newargs = _subs_parameters(self, self.__args__, self.__parameters__, item)
        res = _GenericAlias(self.__origin__, newargs)
        object.__setattr__(res, "_starred", self.__unpacked__)
        return res

    def __mro_entries__(self, bases):
        return (self.__origin__,)

    def __instancecheck__(self, obj):
        raise TypeError("isinstance() argument 2 cannot be a parameterized generic")

    def __subclasscheck__(self, cls):
        raise TypeError("issubclass() argument 2 cannot be a parameterized generic")

    def __reduce__(self):
        if self.__unpacked__:
            return (next, (iter(_GenericAlias(self.__origin__, self.__args__)),))
        return (_GenericAlias, (self.__origin__, self.__args__))

    def __iter__(self):
        res = _GenericAlias(self.__origin__, self.__args__)
        object.__setattr__(res, "_starred", True)
        return iter((res,))

    def __dir__(self):
        return sorted(set(dir(self.__origin__)) | _GA_OWN)


_GenericAlias.__module__ = "types"


_GenericAlias.__name__ = _GenericAlias.__qualname__ = "GenericAlias"


for _t in (list, dict, tuple, set, frozenset, type):
    _native.class_dict_set(_t, "__class_getitem__", classmethod(_class_getitem))


_generator_type = type(_g())


_native.class_dict_set(_generator_type, "close", _gen_close)


async def _coroutine_probe():
    pass


_co = _coroutine_probe()
_coroutine_type = type(_co)
def _coroutine_close(coro):
    "close() -> raise GeneratorExit inside coroutine."
    return _gen_close(coro)


_native.class_dict_set(_coroutine_type, "close", _coroutine_close)
_co.close()
del _co


# Async generators. A `yield` in one produces a wrapped value, so `asend` and `athrow` can
# end their await with it, while the yields of an `await` inside pass through to the caller.
# The state machines follow CPython's `async_gen_asend` and `async_gen_athrow`.

async def _agen_probe():
    yield


_ag = _agen_probe()
_async_generator_type = type(_ag)
_AsyncGenWrapped = type(_ag._send(None))
_native.gen_close(_ag)
del _ag
_agen_running = set()


def _agen_unwrap(gen, result):
    if type(result) is _AsyncGenWrapped:
        _agen_running.discard(id(gen))
        raise StopIteration(tuple.__getitem__(result, 0))
    return result


def _agen_step(gen, method, args):
    try:
        return _agen_unwrap(gen, method(gen, *args))
    except BaseException:
        _agen_running.discard(id(gen))
        raise


class _AsyncGenAwaitable:
    __slots__ = ("_gen", "_value", "_state")

    def __init__(self, gen, value):
        self._gen = gen
        self._value = value
        self._state = 0

    def __await__(self):
        return self

    def __iter__(self):
        return self

    def __next__(self):
        return self.send(None)

    def close(self):
        self._state = 2


class _AsyncGenASend(_AsyncGenAwaitable):
    __slots__ = ()
    _reuse = "cannot reuse already awaited __anext__()/asend()"

    def _start(self):
        if self._state == 2:
            raise RuntimeError(self._reuse)
        if self._state == 0:
            if id(self._gen) in _agen_running:
                self._state = 2
                raise RuntimeError("anext(): asynchronous generator is already running")
            self._state = 1
            _agen_running.add(id(self._gen))

    def send(self, value):
        first = self._state == 0
        self._start()
        if _native.gen_state(self._gen) == 3:
            # A finished async generator ends every later `asend` at once.
            self._state = 2
            _agen_running.discard(id(self._gen))
            raise StopAsyncIteration
        if first and value is None:
            value = self._value
        try:
            return _agen_step(self._gen, _async_generator_type._send, (value,))
        except BaseException:
            self._state = 2
            raise

    def throw(self, *args):
        self._start()
        try:
            return _agen_step(self._gen, _async_generator_type._throw, args)
        except BaseException:
            self._state = 2
            raise


class _AsyncGenAThrow(_AsyncGenAwaitable):
    __slots__ = ()
    _reuse = "cannot reuse already awaited aclose()/athrow()"

    def _finish(self, method, args):
        # `aclose` ends with StopIteration once the generator exits, and refuses a yield.
        gen = self._gen
        closing = self._value is None
        try:
            result = method(gen, *args)
        except (StopAsyncIteration, GeneratorExit):
            self._state = 2
            _agen_running.discard(id(gen))
            if closing:
                return self._stop()
            raise
        except BaseException:
            self._state = 2
            _agen_running.discard(id(gen))
            raise
        if type(result) is _AsyncGenWrapped:
            self._state = 2
            _agen_running.discard(id(gen))
            if closing:
                raise RuntimeError("async generator ignored GeneratorExit")
            raise StopIteration(tuple.__getitem__(result, 0))
        return result

    def _stop(self):
        raise StopIteration

    def send(self, value):
        gen = self._gen
        if self._state == 2:
            raise RuntimeError(self._reuse)
        if _native.gen_state(gen) == 3:
            self._state = 2
            raise StopIteration
        if self._state == 0:
            if id(gen) in _agen_running:
                self._state = 2
                which = "aclose" if self._value is None else "athrow"
                raise RuntimeError("%s(): asynchronous generator is already running" % which)
            if value is not None:
                raise RuntimeError("can't send non-None value to a just-started coroutine")
            self._state = 1
            _agen_running.add(id(gen))
            args = (GeneratorExit,) if self._value is None else self._value
            return self._finish(_async_generator_type._throw, args)
        return self._finish(_async_generator_type._send, (value,))

    def throw(self, *args):
        if self._state == 2:
            raise RuntimeError(self._reuse)
        return self._finish(_async_generator_type._throw, args)


_AsyncGenASend.__name__ = _AsyncGenASend.__qualname__ = "async_generator_asend"
_AsyncGenAThrow.__name__ = _AsyncGenAThrow.__qualname__ = "async_generator_athrow"


def _agen_aiter(self):
    return self


# The finalizer hook each hooked async generator saw at its first step, by id.
_agen_finalizers = {}


def _agen_first(gen):
    """Run the firstiter hook on an async generator's first step, as CPython's
    `async_gen_init_hooks`, and keep the finalizer hook for when it is collected."""
    if _native.agen_hooked(gen):
        return
    first, fin = sys.get_asyncgen_hooks()
    if fin is not None:
        _agen_finalizers[id(gen)] = fin
    if first is not None:
        first(gen)


def _agen_anext(self):
    _agen_first(self)
    return _AsyncGenASend(self, None)


def _agen_asend(self, value):
    _agen_first(self)
    return _AsyncGenASend(self, value)


def _agen_athrow(self, typ, val=None, tb=None):
    _agen_first(self)
    return _AsyncGenAThrow(self, (typ,) if val is None and tb is None else (typ, val, tb))


def _agen_aclose(self):
    _agen_first(self)
    return _AsyncGenAThrow(self, None)


for _n, _f in (("__aiter__", _agen_aiter), ("__anext__", _agen_anext), ("asend", _agen_asend),
               ("athrow", _agen_athrow), ("aclose", _agen_aclose),
               ("ag_running", property(lambda self: id(self) in _agen_running)),
               ("ag_state", property(lambda self: "AGEN_RUNNING" if id(self) in _agen_running
                                     else "A" + _GEN_STATES[_native.gen_state(self)]))):
    _native.class_dict_set(_async_generator_type, _n, _f)
del _n, _f


_INDEX_NAMES = {list: "list", tuple: "tuple", bytearray: "bytearray", range: "range"}


_SELF_MATCH = (bool, bytearray, bytes, dict, float, frozenset, int, list, set, str, tuple)


# Builtin functions and classes written in Python.

@_export
def ascii(o):
    r = repr(o)
    return r if r.isascii() else _native.str_ascii(r)


@_export
def sorted(iterable, /, *, key=None, reverse=False):
    l = list(iterable)
    l.sort(key=key, reverse=reverse)
    return l


@_export
def max(*args, key=None, default=_MISSING):
    if key is None and args and (len(args) == 1 or default is _MISSING):
        r = _native.minmax_fast(args[0] if len(args) == 1 else args, True)
        if r is not NotImplemented:
            return r
    return _minmax("max", args, key, default, _gt)


@_export
def min(*args, key=None, default=_MISSING):
    if key is None and args and (len(args) == 1 or default is _MISSING):
        r = _native.minmax_fast(args[0] if len(args) == 1 else args, False)
        if r is not NotImplemented:
            return r
    return _minmax("min", args, key, default, _lt)


@_export
def sum(iterable, /, start=0):
    if isinstance(start, (str, bytes, bytearray)):
        if isinstance(start, str):
            raise TypeError("sum() can't sum strings [use ''.join(seq) instead]")
        if isinstance(start, bytes):
            raise TypeError("sum() can't sum bytes [use b''.join(seq) instead]")
        raise TypeError("sum() can't sum bytearray [use b''.join(seq) instead]")
    result = _native.sum_items(iterable, start)
    if result is not None:
        return result
    result = start
    it = iter(iterable)
    # Locals, since each global read of a builtin costs a cache check per item.
    t, f, i = type, float, int
    for x in it:
        if t(result) is f and (t(x) is f or t(x) is i):
            return _fsum_from(result, x, it)
        result = result + x
    return result


@_export
def all(iterable):
    for x in iterable:
        if not x:
            return False
    return True


@_export
def any(iterable):
    for x in iterable:
        if x:
            return True
    return False


@_export
def vars(*args):
    if not args:
        # `vars()` is the caller's `locals()`: a class body's own namespace.
        return sys._getframe(1).f_locals
    if len(args) > 1:
        raise TypeError("vars expected at most 1 argument, got %d" % len(args))
    try:
        return args[0].__dict__
    except AttributeError:
        raise TypeError("vars() argument must have __dict__ attribute") from None


@_export
def dir(*args):
    if not args:
        return sorted(sys._getframe(1).f_locals)
    o = args[0]
    f = _lookup(type(o), "__dir__", _MISSING)
    if f is not _MISSING:
        return sorted(_call_dunder(f, o))
    return sorted(_dir_names(o))


_native.class_dict_set(object, "__dir__", _object_dir)


def _module_dir(self):
    d = self.__dict__
    if not isinstance(d, dict):
        raise TypeError("<module>.__dict__ is not a dictionary")
    f = d.get("__dir__")
    return f() if f is not None else list(d)


_native.class_dict_set(type(sys), "__dir__", _module_dir)


@_export
def input(prompt=None):
    if prompt is not None:
        sys.stdout.write(str(prompt))
    line = _native.read_stdin(True)
    if not line:
        raise EOFError("EOF when reading a line")
    if line.endswith("\n"):
        line = line[:-1]
    return line


@_export
def aiter(o):
    f = _lookup(type(o), "__aiter__", _MISSING)
    if f is _MISSING:
        raise TypeError("'%s' object is not an async iterable" % _tname(o))
    return _call_dunder(f, o)


@_export
def anext(it, default=_MISSING):
    f = _lookup(type(it), "__anext__", _MISSING)
    if f is _MISSING:
        raise TypeError("'%s' object is not an async iterator" % _tname(it))
    aw = _call_dunder(f, it)
    if default is _MISSING:
        return aw
    return _anext_default(aw, default)


def _enumerate_new(cls, iterable, start):
    # `enumerate.__new__` for a start that is not an exact int or an iterable without a
    # native iterator. CPython converts the start before it calls `iter`.
    start = _index(start)
    return _native.enumerate_make(cls, iter(iterable), start)


def _enumerate_next(e, it):
    # The step of an enumerate whose iterator or count needs Python. The count is read
    # after the iterator returns its item.
    return _native.enumerate_take(e, next(it))


@_export
class zip:
    def __init__(self, *iterables, strict=False):
        self._its = [iter(i) for i in iterables]
        self._strict = strict

    def __iter__(self):
        return self

    def __next__(self):
        return _zip_next(self, "zip")

    def __reduce__(self):
        r = (zip, tuple(self._its))
        return r + (True,) if self._strict else r

    def __setstate__(self, state):
        self._strict = bool(state)


def _zip_next(self, name):
    # The next tuple of a zip or a strict map, which checks lengths when `_strict` is set.
    its = self._its
    if not its:
        raise StopIteration
    out = []
    i = 0
    for it in its:
        try:
            out.append(next(it))
        except StopIteration:
            if self._strict:
                if i:
                    raise ValueError("%s() argument %d is shorter than argument%s%s" % (name, i + 1, "s 1-" if i > 1 else " ", i)) from None
                for j in range(1, len(its)):
                    try:
                        next(its[j])
                    except StopIteration:
                        continue
                    raise ValueError("%s() argument %d is longer than argument%s%s" % (name, j + 1, "s 1-" if j > 1 else " ", j)) from None
            self._its = []
            raise
        i += 1
    return tuple(out)


@_export
class map:
    def __init__(self, func, *iterables, strict=False):
        if not iterables:
            raise TypeError("map() must have at least two arguments.")
        self._f = func
        self._its = [iter(i) for i in iterables]
        self._strict = strict
        # The iterator of a lenient map over one iterable, which `__next__` reads first.
        self._one = self._its[0] if len(self._its) == 1 and not strict else None

    def __iter__(self):
        return self

    def __next__(self):
        one = self._one
        if one is not None:
            return self._f(next(one))
        if self._strict:
            return self._f(*_zip_next(self, "map"))
        if len(self._its) == 1:
            return self._f(next(self._its[0]))
        args = [next(it) for it in self._its]
        return self._f(*args)

    def __reduce__(self):
        r = (map, (self._f,) + tuple(self._its))
        return r + (True,) if self._strict else r

    def __setstate__(self, state):
        self._strict = bool(state)
        if self._strict:
            self._one = None


@_export
class filter:
    def __init__(self, function, iterable):
        self._f = function
        self._it = iter(iterable)

    def __iter__(self):
        return self

    def __next__(self):
        f = self._f
        while True:
            v = next(self._it)
            if (v if f is None else f(v)):
                return v


@_export
class reversed:
    def __new__(cls, seq):
        f = _lookup(type(seq), "__reversed__", _MISSING)
        if f is not _MISSING and f is not None:
            return _call_dunder(f, seq)
        if f is None or _lookup(type(seq), "__getitem__", _MISSING) is _MISSING or isinstance(seq, dict):
            raise TypeError("'%s' object is not reversible" % _tname(seq))
        self = object.__new__(cls)
        self._seq = seq
        self._i = len(seq) - 1
        return self

    def __iter__(self):
        return self

    def __next__(self):
        i = self._i
        if i < 0:
            if self._seq is not None:
                seq = self._seq
                self._seq = None
                self._empty = seq[:0] if isinstance(seq, (list, tuple, str, bytes, bytearray)) else ()
            raise StopIteration
        self._i = i - 1
        return self._seq[i]

    def __length_hint__(self):
        return self._i + 1 if self._i >= 0 else 0

    def __reduce__(self):
        if self._seq is None:
            return (reversed, (self._empty,))
        return (reversed, (self._seq,), self._i)

    def __setstate__(self, state):
        if not isinstance(state, int):
            raise TypeError("an integer is required")
        if self._seq is not None:
            n = len(self._seq)
            i = int(state)
            if i < -1:
                i = -1
            elif i > n - 1:
                i = n - 1
            self._i = i


_native.class_dict_set(BaseException, "__repr__", _exc_repr)
_native.class_dict_set(BaseException, "add_note", _exc_add_note)


_ERRNO_CLASS = {2: FileNotFoundError, 17: FileExistsError, 21: IsADirectoryError, 20: NotADirectoryError,
                13: PermissionError, 1: PermissionError, 110: TimeoutError, 11: BlockingIOError,
                114: BlockingIOError, 115: BlockingIOError, 10: ChildProcessError, 32: BrokenPipeError,
                108: BrokenPipeError, 103: ConnectionAbortedError, 111: ConnectionRefusedError,
                104: ConnectionResetError, 4: InterruptedError, 3: ProcessLookupError}


_native.class_dict_set(OSError, "__init__", _oserror_init)
_native.class_dict_set(OSError, "__str__", _oserror_str)
_native.class_dict_set(OSError, "__new__", staticmethod(_oserror_new))
for _n in ("errno", "strerror", "filename", "filename2"):
    pass

EnvironmentError = OSError
IOError = OSError
_B.EnvironmentError = OSError
_B.IOError = OSError


for _c in (UnicodeEncodeError, UnicodeDecodeError, UnicodeTranslateError):
    _native.class_dict_set(_c, "__init__", _ue_init)
_native.class_dict_set(UnicodeEncodeError, "__str__", _uee_str)
_native.class_dict_set(UnicodeDecodeError, "__str__", _ude_str)
_native.class_dict_set(UnicodeTranslateError, "__str__", _ute_str)


_native.class_dict_set(SyntaxError, "__init__", _syntax_init)
_native.class_dict_set(SyntaxError, "__str__", _syntax_str)


for _c, _names in ((ImportError, ("name", "path", "msg")), (AttributeError, ("name", "obj")), (NameError, ("name",)),
                   (OSError, ("errno", "strerror", "filename", "filename2"))):
    for _n in _names:
        _native.class_dict_set(_c, _n, _exc_attr(_n))


class BaseExceptionGroup(BaseException):
    def __new__(cls, message, exceptions):
        if not isinstance(message, str):
            raise TypeError("argument 1 must be str, not " + _tname(message))
        given = exceptions
        exceptions = tuple(exceptions)
        if not exceptions:
            raise ValueError("second argument (exceptions) must be a non-empty sequence")
        for e in exceptions:
            if not isinstance(e, BaseException):
                raise ValueError("Item %d of second argument (exceptions) is not an exception" % exceptions.index(e))
        if cls is BaseExceptionGroup and all(isinstance(e, Exception) for e in exceptions):
            cls = ExceptionGroup
        self = BaseException.__new__(cls, message, given)
        self._message = message
        self._exceptions = exceptions
        return self

    def __init__(self, *args):
        pass

    # The message and exceptions stay out of `__dict__`, as CPython keeps them in slots.
    _message = _exc_attr("_message")
    _exceptions = _exc_attr("_exceptions")

    @property
    def message(self):
        return self._message

    @property
    def exceptions(self):
        return self._exceptions

    def __str__(self):
        n = len(self._exceptions)
        return "%s (%d sub-exception%s)" % (self._message, n, "" if n == 1 else "s")

    def derive(self, excs):
        return BaseExceptionGroup(self._message, excs)

    def _matcher(self, cond):
        if isinstance(cond, type) or isinstance(cond, tuple):
            return lambda e: isinstance(e, cond)
        return cond

    def split(self, cond):
        m = self._matcher(cond)
        if m(self):
            return self, None
        match = []
        rest = []
        for e in self._exceptions:
            if isinstance(e, BaseExceptionGroup):
                a, b = e.split(m)
                if a is not None:
                    match.append(a)
                if b is not None:
                    rest.append(b)
            elif m(e):
                match.append(e)
            else:
                rest.append(e)
        return self._copy(match), self._copy(rest)

    def subgroup(self, cond):
        return self.split(cond)[0]

    def _copy(self, excs):
        if not excs:
            return None
        g = self.derive(excs)
        g.__cause__ = self.__cause__
        g.__context__ = self.__context__
        g.__traceback__ = self.__traceback__
        return g


BaseExceptionGroup.__module__ = "builtins"
class ExceptionGroup(BaseExceptionGroup, Exception):
    pass
ExceptionGroup.__module__ = "builtins"
_B.BaseExceptionGroup = BaseExceptionGroup


def _eg_match(exc, match_type):
    # The (match, rest) pair of an `except*` clause, as CPython's CHECK_EG_MATCH splits it. A
    # caught exception outside a group matches inside a new group with no message.
    types = match_type if isinstance(match_type, tuple) else (match_type,)
    for t in types:
        if not isinstance(t, type) or not issubclass(t, BaseException):
            raise TypeError("catching classes that do not inherit from BaseException is not allowed")
    for t in types:
        if issubclass(t, BaseExceptionGroup):
            raise TypeError("catching ExceptionGroup with except* is not allowed. "
                            "Use except instead.")
    if exc is None:
        return None, None
    if isinstance(exc, match_type):
        if isinstance(exc, BaseExceptionGroup):
            return exc, None
        group = BaseExceptionGroup("", (exc,))
        group.__traceback__ = exc.__traceback__
        return group, None
    if isinstance(exc, BaseExceptionGroup):
        pair = exc.split(match_type)
        if type(pair) is not tuple:
            raise TypeError("%s.split must return a tuple, not %s" % (_tname(exc), _tname(pair)))
        if len(pair) < 2:
            raise TypeError("%s.split must return a 2-tuple, got tuple of size %d"
                            % (_tname(exc), len(pair)))
        return pair[0], pair[1]
    return None, exc


def _eg_reraise(orig, excs):
    # The exception an `except*` block raises again, as CPython's `_PyExc_PrepReraiseStar`
    # joins it: the handlers' new exceptions, then the part of `orig` whose leaves were raised
    # again or matched no clause. A part keeps the traceback, cause, context and notes of
    # `orig`, which tells it from a new exception.
    if not isinstance(orig, BaseExceptionGroup):
        return excs[0] if excs else None
    raised = []
    leaves = set()
    notes = getattr(orig, "__notes__", None)
    for e in excs:
        if e is None:
            continue
        if (getattr(e, "__notes__", None) is not notes
                or e.__traceback__ is not orig.__traceback__
                or e.__cause__ is not orig.__cause__ or e.__context__ is not orig.__context__):
            raised.append(e)
            continue
        todo = [e]
        while todo:
            x = todo.pop()
            if isinstance(x, BaseExceptionGroup):
                todo.extend(x.exceptions)
            else:
                leaves.add(id(x))
    kept = orig.split(lambda x: id(x) in leaves)[0] if leaves else None
    if not raised:
        return kept
    if kept is not None:
        raised.append(kept)
    return raised[0] if len(raised) == 1 else BaseExceptionGroup("", raised)


_B.ExceptionGroup = ExceptionGroup


# Standard streams.

class _TextIO:
    # No newline kind has been read yet, as in a `TextIOWrapper` before its first read.
    newlines = None
    line_buffering = False
    write_through = False

    def __init__(self, fd, name):
        self._fd = fd
        self.name = name
        self.encoding = "utf-8"
        self.errors = "strict"
        self.closed = False
        # One binary stream per text stream, as `sys.stdout.buffer is sys.stdout.buffer`.
        self.buffer = _BinaryIn(fd) if fd == 0 else _BinaryOut(fd)

    def write(self, s):
        if not isinstance(s, str):
            raise TypeError("write() argument must be str, not " + _tname(s))
        return _native.write(self._fd, s)

    def writelines(self, lines):
        for line in lines:
            self.write(line)

    def reconfigure(self, *, encoding=None, errors=None, newline=Ellipsis, line_buffering=None,
                    write_through=None):
        # The host stream takes text as it is, so only the attributes change.
        if errors is not None:
            if not isinstance(errors, str):
                raise TypeError("reconfigure() argument 'errors' must be str, not " + _tname(errors))
            self.errors = errors
        elif encoding is not None:
            self.errors = "strict"
        if encoding is not None:
            if not isinstance(encoding, str):
                raise TypeError("reconfigure() argument 'encoding' must be str, not "
                                + _tname(encoding))
            self.encoding = encoding
        if line_buffering is not None:
            self.line_buffering = bool(line_buffering)
        if write_through is not None:
            self.write_through = bool(write_through)

    def flush(self):
        pass

    def fileno(self):
        return self._fd

    def isatty(self):
        return False

    def readable(self):
        return self._fd == 0

    def writable(self):
        return self._fd != 0

    def read(self, n=-1):
        return _native.read_stdin(False, -1 if n is None else n.__index__())

    def readline(self, n=-1):
        return _native.read_stdin(True, -1 if n is None else n.__index__())

    def readlines(self):
        out = []
        while True:
            line = self.readline()
            if not line:
                return out
            out.append(line)

    def __iter__(self):
        return self

    def __next__(self):
        line = self.readline()
        if not line:
            raise StopIteration
        return line

    def __enter__(self):
        return self

    def __exit__(self, *a):
        pass

    def __repr__(self):
        mode = "r" if self._fd == 0 else "w"
        return "<_io.TextIOWrapper name=%r mode=%r encoding=%r>" % (self.name, mode, self.encoding)


# The standard streams show as CPython's `_io.TextIOWrapper`.
_TextIO.__name__ = _TextIO.__qualname__ = "TextIOWrapper"
_TextIO.__module__ = "_io"
_native.std_text = _TextIO


class _BinaryOut:
    def __init__(self, fd):
        self._fd = fd

    def write(self, b):
        return _native.write(self._fd, bytes(b))

    def flush(self):
        pass

    def fileno(self):
        return self._fd


class _BinaryIn:
    # The standard input's bytes, as CPython's `sys.stdin.buffer` reads them. `posix` keeps
    # what it read, so a byte count cuts the stream where CPython's would.
    name = "<stdin>"
    mode = "rb"
    closed = False

    def __init__(self, fd):
        self._fd = fd

    def read(self, n=-1):
        import posix
        return posix.read(self._fd, -1 if n is None else n.__index__())

    read1 = read

    def readline(self, n=-1):
        import posix
        n = -1 if n is None else n.__index__()
        out = bytearray()
        while n < 0 or len(out) < n:
            c = posix.read(self._fd, 1)
            out += c
            if not c or c == b"\n":
                break
        return bytes(out)

    def readlines(self):
        return list(iter(self.readline, b""))

    def readinto(self, b):
        m = memoryview(b).cast("B")
        data = self.read(len(m))
        m[:len(data)] = data
        return len(data)

    def __iter__(self):
        return iter(self.readline, b"")

    def fileno(self):
        return self._fd

    def readable(self):
        return True

    def writable(self):
        return False

    def isatty(self):
        return False

    def __repr__(self):
        return "<_io.BufferedReader name='<stdin>'>"


_method_type = type(_TextIO(1, "").write)
sys.stdin = _TextIO(0, "<stdin>")
sys.stdout = _TextIO(1, "<stdout>")
sys.stderr = _TextIO(2, "<stderr>")
sys.__stdin__ = sys.stdin
sys.__stdout__ = sys.stdout
sys.__stderr__ = sys.stderr

_native.class_dict_set(str, "format", _str_format)
_native.class_dict_set(str, "format_map", _str_format_map)
for _n in ("union", "intersection", "difference", "symmetric_difference", "issubset", "issuperset"):
    _native.class_dict_set(set, _n, globals()["_set_" + _n])
    _native.class_dict_set(frozenset, _n, globals()["_set_" + _n])
for _n in ("update", "intersection_update", "difference_update", "symmetric_difference_update"):
    _native.class_dict_set(set, _n, globals()["_set_" + _n])
_native.class_dict_set(dict, "fromkeys", classmethod(_dict_fromkeys))
for _t in (type({}.keys()), type({}.values()), type({}.items())):
    _native.class_dict_set(_t, "__repr__", _view_repr)


def _dv_setlike(other):
    return isinstance(other, (set, frozenset, type({}.keys()), type({}.items())))


def _dv_all_in(a, b):
    for x in a:
        if x not in b:
            return False
    return True


def _dv_eq(self, other):
    if not _dv_setlike(other):
        return NotImplemented
    return len(self) == len(other) and _dv_all_in(self, other)


def _dv_ne(self, other):
    if not _dv_setlike(other):
        return NotImplemented
    return not (len(self) == len(other) and _dv_all_in(self, other))


def _dv_le(self, other):
    if not _dv_setlike(other):
        return NotImplemented
    return len(self) <= len(other) and _dv_all_in(self, other)


def _dv_lt(self, other):
    if not _dv_setlike(other):
        return NotImplemented
    return len(self) < len(other) and _dv_all_in(self, other)


def _dv_ge(self, other):
    if not _dv_setlike(other):
        return NotImplemented
    return len(self) >= len(other) and _dv_all_in(other, self)


def _dv_gt(self, other):
    if not _dv_setlike(other):
        return NotImplemented
    return len(self) > len(other) and _dv_all_in(other, self)


def _dv_and(self, other):
    # The items of `other` that the view contains, as CPython's `_PyDictView_Intersect`.
    out = set()
    for x in other:
        if x in self:
            out.add(x)
    return out


def _dv_or(self, other):
    out = set(self)
    out.update(other)
    return out


def _dv_sub(self, other):
    out = set(self)
    out.difference_update(other)
    return out


def _dv_rsub(self, other):
    out = set(other)
    out.difference_update(self)
    return out


def _dv_xor(self, other):
    out = set(self)
    out.symmetric_difference_update(other)
    return out


def _dv_isdisjoint(self, other, /):
    for x in other:
        if x in self:
            return False
    return True


for _t in (type({}.keys()), type({}.items())):
    for _n, _f in (("__eq__", _dv_eq), ("__ne__", _dv_ne), ("__le__", _dv_le),
                   ("__lt__", _dv_lt), ("__ge__", _dv_ge), ("__gt__", _dv_gt),
                   ("__and__", _dv_and), ("__rand__", _dv_and), ("__or__", _dv_or),
                   ("__ror__", _dv_or), ("__sub__", _dv_sub), ("__rsub__", _dv_rsub),
                   ("__xor__", _dv_xor), ("__rxor__", _dv_xor), ("isdisjoint", _dv_isdisjoint),
                   ("__hash__", None)):
        _native.class_dict_set(_t, _n, _f)
_native.class_dict_set(slice, "__repr__", _slice_repr)
# The mutable containers hold `__hash__ = None`, which `collections.abc.Hashable` reads.
for _t in (list, dict, set, bytearray):
    _native.class_dict_set(_t, "__hash__", None)


def _super_repr(s):
    # CPython's `super_repr` names the start class and the receiver's class by `tp_name`.
    t = s.__thisclass__.__name__
    c = s.__self_class__
    if c is None:
        return "<super: <class '%s'>, NULL>" % t
    return "<super: <class '%s'>, <%s object>>" % (t, c.__name__)


_native.class_dict_set(super, "__repr__", _super_repr)


def _code_repr(c):
    return '<code object %s at %#x, file "%s", line %d>' % (
        c.co_name, id(c), c.co_filename, c.co_firstlineno)


_native.class_dict_set(type(_code_repr.__code__), "__repr__", _code_repr)
for _t in (bytes, bytearray):
    for _n in ("split", "rsplit", "splitlines", "strip", "lstrip", "rstrip", "partition",
               "rpartition", "replace", "center", "ljust", "rjust", "zfill", "index", "rindex",
               "rfind", "upper", "lower", "swapcase", "title", "capitalize", "isdigit", "isalpha",
               "isalnum", "isspace", "isupper", "islower", "istitle", "isascii", "expandtabs",
               "removeprefix", "removesuffix", "find", "count", "startswith", "endswith"):
        if _n not in _t.__dict__:
            _native.class_dict_set(_t, _n, _bytes_method(_n))
    _native.class_dict_set(_t, "join", _bytes_join)
    _native.class_dict_set(_t, "fromhex", classmethod(_bytes_fromhex))
class _VersionInfo(tuple):
    @property
    def major(self):
        return self[0]

    @property
    def minor(self):
        return self[1]

    @property
    def micro(self):
        return self[2]

    @property
    def releaselevel(self):
        return self[3]

    @property
    def serial(self):
        return self[4]

    def __repr__(self):
        return "sys.version_info(major=%d, minor=%d, micro=%d, releaselevel=%r, serial=%d)" % self


class _Namespace:
    def __init__(self, mapping=None, /, **kwargs):
        if mapping is not None:
            self.__dict__.update(mapping)
        self.__dict__.update(kwargs)

    def __eq__(self, other):
        # The real types decide, as CPython's type check ignores a `__class__` attribute.
        if issubclass(type(self), _Namespace) and issubclass(type(other), _Namespace):
            return self.__dict__ == other.__dict__
        return NotImplemented

    def __repr__(self):
        items = ["%s=%r" % (k, v) for k, v in self.__dict__.items()]
        return "namespace(%s)" % ", ".join(items)


_Namespace.__name__ = _Namespace.__qualname__ = "SimpleNamespace"
_Namespace.__module__ = "types"


sys.version_info = _VersionInfo((3, 15, 0, "alpha", 0))
sys.version = "3.15.0a0 (main) [Zembed]"
sys.hexversion = 0x030F00A0
sys.implementation = _Namespace(name="cpython", cache_tag="zembed-315", version=sys.version_info, _multiarch="x86_64-linux-gnu", hexversion=0x030F00A0)
sys.byteorder = "little"
sys.maxsize = 9223372036854775807
sys.maxunicode = 1114111
sys.platform = "linux"
sys.builtin_module_names = tuple(sorted(("_imp", "_native", "builtins", "sys") + _native.library_names()))
sys.executable = "/usr/local/bin/python3.%d" % sys.version_info[1]
sys.dont_write_bytecode = True
sys.exit = _sys_exit
sys.intern = _sys_intern
sys.getrecursionlimit = _sys_getrecursionlimit
sys.setrecursionlimit = _sys_setrecursionlimit
sys.exc_info = _sys_exc_info
sys.exception = _sys_exception


def _type_ror(self, other):
    return _union(other, self)


_native.class_dict_set(type, "__or__", _union)
_native.class_dict_set(type, "__ror__", _type_ror)


def _ba_setitem(b, i, v):
    if isinstance(i, slice):
        if isinstance(v, int):
            raise TypeError("can assign only bytes, buffers, or iterables of ints in range(0, 256)")
        start, stop, step = i.indices(len(b))
        if step == 1:
            v = v.tobytes() if isinstance(v, memoryview) else bytes(v) if isinstance(v, (bytes, bytearray)) else bytes(_bytes_items(v))
            _native.bytearray_splice(b, start, max(start, stop), v)
            return
        data = list(b)
        data[i] = list(_bytes_items(v))
    else:
        if _lookup(type(i), "__index__", _MISSING) is _MISSING:
            raise TypeError("bytearray indices must be integers or slices, not %s" % _tname(i))
        b[_index(i)] = v
        return
    _native.bytearray_set(b, bytes(data))


def _ba_delitem(b, i):
    if not isinstance(i, slice):
        if _lookup(type(i), "__index__", _MISSING) is _MISSING:
            raise TypeError("bytearray indices must be integers or slices, not %s" % _tname(i))
        del b[_index(i)]
        return
    start, stop, step = i.indices(len(b))
    if step == 1:
        _native.bytearray_splice(b, start, max(start, stop), b"")
        return
    data = list(b)
    del data[i]
    _native.bytearray_set(b, bytes(data))


def _ba_insert(b, i, v):
    data = list(b)
    data.insert(i, _index(v))
    if not 0 <= data[i if -len(data) <= i < len(data) else -1] < 256:
        raise ValueError("byte must be in range(0, 256)")
    _native.bytearray_set(b, bytes(data))


def _ba_remove(b, v):
    v = _index(v)
    if not 0 <= v < 256:
        raise ValueError("byte must be in range(0, 256)")
    data = bytes(b)
    i = data.find(v)
    if i < 0:
        raise ValueError("value not found in bytearray")
    _native.bytearray_set(b, data[:i] + data[i + 1:])


def _ba_reverse(b):
    _native.bytearray_set(b, bytes(b)[::-1])


def _ba_copy(b):
    return bytearray(b)


def _ba_iadd(b, other):
    if other is b:
        raise BufferError("Existing exports of data: object cannot be re-sized")
    b.extend(_bytes_items(other) if not isinstance(other, (bytes, bytearray)) else other)
    return b


def _ba_mul(b, n):
    return bytearray(bytes(b) * n)


def _ba_append(b, v):
    b.append(_index(v))


def _ba_imul(b, n):
    _native.bytearray_set(b, bytes(b) * n)
    return b


for _n, _f in (("insert", _ba_insert), ("remove", _ba_remove), ("reverse", _ba_reverse),
               ("copy", _ba_copy), ("__iadd__", _ba_iadd), ("__mul__", _ba_mul),
               ("__rmul__", _ba_mul), ("__imul__", _ba_imul)):
    if _n not in bytearray.__dict__:
        _native.class_dict_set(bytearray, _n, _f)


# Files. Paths resolve against the working directory here, and the natives take absolute
# paths. A native returns an errno as an int, which `_fs` raises as the matching OSError.

_ERRNO_TEXT = {1: "Operation not permitted", 2: "No such file or directory",
               12: "Cannot allocate memory", 13: "Permission denied", 17: "File exists",
               18: "Invalid cross-device link", 20: "Not a directory", 21: "Is a directory",
               22: "Invalid argument", 28: "No space left on device", 36: "File name too long",
               39: "Directory not empty", 40: "Too many levels of symbolic links"}
# The working directory, which the machine stores when it binds to its host (image.zig), so the
# startup image holds no host's directory.
_cwd = [None]


def _fs(r, path, path2=None):
    if type(r) is int:
        if path2 is None:
            raise OSError(r, _ERRNO_TEXT.get(r, "Unknown error"), path)
        raise OSError(r, _ERRNO_TEXT.get(r, "Unknown error"), path, None, path2)
    return r


def _fspath(p):
    if isinstance(p, (str, bytes)):
        return p.decode() if isinstance(p, bytes) else p
    f = _lookup(type(p), "__fspath__", _MISSING)
    if f is _MISSING or f is None:
        raise TypeError("expected str, bytes or os.PathLike object, not %s" % _tname(p))
    r = _call_dunder(f, p)
    if not isinstance(r, (str, bytes)):
        raise TypeError("expected %s.__fspath__() to return str or bytes, not %s" % (_tname(p), _tname(r)))
    return r.decode() if isinstance(r, bytes) else r


def _abspath(p):
    p = _fspath(p)
    if not p.startswith("/"):
        p = _cwd[0].rstrip("/") + "/" + p
    out = []
    for part in p.split("/"):
        if part == "" or part == ".":
            continue
        if part == "..":
            if out:
                # POSIX resolves ".." after the entry before it, so a missing entry, a file or
                # a symbolic link leaves the path to the host, which resolves or refuses it.
                t = _native.file_lstat("/" + "/".join(out))
                if type(t) is int or not t[0] or t[4]:
                    return p
                out.pop()
            continue
        out.append(part)
    return "/" + "/".join(out)


# Each path's count of writes through this machine. A file object compares its count with
# the path's before it writes, so it sees a truncation or a write through another object.
_writes = {}


# The process's umask, which `posix.umask` sets.
_umask = [0o022]


def _wrote(full):
    _writes[full] = _writes.get(full, 0) + 1


class _File:
    def __init__(self, path, mode, binary, encoding, errors, newline):
        # The first inline attribute, which the natives find first.
        self._fast = None
        self.name = path
        self.mode = mode
        self._binary = binary
        self._encoding = encoding or "utf-8"
        self._errors = errors or "strict"
        self._newline = newline
        self._full = _abspath(path)
        self._readable = "r" in mode or "+" in mode
        self._writable = "w" in mode or "a" in mode or "x" in mode or "+" in mode
        self._append = "a" in mode
        self._closed = False
        if isinstance(path, (str, bytes)) and path[-1:] in ("/", b"/"):
            # A trailing slash names a directory. Linux's open refuses to create one and
            # finds no directory at a file's path.
            st = _native.file_stat(self._full)
            if type(st) is int or not st[0]:
                if "r" not in mode:
                    raise IsADirectoryError(21, "Is a directory", path)
                if type(st) is int:
                    raise FileNotFoundError(2, "No such file or directory", path)
                raise NotADirectoryError(20, "Not a directory", path)
        if "r" in mode:
            data = _fs(_native.file_read(self._full), path)
        else:
            if "x" in mode and type(_native.file_stat(self._full)) is not int:
                raise FileExistsError(17, "File exists", path)
            if self._append:
                st = _native.file_stat(self._full)
                if type(st) is not int and st[0]:
                    raise IsADirectoryError(21, "Is a directory", path)
                if type(st) is int:
                    _fs(_native.file_write(self._full, b"", True), path)
                    _wrote(self._full)
                    if _umask[0] != 0o022:
                        _native.file_chmod(self._full, 0o666 & ~_umask[0])
                    data = b""
                else:
                    data = _fs(_native.file_read(self._full), path)
            else:
                # A new file takes 0o666 less the umask, which differs from the host's own
                # mode only after `os.umask` changed it.
                fresh = _umask[0] != 0o022 and type(_native.file_stat(self._full)) is int
                _fs(_native.file_write(self._full, b"", False), path)
                _wrote(self._full)
                if fresh:
                    _native.file_chmod(self._full, 0o666 & ~_umask[0])
                data = b""
        self._writes = _writes.get(self._full, 0)
        if not binary and self._append and not self._readable:
            # Appending never reads the old text, which need not decode, as zipfile's
            # archives with text appended show.
            text = data.decode(self._encoding, "surrogateescape")
        else:
            text = data if binary else self._decode(data)
        self._fast = [text, 0, self._mode_of(), 0, 0, 0, 0]

    # `_fast` holds [data, byte position, newline mode, iterating, 0, 0, position], which
    # `nat_io.zig` reads: text files read lines, `readline` and `read` natively. A byte
    # position of -1 tells the natives that Python moved the position.
    _NEWLINES = {None: 0, "": 1, "\n": 2, "\r": 3, "\r\n": 4}

    def _mode_of(self):
        if self._binary or not self._readable or self._closed:
            return -1
        return self._NEWLINES.get(self._newline, -1)

    @property
    def _data(self):
        return self._fast[0]

    @_data.setter
    def _data(self, data):
        self._fast[0] = data
        self._fast[1] = -1

    @property
    def _pos(self):
        return self._fast[6]

    @_pos.setter
    def _pos(self, pos):
        self._fast[6] = pos
        self._fast[1] = -1

    def _decode(self, data):
        s = data.decode(self._encoding, self._errors)
        if self._newline is None:
            s = s.replace("\r\n", "\n").replace("\r", "\n")
        return s

    def _check(self):
        if self._closed:
            raise ValueError("I/O operation on closed file.")

    def _check_read(self):
        self._check()
        if not self._readable:
            raise _io_unsupported("not readable")

    def _check_write(self):
        self._check()
        if not self._writable:
            raise _io_unsupported("not writable")

    @property
    def closed(self):
        return self._closed

    @property
    def encoding(self):
        return None if self._binary else self._encoding

    def readable(self):
        self._check()
        return self._readable

    def writable(self):
        self._check()
        return self._writable

    def seekable(self):
        self._check()
        return True

    def isatty(self):
        self._check()
        return False

    # The descriptor `fileno` opens in `posix`'s table, which `close` closes.
    _fd = None

    def fileno(self):
        # The descriptor refers to the same volume file, so `os.fstat` and `os.fsync` see each
        # write, but it keeps its own position, as a descriptor from `os.dup` would.
        self._check()
        if self._fd is None:
            import posix
            flags = 2 if self._readable and self._writable else 1 if self._writable else 0
            if self._append:
                flags |= posix.O_APPEND
            entry = ["<null>" if type(self) is _VirtualFile else self._full, 0, flags, False]
            self._fd = posix._new_fd(entry)
        return self._fd

    def read(self, size=-1):
        self._check_read()
        if self._fast[2] >= 0:
            return _native.io_text_read(self._fast, -1 if size is None else size)
        if size is None or size < 0:
            r = self._data[self._pos:]
        else:
            r = self._data[self._pos:self._pos + size]
        self._pos += len(r)
        return r

    def readinto(self, b):
        self._check_read()
        if not self._binary:
            raise _io_unsupported("readinto")
        m = memoryview(b).cast("B")
        r = self._data[self._pos:self._pos + len(m)]
        m[:len(r)] = r
        self._pos += len(r)
        return len(r)

    def readline(self, size=-1):
        self._check_read()
        if self._fast[2] >= 0:
            return _native.io_text_readline(self._fast, -1 if size is None else size)
        nl = b"\n" if self._binary else "\n"
        i = self._data.find(nl, self._pos)
        end = len(self._data) if i < 0 else i + 1
        if size is not None and size >= 0:
            end = min(end, self._pos + size)
        r = self._data[self._pos:end]
        self._pos = end
        return r

    def readlines(self, hint=-1):
        # CPython stops after the line that passes the hint.
        self._check_read()
        if hint is None or hint <= 0:
            return list(self)
        out = []
        total = 0
        for line in self:
            out.append(line)
            if len(line) > hint - total:
                return out
            total += len(line)
        return out

    def __iter__(self):
        self._check()
        return self

    __next__ = _native.io_text_next

    def _next_slow(self):
        # The native `__next__` calls this for a binary or closed file.
        line = self.readline()
        if not line:
            raise StopIteration
        return line

    def write(self, s):
        # Each write reaches the volume at once, so a file that is never closed keeps its data.
        # A write at the end appends only its bytes, and one inside the file rewrites it.
        self._check_write()
        if self._binary:
            if isinstance(s, str):
                raise TypeError("a bytes-like object is required, not 'str'")
            s = bytes(s)
        elif not isinstance(s, str):
            raise TypeError("write() argument must be str, not %s" % _tname(s))
        n = len(s)
        if not self._binary and self._newline in ("\r", "\r\n"):
            # The text keeps the translated endings, as a file in this mode reads them.
            s = s.replace("\n", self._newline)
        if self._writes != _writes.get(self._full, 0):
            self._reload()
        if self._append:
            self._pos = len(self._data)
        if self._pos == len(self._data):
            _fs(_native.file_write(self._full, self._encode(s), True), self.name)
            self._mark()
            self._data += s
            self._pos += len(s)
            return n
        d = self._data
        if self._pos > len(d):
            d = d + ((b"\0" if self._binary else "\0") * (self._pos - len(d)))
        self._data = d[:self._pos] + s + d[self._pos + len(s):]
        self._pos += len(s)
        self._rewrite()
        return n

    def _encode(self, s):
        return s if self._binary else s.encode(self._encoding, self._errors)

    def _rewrite(self):
        _fs(_native.file_write(self._full, self._encode(self._data), False), self.name)
        self._mark()

    def _mark(self):
        _wrote(self._full)
        self._writes = _writes[self._full]

    def _reload(self):
        # Another object wrote the path since this one last read or wrote it.
        data = _fs(_native.file_read(self._full), self.name)
        self._data = data if self._binary else self._decode(data)
        self._writes = _writes.get(self._full, 0)

    def writelines(self, lines):
        for line in lines:
            self.write(line)

    def seek(self, pos, whence=0):
        self._check()
        if whence == 0:
            if pos < 0:
                raise ValueError("negative seek position %d" % pos)
            self._pos = pos
        elif whence == 1:
            self._pos = max(0, self._pos + pos)
        elif whence == 2:
            self._pos = max(0, len(self._data) + pos)
        else:
            raise ValueError("invalid whence (%d, should be 0, 1 or 2)" % whence)
        return self._pos

    def tell(self):
        self._check()
        return self._pos

    def truncate(self, size=None):
        self._check_write()
        if size is None:
            size = self._pos
        if self._writes != _writes.get(self._full, 0):
            self._reload()
        if size < 0:
            raise OSError(22, "Invalid argument")
        # A size past the end extends the file with zeros, as `ftruncate` does.
        pad = (b"\0" if self._binary else "\0") * max(0, size - len(self._data))
        self._data = self._data[:size] + pad
        self._rewrite()
        return size

    def flush(self):
        self._check()

    def close(self):
        if not self._closed:
            self._closed = True
            self._fast[2] = -1
            if self._fd is not None:
                import posix
                posix.close(self._fd)

    def __enter__(self):
        self._check()
        return self

    def __exit__(self, *exc):
        self.close()

    def __del__(self):
        pass

    def __repr__(self):
        if self._binary:
            kind = "_io.BufferedReader" if self.mode == "rb" else "_io.BufferedWriter" if "+" not in self.mode else "_io.BufferedRandom"
            return "<%s name=%r>" % (kind, self.name)
        return "<_io.TextIOWrapper name=%r mode=%r encoding=%r>" % (self.name, self.mode, self._encoding)


class _VirtualFile(_File):
    """`/dev/null` or the interpreter's own program without `_io`: both read empty, the device
    discards writes, and the program refuses them."""

    def __init__(self, path, mode, binary, encoding, errors, newline):
        program = path in (sys.executable, sys.executable.encode())
        if program and ("w" in mode or "a" in mode or "x" in mode or "+" in mode):
            raise PermissionError(13, "Permission denied", path)
        self.name = path
        self.mode = mode
        self._binary = binary
        self._encoding = encoding or "utf-8"
        self._errors = errors or "strict"
        self._newline = newline
        self._full = path
        self._readable = "r" in mode or "+" in mode
        self._writable = not program and ("w" in mode or "a" in mode or "x" in mode or "+" in mode)
        self._append = "a" in mode
        self._closed = False
        self._fast = [b"" if binary else "", 0, -1, 0, 0, 0, 0]

    def write(self, s):
        self._check_write()
        if self._binary and isinstance(s, str):
            raise TypeError("a bytes-like object is required, not 'str'")
        if not self._binary and not isinstance(s, str):
            raise TypeError("write() argument must be str, not %s" % _tname(s))
        return len(s)

    def _rewrite(self):
        self._data = b"" if self._binary else ""


def _io_unsupported(msg):
    import io
    return io.UnsupportedOperation(msg)


def open(file, mode="r", buffering=-1, encoding=None, errors=None, newline=None, closefd=True, opener=None):
    if not isinstance(mode, str):
        raise TypeError("open() argument 'mode' must be str, not %s" % _tname(mode))
    kinds = [c for c in mode if c in "rwax"]
    if len(kinds) != 1 or any(c not in "rwaxbt+" for c in mode) or len(set(mode)) != len(mode):
        raise ValueError("invalid mode: '%s'" % mode)
    binary = "b" in mode
    if binary and "t" in mode:
        raise ValueError("can't have text and binary mode at once")
    if binary and encoding is not None:
        raise ValueError("binary mode doesn't take an encoding argument")
    if binary and errors is not None:
        raise ValueError("binary mode doesn't take an errors argument")
    if binary and newline is not None:
        raise ValueError("binary mode doesn't take a newline argument")
    if newline is not None and not isinstance(newline, str):
        raise TypeError("open() argument 'newline' must be str or None, not %s" % _tname(newline))
    if newline not in (None, "", "\n", "\r", "\r\n"):
        raise ValueError("illegal newline value: %s" % newline)
    # A descriptor, a device or the interpreter's own program goes through `_io` and `posix`,
    # which keep the descriptor table. `_io` needs the standard library's `abc`, so without
    # it a device or the program opens as a file of its own, and a descriptor stays unknown.
    virtual = not isinstance(file, int) and _fspath(file) in ("/dev/null", b"/dev/null", sys.executable)
    if isinstance(file, int) or virtual or opener is not None or buffering == 0:
        try:
            import _io
        except ImportError:
            if not virtual:
                raise OSError(9, "Bad file descriptor") from None
            return _VirtualFile(_fspath(file), mode.replace("t", ""), binary, encoding, errors, newline)
        return _io.open(file, mode, buffering, encoding, errors, newline, closefd, opener)
    path = _fspath(file)
    mode = mode.replace("t", "")
    kind = _TextFile if not binary else _RandomFile if "+" in mode else _ReaderFile if "r" in mode else _WriterFile
    f = kind(path, mode, binary, encoding, errors, newline)
    if isinstance(file, bytes):
        # A file opened by a bytes path keeps that path as its name, as CPython's does.
        f.name = file
    return f


# The kinds of file `open` returns, which `_io` registers as the classes CPython's `open`
# returns, so `isinstance(f, io.TextIOWrapper)` holds for a text file.
class _TextFile(_File):
    # A whole-file object reads no chunks, and reports the C module's default size.
    _CHUNK_SIZE = 8192


class _ReaderFile(_File):
    pass


class _WriterFile(_File):
    pass


class _RandomFile(_File):
    pass


_B.open = open
_native.fs = _fs
_native.abspath = _abspath
_native.fspath = _fspath
_native.cwd = _cwd
_native.wrote = _wrote
_native.umask = _umask
_native.file_kinds = (_TextFile, _ReaderFile, _WriterFile, _RandomFile)


class _Tool:
    def __init__(self, path):
        self._path = path

    def __getattr__(self, name):
        return _Tool(self._path + "." + name if self._path else name)

    def __call__(self, *args):
        if len(args) > 1:
            raise TypeError("%s() takes at most 1 argument (%d given)" % (self._path, len(args)))
        if not args:
            result = _native.tool(self._path, None)
        elif type(args[0]) is str:
            result = _native.tool(self._path, args[0])
        else:
            from json import dumps
            result = _native.tool(self._path, dumps(args[0], allow_nan=False, separators=(",", ":")), True)
        if type(result) is str:
            return result
        from json import loads
        return loads(result)


# The `tools` builtin, which the machine installs when it binds to a tool host (image.zig).
_tools = _Tool("")


class longrange_iterator:
    def __init__(self, start, step, n):
        self._next = start
        self._step = step
        self._left = n

    def __iter__(self):
        return self

    def __next__(self):
        if self._left <= 0:
            raise StopIteration
        v = self._next
        self._next = v + self._step
        self._left -= 1
        return v

    def __length_hint__(self):
        return max(self._left, 0)


class frozendict:
    """An immutable, hashable mapping, as CPython 3.15's builtin (PEP 814)."""

    def __new__(cls, *args, **kwargs):
        self = object.__new__(cls)
        object.__setattr__(self, "_d", dict(*args, **kwargs))
        object.__setattr__(self, "_h", None)
        return self

    def __init__(self, *args, **kwargs):
        pass

    def __setattr__(self, name, value):
        raise AttributeError("'frozendict' object attribute '%s' is read-only" % name)

    def __getitem__(self, key):
        return self._d[key]

    def __iter__(self):
        return iter(self._d)

    def __len__(self):
        return len(self._d)

    def __contains__(self, key):
        return key in self._d

    def __reversed__(self):
        return reversed(self._d)

    def get(self, key, default=None):
        return self._d.get(key, default)

    def keys(self):
        return self._d.keys()

    def values(self):
        return self._d.values()

    def items(self):
        return self._d.items()

    def copy(self):
        return self if type(self) is frozendict else frozendict(self._d)

    @classmethod
    def fromkeys(cls, iterable, value=None):
        return cls(dict.fromkeys(iterable, value))

    def __eq__(self, other):
        if isinstance(other, frozendict):
            return self._d == other._d
        if isinstance(other, dict):
            return self._d == other
        return NotImplemented

    def __hash__(self):
        if self._h is None:
            object.__setattr__(self, "_h", hash(frozenset(self._d.items())))
        return self._h

    def __or__(self, other):
        if not isinstance(other, (dict, frozendict)):
            return NotImplemented
        d = dict(self._d)
        d.update(other)
        return type(self)(d)

    def __ror__(self, other):
        if not isinstance(other, (dict, frozendict)):
            return NotImplemented
        d = dict(other)
        d.update(self._d)
        return frozendict(d)

    def __repr__(self):
        if not self._d:
            return "%s()" % type(self).__name__
        return "%s(%r)" % (type(self).__name__, self._d)

    # A frozendict pickles as `__newobj__` on a fresh copy of its items, as CPython's
    # does, so a value that holds the frozendict sees its items when the copy is loaded.
    def __reduce_ex__(self, protocol):
        if protocol < 2:
            raise TypeError("cannot pickle %r object" % type(self).__name__)
        return object.__reduce_ex__(self, protocol)

    def __getnewargs__(self):
        return (dict(self._d),)

    def __getstate__(self):
        d = {k: v for k, v in self.__dict__.items() if k != "_d" and k != "_h"}
        return d or None

    def __class_getitem__(cls, item):
        return _GenericAlias(cls, item)


_export(frozendict)


def _structseq(name, fields, values, module="sys"):
    """A named tuple class in the style of CPython's struct sequences, and its instance."""

    def make(fields):
        def get(i):
            return property(lambda self: tuple.__getitem__(self, i))
        ns = {f: get(i) for i, f in enumerate(fields)}
        ns["n_fields"] = ns["n_sequence_fields"] = len(fields)
        ns["n_unnamed_fields"] = 0
        ns["__match_args__"] = tuple(fields)

        def __repr__(self):
            return "%s.%s(%s)" % (module, name, ", ".join("%s=%r" % (f, v) for f, v in zip(fields, self)))

        def __reduce__(self):
            return (type(self), (tuple(self),))
        ns["__repr__"] = __repr__
        ns["__reduce__"] = __reduce__
        ns["__module__"] = module
        return type(name, (tuple,), ns)
    return make(fields)(values)


def _monitoring():
    # `sys.monitoring` keeps CPython's tool and event state and errors. The machine has no
    # instrumentation, so no event ever reaches a callback.
    names = ("PY_START", "PY_RESUME", "PY_RETURN", "PY_YIELD", "CALL", "LINE", "INSTRUCTION",
             "JUMP", "BRANCH_LEFT", "BRANCH_RIGHT", "STOP_ITERATION", "RAISE",
             "EXCEPTION_HANDLED", "PY_UNWIND", "PY_THROW", "RERAISE", "C_RETURN", "C_RAISE",
             "BRANCH")
    events = _Namespace(**{n: 1 << i for i, n in enumerate(names)}, NO_EVENTS=0)
    tools = {}
    masks = {}
    callbacks = {}

    def check(tool):
        if not isinstance(tool, int):
            raise TypeError("'%s' object cannot be interpreted as an integer" % _tname(tool))
        if not 0 <= tool < 6:
            raise ValueError("invalid tool %d (must be between 0 and 5)" % tool)

    def in_use(tool):
        check(tool)
        if tool not in tools:
            raise ValueError("tool %d is not in use" % tool)

    def use_tool_id(tool_id, name, /):
        check(tool_id)
        if not isinstance(name, str):
            raise ValueError("tool name must be a str")
        if tool_id in tools:
            raise ValueError("tool %d is already in use" % tool_id)
        tools[tool_id] = name

    def clear_tool_id(tool_id, /):
        check(tool_id)
        masks.pop(tool_id, None)
        for k in [k for k in callbacks if k[0] == tool_id]:
            del callbacks[k]

    def free_tool_id(tool_id, /):
        clear_tool_id(tool_id)
        tools.pop(tool_id, None)

    def get_tool(tool_id, /):
        check(tool_id)
        return tools.get(tool_id)

    def register_callback(tool_id, event, func, /):
        check(tool_id)
        if event <= 0 or event & (event - 1):
            raise ValueError("The callback can only be set for one event at a time")
        old = callbacks.pop((tool_id, event), None)
        if func is not None:
            callbacks[(tool_id, event)] = func
        return old

    def set_events(tool_id, event_set, /):
        in_use(tool_id)
        if event_set < 0 or event_set >= 1 << len(names):
            raise ValueError("invalid event set 0x%x" % event_set)
        masks[tool_id] = event_set

    def get_events(tool_id, /):
        check(tool_id)
        return masks.get(tool_id, 0)

    def set_local_events(tool_id, code, event_set, /):
        in_use(tool_id)

    def get_local_events(tool_id, code, /):
        check(tool_id)
        return 0

    def restart_events():
        pass

    def _all_events():
        return {}

    return _Namespace(DEBUGGER_ID=0, COVERAGE_ID=1, PROFILER_ID=2, OPTIMIZER_ID=5,
                      DISABLE=object(), MISSING=object(), events=events,
                      use_tool_id=use_tool_id, clear_tool_id=clear_tool_id,
                      free_tool_id=free_tool_id, get_tool=get_tool,
                      register_callback=register_callback, set_events=set_events,
                      get_events=get_events, set_local_events=set_local_events,
                      get_local_events=get_local_events, restart_events=restart_events,
                      _all_events=_all_events)


def _sys_setup():
    flags = ("debug", "inspect", "interactive", "optimize", "dont_write_bytecode", "no_user_site",
             "no_site", "ignore_environment", "verbose", "bytes_warning", "quiet", "hash_randomization",
             "isolated", "dev_mode", "utf8_mode", "warn_default_encoding", "safe_path", "int_max_str_digits",
             "gil", "thread_inherit_context", "context_aware_warnings")
    sys.flags = _structseq("flags", flags, (0, 0, 0, 0, 1, 1, 0, 1, 0, 0, 0, 0, 1, False, 1, 0, True, 4300, 1, 0, 0))
    sys.float_info = _structseq("float_info", ("max", "max_exp", "max_10_exp", "min", "min_exp", "min_10_exp",
                                               "dig", "mant_dig", "epsilon", "radix", "rounds"),
                                (1.7976931348623157e+308, 1024, 308, 2.2250738585072014e-308, -1021, -307, 15, 53,
                                 2.220446049250313e-16, 2, 1))
    sys.int_info = _structseq("int_info", ("bits_per_digit", "sizeof_digit", "default_max_str_digits",
                                           "str_digits_check_threshold"), (30, 4, 4300, 640))
    sys.hash_info = _structseq("hash_info", ("width", "modulus", "inf", "nan", "imag", "algorithm", "hash_bits",
                                             "seed_bits", "cutoff"),
                               (64, 2305843009213693951, 314159, 0, 1000003, "siphash13", 64, 128, 0))
    sys.thread_info = _structseq("thread_info", ("name", "lock", "version"), (None, None, None))
    sys.abi_info = _Namespace(pointer_bits=64, free_threaded=False, debug=False, byteorder="little")
    sys.float_repr_style = "short"
    sys._jit = _Namespace(is_available=lambda: False, is_enabled=lambda: False, is_active=lambda: False)
    sys._get_cpu_count_config = lambda: -1
    sys.monitoring = _monitoring()
    sys.abiflags = ""
    sys.api_version = 1013
    sys.copyright = "Copyright (c) 2001 Python Software Foundation.\nAll Rights Reserved."
    sys.prefix = sys.exec_prefix = sys.base_prefix = sys.base_exec_prefix = "/usr/local"
    sys.platlibdir = "lib"
    sys.pycache_prefix = None
    sys._git = ("Zembed", "", "")
    sys._framework = ""
    sys._xoptions = {}
    sys.warnoptions = []
    sys.orig_argv = list(sys.argv) if hasattr(sys, "argv") else []
    sys.meta_path = []
    sys.path_hooks = []
    sys.path_importer_cache = {}
    sys.lazy_modules = set()
    # CPython 3.15's standard library modules, which tracebacks name in import hints.
    sys.stdlib_module_names = frozenset((
        "__future__ _abc _aix_support _android_support _apple_support _ast _ast_unparse "
        "_asyncio _bisect _blake2 _bz2 _codecs _codecs_cn _codecs_hk _codecs_iso2022 "
        "_codecs_jp _codecs_kr _codecs_tw _collections _collections_abc _colorize "
        "_compat_pickle _contextvars _csv _ctypes _curses _curses_panel _datetime _dbm "
        "_decimal _elementtree _frozen_importlib _frozen_importlib_external _functools _gdbm "
        "_hashlib _heapq _hmac _imp _interpchannels _interpqueues _interpreters _io "
        "_ios_support _json _locale _lsprof _lzma _markupbase _math_integer _md5 "
        "_multibytecodec _multiprocessing _opcode _opcode_metadata _operator _osx_support "
        "_overlapped _pickle _posixshmem _posixsubprocess _py_abc _py_warnings _pydatetime "
        "_pydecimal _pyio _pylong _pyrepl _queue _random _remote_debugging _scproxy _sha1 "
        "_sha2 _sha3 _signal _sitebuiltins _socket _sqlite3 _sre _ssl _stat _statistics "
        "_string _strptime _struct _suggestions _symtable _sysconfig _thread _threading_local "
        "_tkinter _tokenize _tracemalloc _types _typing _uuid _warnings _weakref _weakrefset "
        "_winapi _wmi _zoneinfo _zstd abc annotationlib antigravity argparse array ast "
        "asyncio atexit base64 bdb binascii bisect builtins bz2 cProfile calendar cmath cmd "
        "code codecs codeop collections colorsys compileall compression concurrent "
        "configparser contextlib contextvars copy copyreg csv ctypes curses dataclasses "
        "datetime dbm decimal difflib dis doctest email encodings ensurepip enum errno "
        "faulthandler fcntl filecmp fileinput fnmatch fractions ftplib functools gc "
        "genericpath getopt getpass gettext glob graphlib grp gzip hashlib heapq hmac html "
        "http idlelib imaplib importlib inspect io ipaddress itertools json keyword linecache "
        "locale logging lzma mailbox marshal math mimetypes mmap modulefinder msvcrt "
        "multiprocessing netrc nt ntpath nturl2path numbers opcode operator optparse os "
        "pathlib pdb pickle pickletools pkgutil platform plistlib poplib posix posixpath "
        "pprint profile profiling pstats pty pwd py_compile pyclbr pydoc pydoc_data pyexpat "
        "queue quopri random re readline reprlib resource rlcompleter runpy sched secrets "
        "select selectors shelve shlex shutil signal site smtplib socket socketserver sqlite3 "
        "ssl stat statistics string stringprep struct subprocess symtable sys sysconfig "
        "syslog tabnanny tarfile tempfile termios textwrap this threading time timeit tkinter "
        "token tokenize tomllib trace traceback tracemalloc tty turtle turtledemo types "
        "typing unicodedata unittest urllib uuid venv warnings wave weakref webbrowser winreg "
        "winsound wsgiref xml xmlrpc zipapp zipfile zipimport zlib zoneinfo "
    ).split())
    sys._stdlib_dir = None
    state = {"trace": None, "profile": None, "max_str": 4300, "switch": 0.005, "hooks": [],
             "asyncgen": (None, None), "coro_depth": 0}

    def setter(key):
        def f(value):
            state[key] = value
        return f

    def getter(key):
        return lambda: state[key]
    sys.getfilesystemencoding = lambda: "utf-8"
    sys.getfilesystemencodeerrors = lambda: "surrogateescape"
    sys.getdefaultencoding = lambda: "utf-8"
    def settrace(function, /):
        state["trace"] = function
        _trace_state[0] = function
        _native.trace_set(_trace_state[0] is not None or _trace_state[1] is not None)

    def setprofile(function, /):
        state["profile"] = function
        _trace_state[1] = function
        _native.trace_set(_trace_state[0] is not None or _trace_state[1] is not None)
    sys.settrace = settrace
    sys.gettrace = getter("trace")
    sys.setprofile = setprofile
    sys.getprofile = getter("profile")
    sys._settraceallthreads = sys.settrace
    sys._setprofileallthreads = sys.setprofile
    sys.setswitchinterval = setter("switch")
    sys.getswitchinterval = getter("switch")
    sys.set_coroutine_origin_tracking_depth = setter("coro_depth")
    sys.get_coroutine_origin_tracking_depth = getter("coro_depth")

    def set_lazy_imports(mode):
        if type(mode) is not str:
            raise TypeError("expected str for mode, got %s" % _tname(mode))
        if mode != "normal" and mode != "all":
            raise ValueError("mode must be 'normal' or 'all'")
        _lazy_state[0] = mode == "all"
        _lazy_state[1] = mode

    def set_lazy_imports_filter(filter):
        if filter is not None and not callable(filter):
            raise TypeError("filter must be callable or None")
        _lazy_state[2] = filter
    sys.set_lazy_imports = set_lazy_imports
    sys.get_lazy_imports = lambda: _lazy_state[1]
    sys.set_lazy_imports_filter = set_lazy_imports_filter
    sys.get_lazy_imports_filter = lambda: _lazy_state[2]

    def set_int_max_str_digits(maxdigits):
        if maxdigits != 0 and maxdigits < 640:
            raise ValueError("maxdigits must be >= %d or 0 for unlimited" % 640)
        state["max_str"] = maxdigits
    sys.set_int_max_str_digits = set_int_max_str_digits
    sys.get_int_max_str_digits = getter("max_str")

    def set_asyncgen_hooks(firstiter=_MISSING, finalizer=_MISSING):
        old = state["asyncgen"]
        state["asyncgen"] = (old[0] if firstiter is _MISSING else firstiter,
                             old[1] if finalizer is _MISSING else finalizer)
    sys.set_asyncgen_hooks = set_asyncgen_hooks
    sys.get_asyncgen_hooks = lambda: _structseq("asyncgen_hooks", ("firstiter", "finalizer"), state["asyncgen"])
    sys.getrefcount = lambda o: 2
    sys.getsizeof = lambda o, default=None: 64
    sys.getallocatedblocks = lambda: 0
    sys.getunicodeinternedsize = lambda **kw: 0
    sys.is_finalizing = lambda: False
    sys._is_gil_enabled = lambda: True
    sys._is_interned = lambda s: False
    sys._is_immortal = lambda o: o is None or o is True or o is False
    sys._clear_type_cache = sys._clear_internal_caches = lambda: None
    sys.call_tracing = lambda func, args: func(*args)
    sys.is_remote_debug_enabled = lambda: False
    sys.is_stack_trampoline_active = lambda: False
    sys.activate_stack_trampoline = sys.deactivate_stack_trampoline = lambda *a: None
    sys.getdlopenflags = lambda: 2
    sys.setdlopenflags = lambda flags: None

    def _getframemodulename(depth=0):
        # The frames of `_abc` stand for CPython's C module, which has none, so the walk
        # skips them, as `typing` expects when an ABC check calls back into it.
        f = sys._getframe(1)
        while True:
            while f is not None and f.f_globals.get("__name__") == "_abc":
                f = f.f_back
            if f is None or depth == 0:
                break
            depth -= 1
            f = f.f_back
        return None if f is None else f.f_globals.get("__name__")

    sys._getframemodulename = _getframemodulename
    sys._current_frames = lambda: {0: sys._getframe(1)}
    sys._current_exceptions = lambda: {}

    def audit(event, *args):
        for hook in list(state["hooks"]):
            hook(event, args)
    sys.audit = audit
    sys.addaudithook = lambda hook: state["hooks"].append(hook)

    def displayhook(value):
        if value is None:
            return
        _B._ = None
        sys.stdout.write(repr(value) + "\n")
        _B._ = value
    sys.displayhook = sys.__displayhook__ = displayhook

    def excepthook(exc_type, value, tb):
        sys.stderr.write("%s\n" % (value,))
    sys.excepthook = sys.__excepthook__ = excepthook

    def unraisablehook(unraisable):
        msg = unraisable.err_msg or "Exception ignored in"
        if unraisable.object is not None:
            sys.stderr.write("%s: %r\n" % (msg, unraisable.object))
        else:
            sys.stderr.write("%s:\n" % msg)
        if unraisable.exc_value is not None:
            out = []
            try:
                _format_chain(unraisable.exc_value, out, [])
            except BaseException:
                out = [type(unraisable.exc_value).__name__ + "\n"]
            sys.stderr.write("".join(out))
    sys.unraisablehook = sys.__unraisablehook__ = unraisablehook
    sys.breakpointhook = sys.__breakpointhook__ = lambda *a, **k: None


# The `sys.settrace` and `sys.setprofile` functions, which `_trace_event` calls.
_trace_state = [None, None]


def _trace_event(frame, event, arg):
    """Report one event to the trace and profile functions, as CPython's trace_trampoline:
    a call goes to the global function, whose result becomes the frame's `f_trace`, and other
    events go to `f_trace`, whose non-None result replaces it. A failing trace function turns
    tracing off and its exception propagates into the frame."""
    _native.trace_pause(1)
    try:
        profile = _trace_state[1]
        if profile is not None and event in ("call", "return"):
            profile(frame, event, arg)
        trace = _trace_state[0]
        if trace is None:
            return
        if event == "call":
            result = trace(frame, event, arg)
            if result is not None:
                frame.f_trace = result
            return
        local = frame.f_trace
        if local is None or (event == "line" and not frame.f_trace_lines):
            return
        result = local(frame, event, arg)
        if result is not None:
            frame.f_trace = result
    except BaseException:
        _trace_state[0] = None
        sys.settrace(None)
        frame.f_trace = None
        raise
    finally:
        _native.trace_pause(-1)


def _trace_exception(frame, exc, event):
    """Report an exception reaching a traced frame, or the frame's return as it leaves, then
    raise the exception again to resume unwinding."""
    arg = (type(exc), exc, exc.__traceback__) if event == "exception" else None
    _trace_event(frame, event, arg)
    _native.trace_rethrow(exc)


_sys_setup()


class _UnraisableHookArgs:
    def __init__(self, e, msg, obj):
        self.exc_type = type(e)
        self.exc_value = e
        self.exc_traceback = e.__traceback__
        self.err_msg = msg
        self.object = obj


def _unraisable(e, msg, obj):
    import sys
    try:
        sys.unraisablehook(_UnraisableHookArgs(e, msg, obj))
    except BaseException:
        pass


def _slice_indexed(s, o=None):
    def bound(v):
        if v is None:
            return None
        f = getattr(type(v), "__index__", None)
        if f is None:
            shown = "integers or None" if type(o) is range else "integers"
            raise TypeError("slice indices must be %s or have an __index__ method" % shown)
        return f(v)
    return slice(bound(s.start), bound(s.stop), bound(s.step))


def _slice_getitem(o, k):
    return o[_slice_indexed(k, o)]


def _slice_setitem(o, k, v):
    o[_slice_indexed(k)] = v


def _slice_delitem(o, k):
    del o[_slice_indexed(k)]


def _module_repr_spec(module, spec):
    name = getattr(spec, "name", None) or "?"
    loader = getattr(spec, "loader", None)
    origin = getattr(spec, "origin", None)
    if origin is None:
        if loader is None:
            return "<module %r>" % (name,)
        if type(loader).__name__ == "NamespaceLoader":
            return "<module %r (namespace) from %r>" % (name, list(spec.submodule_search_locations or ()))
        return "<module %r (%r)>" % (name, loader)
    if getattr(spec, "has_location", False):
        return "<module %r from %r>" % (name, origin)
    return "<module %r (%s)>" % (spec.name, origin)


def _finalize():
    """Run the finalizers a collection queued: `__del__`, or `close` for a generator that
    a `try` block holds open. An exception in one is reported and ignored, as CPython's.
    Finalizers queued while these run join the loop rather than nest."""
    try:
        batch = _native.gc_finalizable()
        while batch:
            for o in batch:
                _finalize_one(o)
            batch = _native.gc_finalizable()
    finally:
        _native.gc_finalize_done()


def _warn_unawaited(coro):
    # A coroutine collected before it started warns through `warnings`, as CPython's
    # `_PyErr_WarnUnawaitedCoroutine` does, and falls back to a plain RuntimeWarning.
    w = sys.modules.get("warnings")
    f = getattr(w, "_warn_unawaited_coroutine", None)
    if f is not None:
        f(coro)
        return
    import _warnings
    _warnings.warn("coroutine '%s' was never awaited" % coro.__qualname__, RuntimeWarning, 1)


def _finalize_one(o):
    t = type(o)
    try:
        if t is _coroutine_type and _native.gen_state(o) == 0:
            _warn_unawaited(o)
        elif t.__name__ in ("generator", "coroutine") and t.__module__ == "builtins":
            o.close()
        elif t.__name__ == "async_generator" and t.__module__ == "builtins":
            hook = _agen_finalizers.pop(id(o), None)
            if hook is not None:
                hook(o)
        else:
            t.__del__(o)
    except BaseException as e:
        _unraisable(e, "Exception ignored while calling deallocator %r" % (getattr(t, "__del__", None),), None)


def _str_maketrans(x, y=None, z=None):
    if y is None:
        if not isinstance(x, dict):
            raise TypeError("if you give only one argument to maketrans it must be a dict")
        out = {}
        for k, v in x.items():
            if isinstance(k, str):
                if len(k) != 1:
                    raise ValueError("string keys in translate table must be of length 1")
                k = ord(k)
            elif not isinstance(k, int):
                raise TypeError("keys in translate table must be strings or integers")
            out[k] = v
        return out
    if not isinstance(x, str) or not isinstance(y, str):
        raise TypeError("maketrans() argument must be str")
    if len(x) != len(y):
        raise ValueError("the first two maketrans arguments must have equal length")
    out = {}
    for a, b in zip(x, y):
        out[ord(a)] = ord(b)
    if z is not None:
        for c in z:
            out[ord(c)] = None
    return out


def _str_translate(self, table):
    parts = []
    for c in self:
        try:
            v = table[ord(c)]
        except LookupError:
            parts.append(c)
            continue
        if v is None:
            continue
        if isinstance(v, int):
            parts.append(chr(v))
        elif isinstance(v, str):
            parts.append(v)
        else:
            raise TypeError("character mapping must return integer, None or str")
    return "".join(parts)


def _bytes_maketrans(frm, to):
    if len(frm) != len(to):
        raise ValueError("maketrans arguments must have same length")
    t = bytearray(range(256))
    for a, b in zip(bytes(frm), bytes(to)):
        t[a] = b
    return bytes(t)


def _bytes_translate(self, table, delete=b""):
    if table is not None and len(table) != 256:
        raise ValueError("translation table must be 256 characters long")
    drop = set(bytes(delete))
    out = bytearray()
    for b in self:
        if b in drop:
            continue
        out.append(b if table is None else table[b])
    return type(self)(out) if type(self) is bytearray else bytes(out)


_native.class_dict_set(str, "maketrans", staticmethod(_str_maketrans))
_native.class_dict_set(str, "translate", _str_translate)
for _t in (bytes, bytearray):
    _native.class_dict_set(_t, "maketrans", staticmethod(_bytes_maketrans))
    _native.class_dict_set(_t, "translate", _bytes_translate)


class sentinel:
    """Create a unique sentinel object with the given name."""

    __slots__ = ("_name", "_module", "_repr")

    def __init__(self, name, /, *, repr=None):
        if not isinstance(name, str):
            raise TypeError("sentinel() argument 1 must be str, not %s" % _tname(name))
        if repr is not None and not isinstance(repr, str):
            raise TypeError("sentinel() argument 'repr' must be str or None, not %s" % _tname(repr))
        self._name = name
        self._repr = repr
        try:
            self._module = sys._getframe(1).f_globals.get("__name__", "__main__")
        except Exception:
            self._module = "__main__"

    # The class keeps its own `__module__`, and an instance reports the module that made it.
    def __getattribute__(self, name):
        if name == "__module__":
            return object.__getattribute__(self, "_module")
        return object.__getattribute__(self, name)

    __name__ = property(lambda self: self._name)

    def __repr__(self):
        return self._name if self._repr is None else self._repr

    def __or__(self, other):
        return _union(self, other)

    def __ror__(self, other):
        return _union(other, self)

    def __reduce__(self):
        return self._name

    def __copy__(self):
        return self

    def __deepcopy__(self, memo):
        return self

    def __init_subclass__(cls, **kw):
        raise TypeError("type 'sentinel' is not an acceptable base type")


_export(sentinel)


def _object_getstate(self):
    d = getattr(self, "__dict__", None)
    state = dict(d) if d else None
    slots = {}
    for k in type(self).__mro__:
        names = k.__dict__.get("__slots__", ())
        if isinstance(names, str):
            names = (names,)
        for n in names:
            if n in ("__dict__", "__weakref__"):
                continue
            if n.startswith("__") and not n.endswith("__"):
                n = "_%s%s" % (k.__name__.lstrip("_"), n)
            try:
                slots[n] = getattr(self, n)
            except AttributeError:
                pass
    if slots:
        return (state, slots)
    return state


def _object_reduce(self, protocol=0):
    import copyreg
    if protocol < 2:
        return copyreg._reduce_ex(self, protocol)
    cls = type(self)
    getnewargs_ex = getattr(self, "__getnewargs_ex__", None)
    if getnewargs_ex is not None:
        args, kwargs = getnewargs_ex()
    else:
        getnewargs = getattr(self, "__getnewargs__", None)
        args, kwargs = (getnewargs() if getnewargs is not None else ()), {}
    state = self.__getstate__()
    listitems = iter(self) if isinstance(self, list) else None
    dictitems = iter(self.items()) if isinstance(self, dict) else None
    if kwargs:
        return (copyreg.__newobj_ex__, (cls, tuple(args), kwargs), state, listitems, dictitems)
    return (copyreg.__newobj__, (cls,) + tuple(args), state, listitems, dictitems)


def _object_reduce_ex(self, protocol=0):
    # An overriding `__reduce__`, even None, runs, as CPython's `object.__reduce_ex__`.
    if getattr(type(self), "__reduce__", None) is not _object_reduce_method:
        return self.__reduce__()
    return _object_reduce(self, protocol)


_object_reduce_method = _object_reduce
_native.class_dict_set(object, "__reduce__", _object_reduce)
_native.class_dict_set(object, "__reduce_ex__", _object_reduce_ex)
_native.class_dict_set(object, "__getstate__", _object_getstate)


def _type_new_winner(winner, name, bases, ns, kw):
    if kw is None:
        return winner.__new__(winner, name, bases, ns)
    return winner.__new__(winner, name, bases, ns, **kw)


def _type_new_slots(meta, name, bases, ns, kw):
    # Any iterable of names may be `__slots__`. The class keeps the original value.
    slots = ns["__slots__"]
    ns = dict(ns)
    ns["__slots__"] = tuple(slots)
    cls = type.__new__(meta, name, bases, ns, **(kw or {}))
    _native.class_dict_set(cls, "__slots__", slots)
    return cls


class Interpolation:
    """One replacement field of a template string (PEP 750)."""

    __slots__ = ("value", "expression", "conversion", "format_spec")
    __match_args__ = ("value", "expression", "conversion", "format_spec")

    def __new__(cls, value, expression="", conversion=None, format_spec=""):
        if not isinstance(expression, str):
            raise TypeError("Interpolation() argument 'expression' must be str, not %s" % _tname(expression))
        if conversion is not None and conversion not in ("s", "r", "a"):
            raise ValueError("Interpolation() argument 'conversion' must be one of 's', 'a' or 'r'")
        if not isinstance(format_spec, str):
            raise TypeError("Interpolation() argument 'format_spec' must be str, not %s" % _tname(format_spec))
        self = object.__new__(cls)
        object.__setattr__(self, "value", value)
        object.__setattr__(self, "expression", expression)
        object.__setattr__(self, "conversion", conversion)
        object.__setattr__(self, "format_spec", format_spec)
        return self

    def __setattr__(self, name, value):
        raise AttributeError("readonly attribute")

    def __repr__(self):
        return "Interpolation(%r, %r, %r, %r)" % (self.value, self.expression, self.conversion, self.format_spec)

    def __reduce__(self):
        return (type(self), (self.value, self.expression, self.conversion, self.format_spec))

    def __init_subclass__(cls, **kw):
        raise TypeError("type 'string.templatelib.Interpolation' is not an acceptable base type")


class Template:
    """A template string (PEP 750): its literal strings and the interpolations between them."""

    __slots__ = ("strings", "interpolations")

    def __new__(cls, *args, **kwargs):
        if kwargs:
            raise TypeError("Template.__new__ only accepts *args arguments")
        strings = []
        interpolations = []
        last_str = False
        for a in args:
            if isinstance(a, str):
                if last_str:
                    strings[-1] += a
                else:
                    strings.append(a)
                last_str = True
            elif isinstance(a, Interpolation):
                if not last_str:
                    strings.append("")
                interpolations.append(a)
                last_str = False
            else:
                raise TypeError("Template.__new__ *args need to be of type 'str' or 'Interpolation', got %s"
                                % _tname(a))
        if not last_str:
            strings.append("")
        self = object.__new__(cls)
        object.__setattr__(self, "strings", tuple(strings))
        object.__setattr__(self, "interpolations", tuple(interpolations))
        return self

    def __setattr__(self, name, value):
        raise AttributeError("readonly attribute")

    @property
    def values(self):
        return tuple([i.value for i in self.interpolations])

    def __iter__(self):
        n = len(self.interpolations)
        for i, s in enumerate(self.strings):
            if s:
                yield s
            if i < n:
                yield self.interpolations[i]

    def __add__(self, other):
        if isinstance(other, Template):
            return Template(*_template_parts(self), *_template_parts(other))
        if isinstance(other, str):
            raise TypeError("can only concatenate string.templatelib.Template (not \"str\") to string.templatelib.Template")
        return NotImplemented

    def __radd__(self, other):
        if isinstance(other, str):
            raise TypeError("can only concatenate str (not \"string.templatelib.Template\") to str")
        return NotImplemented

    def __repr__(self):
        return "Template(strings=%r, interpolations=%r)" % (self.strings, self.interpolations)

    def __reduce__(self):
        from string.templatelib import _template_unpickle
        return (_template_unpickle, (self.strings, self.interpolations))

    def __init_subclass__(cls, **kw):
        raise TypeError("type 'string.templatelib.Template' is not an acceptable base type")


def _template_parts(t):
    out = []
    for i, s in enumerate(t.strings):
        out.append(s)
        if i < len(t.interpolations):
            out.append(t.interpolations[i])
    return out


Template.__module__ = Interpolation.__module__ = "string.templatelib"


# What `_ast` keeps between imports of itself: its node classes and its `compile`.
_ast_state = {"classes": None, "compile": None}


def _ast_compile(source, filename, mode, flags, optimize, feature_version):
    # `compile` of a tree, or of a source with `PyCF_ONLY_AST`. Importing `_ast` registers
    # its `compile`, so a later call imports nothing.
    impl = _ast_state["compile"]
    if impl is None:
        import _ast
        impl = _ast_state["compile"]
    return impl(source, filename, mode, flags, optimize, feature_version)


def __template__(*parts):
    args = []
    for p in parts:
        if type(p) is tuple:
            args.append(Interpolation(*p))
        else:
            args.append(p)
    return Template(*args)


_export(__template__)


def _type_annotations_get(cls):
    d = cls.__dict__
    # A builtin type has no annotations, and `type`'s own dict holds these properties.
    if _native.class_layout(cls) & (1 << 8):
        raise AttributeError("type object '%s' has no attribute '__annotations__'" % cls.__name__)
    if "__annotations__" in d:
        ann = d["__annotations__"]
        return ann if ann is not None else {}
    if "__annotations_cache__" in d:
        return d["__annotations_cache__"]
    annotate = d.get("__annotate_func__", d.get("__annotate__"))
    if annotate is not None:
        ann = annotate(1)
        if not isinstance(ann, dict):
            raise TypeError("__annotate__ returned non-dict of type '%s'" % _tname(ann))
    else:
        ann = {}
    _native.class_dict_set(cls, "__annotations_cache__", ann)
    return ann


def _type_annotations_set(cls, value):
    _native.class_dict_set(cls, "__annotations__", value)
    _native.class_dict_set(cls, "__annotate_func__", None)
    _native.class_dict_del(cls, "__annotations_cache__")


def _type_annotations_del(cls):
    found = _native.class_dict_del(cls, "__annotations__")
    found = _native.class_dict_del(cls, "__annotations_cache__") or found
    if not found:
        raise AttributeError("__annotations__")
    _native.class_dict_set(cls, "__annotate_func__", None)


def _type_annotate_get(cls):
    d = cls.__dict__
    if _native.class_layout(cls) & (1 << 8):
        raise AttributeError("type object '%s' has no attribute '__annotate__'" % cls.__name__)
    if "__annotate_func__" in d:
        return d["__annotate_func__"]
    return d.get("__annotate__")


def _type_annotate_set(cls, value):
    if value is not None and not callable(value):
        raise TypeError("__annotate__ must be callable or None")
    _native.class_dict_set(cls, "__annotate_func__", value)
    if value is not None:
        _native.class_dict_del(cls, "__annotations_cache__")


_native.class_dict_set(type, "__annotations__",
                       property(_type_annotations_get, _type_annotations_set, _type_annotations_del))
_native.class_dict_set(type, "__annotate__", property(_type_annotate_get, _type_annotate_set))


def _getattr_hooked(obj, name, hook):
    try:
        return _getattribute_call(obj, name, type(obj).__getattribute__)
    except AttributeError:
        pass
    return _getattr_hook(obj, name, hook)


def _getattribute_call(obj, name, getattribute):
    try:
        return _call_dunder(getattribute, obj, name)
    except AttributeError as e:
        _attr_context(e, obj, name)
        raise


def _getattr_hook(obj, name, hook):
    try:
        return _call_dunder(hook, obj, name)
    except AttributeError as e:
        _attr_context(e, obj, name)
        raise


def _attr_context(e, obj, name):
    # A failed lookup names its attribute and object for suggestions, unless the error
    # already does, as CPython's `_PyObject_SetAttributeErrorContext`.
    if e.name is None and e.obj is None:
        e.name = name
        e.obj = obj


def _fn_annotations(f):
    ann = f.__annotate__(1)
    if not isinstance(ann, dict):
        raise TypeError("__annotate__ returned non-dict of type '%s'" % _tname(ann))
    _native.fn_cache_annotations(f, ann)
    return ann


def _load_global(globals, name):
    try:
        return globals[name]
    except KeyError:
        pass
    b = dict.get(globals, "__builtins__", _B)
    if type(b) is not dict:
        b = b.__dict__
    try:
        return b[name]
    except KeyError:
        raise NameError("name '%s' is not defined" % name, name=name) from None


# The directory a nested run put first on `sys.path` at its start, or None when it put none.
_path0 = None


def _module_getattr_error(m, name):
    # The message of a failed module attribute lookup, as CPython's module getattr builds it
    # from the module's spec: a shadowed standard library module, a module still initializing,
    # or a submodule whose import has not finished.
    d = m.__dict__
    mod_name = d.get("__name__")
    if not isinstance(mod_name, str):
        raise AttributeError("module has no attribute '%s'" % name, name=name, obj=m)
    if "__spec__" not in d:
        raise AttributeError("module '%s' has no attribute '%s'" % (mod_name, name), name=name,
                             obj=m)
    spec = d["__spec__"]
    origin = None
    if getattr(spec, "has_location", False):
        origin = getattr(spec, "origin", None)
        if not isinstance(origin, str):
            origin = None
    shadowing = False
    if origin is not None and _path0 is not None:
        root = origin.removesuffix("/__init__.py")
        if "/" in root:
            shadowing = root[:root.rindex("/")] == _path0
    names = getattr(sys, "stdlib_module_names", None)
    if shadowing and isinstance(names, (set, frozenset)) and mod_name in names:
        msg = ("module '%s' has no attribute '%s' (consider renaming '%s' since it has the same"
               " name as the standard library module named '%s' and prevents importing that"
               " standard library module)" % (mod_name, name, origin, mod_name))
    elif getattr(spec, "_initializing", False):
        if shadowing:
            msg = ("module '%s' has no attribute '%s' (consider renaming '%s' if it has the"
                   " same name as a library you intended to import)" % (mod_name, name, origin))
        elif origin is not None:
            msg = ("partially initialized module '%s' from '%s' has no attribute '%s' (most"
                   " likely due to a circular import)" % (mod_name, origin, name))
        else:
            msg = ("partially initialized module '%s' has no attribute '%s' (most likely due"
                   " to a circular import)" % (mod_name, name))
    elif name in (getattr(spec, "_uninitialized_submodules", None) or ()):
        msg = ("cannot access submodule '%s' of module '%s' (most likely due to a circular"
               " import)" % (name, mod_name))
    else:
        msg = "module '%s' has no attribute '%s'" % (mod_name, name)
    raise AttributeError(msg, name=name, obj=m)


def _import_from(v, name):
    # `from v import name` past the module's own dict and `sys.modules`, as CPython's
    # `_PyEval_ImportFrom`: any attribute, or an ImportError that names the likely cause.
    try:
        return getattr(v, name)
    except AttributeError:
        pass
    mod_name = getattr(v, "__name__", None)
    if isinstance(mod_name, str):
        x = sys.modules.get("%s.%s" % (mod_name, name))
        if x is not None:
            return x
    else:
        mod_name = None
    shown = "<unknown module name>" if mod_name is None else mod_name
    spec = getattr(v, "__spec__", _import_from)
    if spec is _import_from:
        raise ImportError("cannot import name %r from %r (unknown location)" % (name, shown),
                          name=mod_name, name_from=name)
    origin = None
    if getattr(spec, "has_location", False):
        origin = getattr(spec, "origin", None)
        if not isinstance(origin, str):
            origin = None
    shadowing = False
    if origin is not None and _path0 is not None:
        root = origin.removesuffix("/__init__.py")
        if "/" in root:
            shadowing = root[:root.rindex("/")] == _path0
    names = getattr(sys, "stdlib_module_names", None)
    stdlib = shadowing and isinstance(names, (set, frozenset)) and shown in names
    if origin is None and isinstance(v, type(sys)):
        origin = v.__dict__.get("__file__")
        if not isinstance(origin, str):
            origin = None
    if stdlib:
        msg = ("cannot import name %r from %r (consider renaming %r since it has the same name"
               " as the standard library module named %r and prevents importing that standard"
               " library module)" % (name, shown, origin, shown))
    elif getattr(spec, "_initializing", False):
        if shadowing:
            msg = ("cannot import name %r from %r (consider renaming %r if it has the same name"
                   " as a library you intended to import)" % (name, shown, origin))
        elif origin is not None:
            msg = ("cannot import name %r from partially initialized module %r (most likely due"
                   " to a circular import) (%s)" % (name, shown, origin))
        else:
            msg = ("cannot import name %r from partially initialized module %r (most likely due"
                   " to a circular import)" % (name, shown))
    elif origin is not None:
        msg = "cannot import name %r from %r (%s)" % (name, shown, origin)
    else:
        msg = "cannot import name %r from %r (unknown location)" % (name, shown)
    raise ImportError(msg, name=mod_name, path=origin, name_from=name)


def _module_annotations(m):
    d = m.__dict__
    if "__annotations__" in d:
        return d["__annotations__"]
    annotate = d.get("__annotate__")
    ann = {} if annotate is None else annotate(1)
    if not isinstance(ann, dict):
        raise TypeError("__annotate__ returned non-dict of type '%s'" % _tname(ann))
    d["__annotations__"] = ann
    return ann


_MV_SIZES = {"b": 1, "B": 1, "c": 1, "?": 1, "h": 2, "H": 2, "e": 2, "i": 4, "I": 4, "f": 4,
             "l": 8, "L": 8, "q": 8, "Q": 8, "n": 8, "N": 8, "d": 8, "P": 8}


def _mv_unpack(fmt, b):
    if fmt == "B":
        return b[0]
    if fmt == "c":
        return bytes(b)
    if fmt == "?":
        return b[0] != 0
    if fmt in "efd":
        return _native.bits_float(int.from_bytes(b, "little"), len(b))
    return int.from_bytes(b, "little", signed=fmt in "bhilqn")


def _mv_pack(fmt, v):
    size = _MV_SIZES[fmt]
    if fmt == "c":
        if not isinstance(v, bytes) or len(v) != 1:
            raise ValueError("memoryview: invalid value for format 'c'")
        return v
    if fmt == "?":
        return b"\x01" if v else b"\x00"
    if fmt in "efd":
        if not isinstance(v, (int, float)):
            raise TypeError("memoryview: invalid type for format '%s'" % fmt)
        return _native.float_bits(float(v), size).to_bytes(size, "little")
    if not isinstance(v, int):
        raise TypeError("memoryview: invalid type for format '%s'" % fmt)
    signed = fmt in "bhilqn"
    try:
        return v.to_bytes(size, "little", signed=signed)
    except OverflowError:
        raise ValueError("memoryview: invalid value for format '%s'" % fmt) from None


def _mv_format(fmt):
    f = fmt[1:] if fmt[:1] in "@=" else fmt
    if f not in _MV_SIZES:
        raise NotImplementedError("memoryview: unsupported format %s" % fmt)
    return f


class memoryview:
    """Create a new memoryview object which references the given object."""

    __slots__ = ("_obj", "_root", "_fmt", "_format", "_itemsize", "_start", "_n", "_step",
                 "_readonly", "_released", "_exports", "_shape", "_export", "_base")

    def __new__(cls, object):
        self = _object_new(cls)
        self._export = None
        if isinstance(object, memoryview):
            object._check()
            self._root = object._root
            self._fmt = object._fmt
            self._format = object._format
            self._itemsize = object._itemsize
            self._start = object._start
            self._n = object._n
            self._step = object._step
            self._readonly = object._readonly
            self._shape = object._shape
        elif isinstance(object, (bytes, bytearray)):
            self._root = object
            self._fmt = self._format = "B"
            self._itemsize = 1
            self._start = 0
            self._n = len(object)
            self._step = 1
            self._readonly = not isinstance(object, bytearray)
            self._shape = None
        elif _lookup(type(object), "__buffer__", _MISSING) is not _MISSING:
            # A class with `__buffer__` exports a memoryview, and releasing this view passes
            # that export to its `__release_buffer__`, as CPython's buffer protocol does.
            v = _lookup(type(object), "__buffer__", None)(object, 284)
            if not isinstance(v, memoryview):
                raise TypeError("__buffer__ returned non-memoryview object")
            for name in ("_root", "_fmt", "_format", "_itemsize", "_start", "_n", "_step",
                         "_readonly", "_shape"):
                setattr(self, name, getattr(v, name))
            self._export = v
        elif hasattr(object, "tobytes") and hasattr(object, "typecode"):
            self._root = object
            code = object.typecode
            self._fmt = self._format = {"u": "w", "w": "w"}.get(code, code)
            self._itemsize = object.itemsize
            if self._fmt == "w":
                self._fmt = "I"
            self._start = 0
            self._n = len(object)
            self._step = 1
            self._readonly = False
            self._shape = None
        else:
            raise TypeError("memoryview: a bytes-like object is required, not '%s'" % _tname(object))
        # `obj` reports the exporter at the base of a chain of views, as CPython's does.
        if isinstance(object, memoryview):
            self._base = object._base
        elif self._export is not None:
            self._base = self._export._base
        else:
            self._base = object
        self._obj = object
        self._released = False
        self._exports = 0
        return self

    def _check(self):
        if self._released:
            raise ValueError("operation forbidden on released memoryview object")

    def _raw(self):
        r = self._root
        return r.tobytes() if not isinstance(r, (bytes, bytearray)) else r

    def _item_bytes(self, i):
        size = self._itemsize
        off = self._start + i * self._step * size
        return self._raw()[off:off + size]

    def _write(self, i, data):
        size = self._itemsize
        off = self._start + i * self._step * size
        r = self._root
        if isinstance(r, bytearray):
            r[off:off + size] = data
        else:
            raw = bytearray(r.tobytes())
            raw[off:off + size] = data
            del r[:]
            r.frombytes(bytes(raw))

    def __len__(self):
        self._check()
        if self._shape is not None:
            return self._shape[0] if self._shape else 1
        return self._n

    def __getitem__(self, key):
        self._check()
        if isinstance(key, slice):
            if self._shape is not None and len(self._shape) != 1:
                raise NotImplementedError("multi-dimensional slicing is not implemented")
            start, stop, step = key.indices(self._n)
            v = memoryview(self)
            v._start = self._start + start * self._step * self._itemsize
            v._n = len(range(start, stop, step))
            v._step = self._step * step
            v._shape = None
            return v
        if key is Ellipsis:
            return self
        if isinstance(key, tuple):
            if self._shape == () and key == ():
                return _mv_unpack(self._fmt, self._item_bytes(0))
            raise TypeError("memoryview: invalid slice key" if any(isinstance(k, slice) for k in key)
                            else "memoryview: unsupported index type 'tuple'" if not self._shape
                            else "multi-dimensional sub-views are not implemented")
        if self._shape == ():
            raise TypeError("invalid indexing of 0-dim memory")
        i = _index_or_type(key, "memoryview: invalid slice key")
        if i < 0:
            i += self._n
        if not 0 <= i < self._n:
            raise IndexError("index out of bounds on dimension 1")
        return _mv_unpack(self._fmt, self._item_bytes(i))

    def __setitem__(self, key, value):
        self._check()
        if self._readonly:
            raise TypeError("cannot modify read-only memory")
        if isinstance(key, slice):
            start, stop, step = key.indices(self._n)
            idx = range(start, stop, step)
            src = memoryview(value) if not isinstance(value, memoryview) else value
            if src._fmt != self._fmt or src._itemsize != self._itemsize:
                raise ValueError("memoryview assignment: lvalue and rvalue have different structures")
            if len(src) != len(idx):
                raise ValueError("memoryview assignment: lvalue and rvalue have different structures")
            data = src.tobytes()
            size = self._itemsize
            if isinstance(self._root, bytearray) and self._step == 1 and step == 1:
                off = self._start + start * size
                _native.bytearray_splice(self._root, off, off + len(data), data)
                return
            for j, i in enumerate(idx):
                self._write(i, data[j * size:(j + 1) * size])
            return
        i = _index_or_type(key, "memoryview: invalid slice key")
        if i < 0:
            i += self._n
        if not 0 <= i < self._n:
            raise IndexError("index out of bounds on dimension 1")
        self._write(i, _mv_pack(self._fmt, value))

    def __delitem__(self, key):
        raise TypeError("cannot delete memory")

    def __iter__(self):
        self._check()
        for i in range(self._n):
            yield _mv_unpack(self._fmt, self._item_bytes(i))

    def tobytes(self, order="C"):
        self._check()
        if self._step == 1:
            raw = self._raw()
            return bytes(raw[self._start:self._start + self._n * self._itemsize])
        return b"".join(self._item_bytes(i) for i in range(self._n))

    def __bytes__(self):
        return self.tobytes()

    def __buffer__(self, flags, /):
        """Return a buffer object that exposes the underlying memory of the object."""
        self._check()
        return memoryview(self)

    def __release_buffer__(self, buffer, /):
        """Release the buffer object that exposes the underlying memory of the object."""

    def tolist(self):
        self._check()
        if self._shape == ():
            return _mv_unpack(self._fmt, self._item_bytes(0))
        items = [_mv_unpack(self._fmt, self._item_bytes(i)) for i in range(self._n)]
        if self._shape is not None and len(self._shape) > 1:
            for dim in reversed(self._shape[1:]):
                items = [items[k:k + dim] for k in range(0, len(items), dim)]
        return items

    def hex(self, sep=None, bytes_per_sep=1):
        b = self.tobytes()
        return b.hex() if sep is None else b.hex(sep, bytes_per_sep)

    def cast(self, format, shape=None):
        self._check()
        if not isinstance(format, str):
            raise TypeError("memoryview: format argument must be a string")
        f = _mv_format(format)
        if self._step != 1:
            raise TypeError("memoryview: casts are restricted to C-contiguous views")
        nbytes = self._n * self._itemsize
        size = _MV_SIZES[f]
        if self._fmt not in "Bbc" and f not in "Bbc":
            raise TypeError("memoryview: cannot cast between two non-byte formats")
        if shape is None and nbytes % size:
            raise TypeError("memoryview: length is not a multiple of itemsize")
        v = memoryview(self)
        v._fmt = f
        v._format = format if format[:1] != "@" else f
        v._itemsize = size
        v._n = nbytes // size
        v._shape = None
        if shape is not None:
            shape = tuple(shape)
            n = 1
            for d in shape:
                n *= d
            if n * size != nbytes:
                raise TypeError("memoryview: product(shape) * itemsize != buffer size")
            v._shape = shape
            v._n = n
        return v

    def toreadonly(self):
        self._check()
        v = memoryview(self)
        v._readonly = True
        return v

    def release(self):
        self._released = True
        v = self._export
        if v is not None:
            self._export = None
            f = _lookup(type(self._obj), "__release_buffer__", _MISSING)
            if f is not _MISSING:
                f(self._obj, v)

    def __enter__(self):
        self._check()
        return self

    def __exit__(self, *exc):
        self.release()

    def __eq__(self, other):
        if self is other:
            return True
        if self._released or (isinstance(other, memoryview) and other._released):
            return False
        try:
            o = other if isinstance(other, memoryview) else memoryview(other)
        except TypeError:
            return NotImplemented
        if len(self) != len(o):
            return False
        return self.tolist() == o.tolist()

    def __hash__(self):
        self._check()
        if not self._readonly:
            raise ValueError("cannot hash writable memoryview object")
        if self._fmt not in "Bbc":
            raise ValueError("memoryview: hashing is restricted to formats 'B', 'b' or 'c'")
        return hash(self.tobytes())

    def __repr__(self):
        if self._released:
            return "<released memory at 0x%x>" % id(self)
        return "<memory at 0x%x>" % id(self)

    def count(self, value):
        return self.tolist().count(value)

    def index(self, value, start=0, stop=None):
        items = self.tolist()
        try:
            return items.index(value, start, len(items) if stop is None else stop)
        except ValueError:
            raise ValueError("memoryview.index(x): x not found") from None

    def _info(name):
        def get(self):
            self._check()
            return name(self)
        return property(get)

    obj = _info(lambda self: self._base)
    nbytes = _info(lambda self: self._n * self._itemsize)
    readonly = _info(lambda self: self._readonly)
    itemsize = _info(lambda self: self._itemsize)
    format = _info(lambda self: self._format)
    ndim = _info(lambda self: 1 if self._shape is None else len(self._shape))
    shape = _info(lambda self: (self._n,) if self._shape is None else self._shape)
    strides = _info(lambda self: (self._itemsize * self._step,) if self._shape is None else
                    tuple(self._itemsize * _mv_prod(self._shape[k + 1:]) for k in range(len(self._shape))))
    suboffsets = _info(lambda self: ())
    c_contiguous = _info(lambda self: self._step == 1)
    f_contiguous = _info(lambda self: self._step == 1 and (self._shape is None or len(self._shape) <= 1))
    contiguous = _info(lambda self: self._step == 1)
    released = property(lambda self: self._released)
    del _info

    @classmethod
    def _from_flags(cls, object, flags):
        return cls(object)

    __class_getitem__ = classmethod(lambda cls, item: __import__("types").GenericAlias(cls, item))


def _mv_prod(dims):
    n = 1
    for d in dims:
        n *= d
    return n


def _index_or_type(key, message):
    try:
        return _index(key)
    except TypeError:
        raise TypeError(message) from None


_object_new = object.__new__
memoryview.__module__ = "builtins"
_export(memoryview)


def _builtin_reduce(self):
    # A builtin pickles by its name, and a bound builtin method as getattr on its receiver,
    # as CPython's `meth_reduce` does.
    s = self.__self__
    if s is None or type(s) is type(_native):
        return self.__qualname__
    return (getattr, (s, self.__name__))


_native.class_dict_set(type(len), "__reduce__", _builtin_reduce)


class _ReduceProbe:
    def method(self):
        pass


def _method_reduce(self):
    # A bound method pickles as getattr on its receiver, as CPython's `method_reduce`. A
    # private name is mangled with the receiver's class, or the receiver when it is a class.
    s = self.__self__
    name = self.__func__.__name__
    if (type(name) is str and len(name) > 2 and name[:2] == "__" and name[-2:] != "__"
            and "." not in name):
        owner = (s if isinstance(s, type) else type(s)).__name__.lstrip("_")
        if owner:
            name = "_" + owner + name
    return (getattr, (s, name))


def _descriptor_reduce(self):
    # A method descriptor pickles as getattr on its class, as CPython's `descr_reduce`.
    return (getattr, (self.__objclass__, self.__name__))


_native.class_dict_set(type(_ReduceProbe().method), "__reduce__", _method_reduce)


def _seqiter_reducer(empty):
    # A sequence iterator pickles as `iter` on its sequence and its index, and an ended one
    # as `iter` on an empty sequence, as CPython's iterators do.
    def __reduce__(self):
        st = _native.iter_state(self)
        if st is None:
            return (iter, (empty(),))
        return (iter, (st[0],), st[1])
    return __reduce__


def _seqiter_setstate(self, index):
    _native.iter_set_index(self, index)


for _seq, _empty in (([], list), ((), tuple), ("", str), (b"", tuple)):
    _native.class_dict_set(type(iter(_seq)), "__reduce__", _seqiter_reducer(_empty))
    _native.class_dict_set(type(iter(_seq)), "__setstate__", _seqiter_setstate)
del _seq, _empty


def _refuse_reduce(self, protocol=0):
    # CPython refuses an object whose type keeps C state beyond its instance dict.
    raise TypeError("cannot pickle %r object" % type(self).__name__)


for _t in (staticmethod, classmethod):
    _native.class_dict_set(_t, "__reduce_ex__", _refuse_reduce)
_native.class_dict_set(type(list.append), "__reduce__", _descriptor_reduce)
_native.class_dict_set(type(...), "__reduce__", lambda self: "Ellipsis")
_native.class_dict_set(type(NotImplemented), "__reduce__", lambda self: "NotImplemented")
_native.class_dict_set(range, "__reduce__", lambda self: (range, (self.start, self.stop, self.step)))
del _ReduceProbe


def _set_reduce(self):
    # A set pickles its items as a list and its instance dict as state, as CPython's.
    return (type(self), (list(self),), getattr(self, "__dict__", None) or None)


def _bytearray_reduce_ex(self, protocol=0):
    state = getattr(self, "__dict__", None) or None
    if protocol < 3:
        return (type(self), (str(bytes(self), "latin-1"), "latin-1"), state)
    return (type(self), (bytes(self),), state)


_native.class_dict_set(set, "__reduce__", _set_reduce)
_native.class_dict_set(frozenset, "__reduce__", _set_reduce)
_native.class_dict_set(bytearray, "__reduce_ex__", _bytearray_reduce_ex)
_native.class_dict_set(bytearray, "__reduce__", lambda self: _bytearray_reduce_ex(self, 0))


def _bytearray_resize(self, size, /):
    size = _index(size)
    if size < 0:
        raise ValueError("Can only resize to positive sizes, got %d" % size)
    n = len(self)
    if size < n:
        del self[size:]
    else:
        self.extend(bytes(size - n))


_native.class_dict_set(bytearray, "resize", _bytearray_resize)


def _bytearray_take_bytes(self, n=None, /):
    size = len(self)
    if n is None:
        n = size
    else:
        n = _index(n)
        if n < 0:
            n += size
        if not 0 <= n <= size:
            raise IndexError("can't take %d bytes outside size %d" % (n if n >= 0 else n - size, size))
    out = bytes(self[:n])
    del self[:n]
    return out


_native.class_dict_set(bytearray, "take_bytes", _bytearray_take_bytes)


# Attributes of builtin types that CPython's `dir()` lists.

def _float_getformat(cls, *args):
    if len(args) != 1:
        raise TypeError("float.__getformat__() takes exactly one argument (%d given)" % len(args))
    t = args[0]
    if not isinstance(t, str):
        raise TypeError("__getformat__() argument must be str, not %s" % _tname(t))
    if t != "double" and t != "float":
        raise ValueError("__getformat__() argument 1 must be 'double' or 'float'")
    return "IEEE, little-endian"


_HEX_SPACE = " \t\n\r\x0b\x0c"


def _hex_inf_nan(s, i):
    # Returns (value, end) for an infinity or NaN at `s[i:]`, or (None, i).
    j = i
    neg = False
    if j < len(s) and s[j] in "+-":
        neg = s[j] == "-"
        j += 1
    low = s[j:j + 8].lower()
    if low.startswith("inf"):
        j += 8 if low == "infinity" else 3
        return (-_INF if neg else _INF), j
    if low.startswith("nan"):
        return _INF - _INF, j + 3
    return None, i


_INF = 1e300 * 1e300


def _hex_parse(s):
    # Returns (negative, mantissa, exponent) with the value mantissa * 2**exponent.
    bad = "invalid hexadecimal floating-point string"
    n = len(s)
    i = 0
    while i < n and s[i] in _HEX_SPACE:
        i += 1
    v, j = _hex_inf_nan(s, i)
    if v is None:
        neg = i < n and s[i] == "-"
        if i < n and s[i] in "+-":
            i += 1
        if s[i:i + 2] in ("0x", "0X"):
            i += 2
        digits = "0123456789abcdefABCDEF"
        start = i
        while i < n and s[i] in digits:
            i += 1
        whole = s[start:i]
        frac = ""
        if i < n and s[i] == ".":
            i += 1
            start = i
            while i < n and s[i] in digits:
                i += 1
            frac = s[start:i]
        if not whole and not frac:
            raise ValueError(bad)
        exp = 0
        if i < n and s[i] in "pP":
            i += 1
            start = i
            if i < n and s[i] in "+-":
                i += 1
            if i >= n or s[i] not in "0123456789":
                raise ValueError(bad)
            while i < n and s[i] in "0123456789":
                i += 1
            exp = int(s[start:i])
        j = i
    while j < n and s[j] in _HEX_SPACE:
        j += 1
    if j != n:
        raise ValueError(bad)
    if v is not None:
        return v
    return neg, int(whole + frac, 16), exp - 4 * len(frac)


def _hex_round(neg, mant, exp):
    # Rounds mant * 2**exp to the nearest double, ties to even, and returns its bits.
    nb = mant.bit_length()
    top = nb - 1 + exp
    if top >= 1024:
        raise OverflowError("hexadecimal value too large to represent as a float")
    lsb = max(top - 52, -1074)
    shift = lsb - exp
    if shift > nb:
        q = 0
    elif shift > 0:
        q = mant >> shift
        rem = mant - (q << shift)
        half = 1 << (shift - 1)
        if rem > half or (rem == half and q & 1):
            q += 1
    else:
        q = mant << -shift
    if q.bit_length() > 53:
        q >>= 1
        lsb += 1
    if q and q.bit_length() - 1 + lsb >= 1024:
        raise OverflowError("hexadecimal value too large to represent as a float")
    if q.bit_length() == 53:
        bits = ((lsb + 1075) << 52) | (q - (1 << 52))
    else:
        bits = q
    return bits | (1 << 63 if neg else 0)


def _float_fromhex(cls, s, /):
    if not isinstance(s, str):
        raise TypeError("bad argument type for built-in operation")
    r = _hex_parse(s)
    if type(r) is float:
        x = r
    else:
        x = _native.bits_float(_hex_round(*r), 8)
    return x if cls is float else cls(x)


def _as_double(v):
    # The value of `v` as a double, as CPython's PyFloat_AsDouble computes it.
    if isinstance(v, float):
        return float.__float__(v)
    f = _lookup(type(v), "__float__", _MISSING)
    if f is not _MISSING:
        r = _call_dunder(f, v)
        if not isinstance(r, float):
            raise TypeError("%s.__float__ returned non-float (type %s)" % (_tname(v), _tname(r)))
        return float.__float__(r)
    if _lookup(type(v), "__index__", _MISSING) is not _MISSING:
        return float(_index(v))
    raise TypeError("must be real number, not %s" % _tname(v))


def _float_from_number(cls, number, /):
    if type(number) is float and cls is float:
        return number
    x = _as_double(number)
    return x if cls is float else cls(x)


def _float_getnewargs(self, /):
    if not isinstance(self, float):
        raise TypeError("descriptor '__getnewargs__' for 'float' objects doesn't apply to a '%s' object"
                        % _tname(self))
    return (float.__float__(self),)


def _complex_check(self, name):
    if not isinstance(self, complex):
        raise TypeError("descriptor '%s' for 'complex' objects doesn't apply to a '%s' object"
                        % (name, _tname(self)))


def _complex_complex(self, /):
    _complex_check(self, "__complex__")
    if type(self) is complex:
        return self
    return complex(self.real, self.imag)


def _complex_getnewargs(self, /):
    _complex_check(self, "__getnewargs__")
    return (self.real, self.imag)


def _complex_from_number(cls, number, /):
    if type(number) is complex and cls is complex:
        return number
    if isinstance(number, complex):
        z = complex(number.real, number.imag)
    else:
        f = _lookup(type(number), "__complex__", _MISSING)
        if f is not _MISSING:
            z = _call_dunder(f, number)
            if not isinstance(z, complex):
                raise TypeError("__complex__ returned non-complex (type %s)" % _tname(z))
            z = complex(z.real, z.imag)
        else:
            z = complex(_as_double(number), 0.0)
    return z if cls is complex else cls(z)


_native.class_dict_set(float, "__getformat__", classmethod(_float_getformat))
_native.class_dict_set(float, "fromhex", classmethod(_float_fromhex))
_native.class_dict_set(float, "from_number", classmethod(_float_from_number))
_native.class_dict_set(float, "__getnewargs__", _float_getnewargs)
_native.class_dict_set(complex, "__complex__", _complex_complex)
_native.class_dict_set(complex, "__getnewargs__", _complex_getnewargs)
_native.class_dict_set(complex, "from_number", classmethod(_complex_from_number))


def _range_arg(name, args):
    if len(args) != 1:
        raise TypeError("range.%s() takes exactly one argument (%d given)" % (name, len(args)))
    return args[0]


def _range_find(r, x):
    # Returns the index of the int `x` in the range `r`, or -1.
    if r.step > 0:
        inside = r.start <= x < r.stop
    else:
        inside = r.stop < x <= r.start
    if inside and (x - r.start) % r.step == 0:
        return (x - r.start) // r.step
    return -1


def _range_count(self, *args):
    x = _range_arg("count", args)
    if type(x) is int or type(x) is bool:
        return 1 if _range_find(self, int(x)) >= 0 else 0
    n = 0
    for v in self:
        if v is x or v == x:
            n += 1
    return n


def _range_index(self, *args):
    x = _range_arg("index", args)
    if type(x) is int or type(x) is bool:
        i = _range_find(self, int(x))
        if i < 0:
            raise ValueError("range.index(x): x not in range")
        return i
    i = 0
    for v in self:
        if v is x or v == x:
            return i
        i += 1
    raise ValueError("sequence.index(x): x not in sequence")


def _range_reversed(self, /):
    n = len(self)
    if n == 0:
        return iter(range(0))
    last = self.start + (n - 1) * self.step
    return iter(range(last, self.start - self.step, -self.step))


_native.class_dict_set(range, "count", _range_count)
_native.class_dict_set(range, "index", _range_index)
_native.class_dict_set(range, "__reversed__", _range_reversed)


class _DictReverseIter:
    # Iterates a snapshot of a dict or view backwards and fails when its size changes.
    def __init__(self, src, items):
        self._src = src
        self._items = items
        self._n = len(src)
        self._i = len(items) - 1

    def __iter__(self):
        return self

    def __next__(self):
        i = self._i
        if i < 0:
            raise StopIteration
        if len(self._src) != self._n:
            self._i = -1
            raise RuntimeError("dictionary changed size during iteration")
        self._i = i - 1
        return self._items[i]

    def __length_hint__(self):
        return self._i + 1

    def __reduce__(self):
        return (iter, (self._items[self._i::-1] if self._i >= 0 else [],))


_dict_rev_types = {}
for _n in ("key", "value", "item"):
    _dict_rev_types[_n] = type("dict_reverse%siterator" % _n, (_DictReverseIter,), {"__module__": "builtins"})


def _dict_reversed(self, /):
    if not isinstance(self, dict):
        raise TypeError("descriptor '__reversed__' for 'dict' objects doesn't apply to a '%s' object"
                        % _tname(self))
    return _dict_rev_types["key"](self, list(dict.keys(self)))


def _dict_view_reversed(kind):
    def __reversed__(self, /):
        return _dict_rev_types[kind](self, list(self))
    return __reversed__


def _dict_ror(self, other, /):
    if not isinstance(self, dict) or not isinstance(other, dict):
        return NotImplemented
    r = dict(other)
    r.update(self)
    return r


_native.class_dict_set(dict, "__reversed__", _dict_reversed)
_native.class_dict_set(dict, "__ror__", _dict_ror)
_native.class_dict_set(type({}.keys()), "__reversed__", _dict_view_reversed("key"))
_native.class_dict_set(type({}.values()), "__reversed__", _dict_view_reversed("value"))
_native.class_dict_set(type({}.items()), "__reversed__", _dict_view_reversed("item"))


def _set_reflected(name):
    def reflected(self, other, /):
        if not isinstance(self, (set, frozenset)) or not isinstance(other, (set, frozenset)):
            return NotImplemented
        base = set if isinstance(other, set) else frozenset
        return getattr(base, name)(other, self)
    reflected.__name__ = "__r" + name[2:]
    return reflected


for _t in (set, frozenset):
    for _n in ("__and__", "__or__", "__sub__", "__xor__"):
        _native.class_dict_set(_t, "__r" + _n[2:], _set_reflected(_n))


def _str_rmod(self, other, /):
    if not isinstance(other, str):
        return NotImplemented
    return _percent(other, self, False)


def _str_getnewargs(self, /):
    if not isinstance(self, str):
        raise TypeError("descriptor '__getnewargs__' for 'str' objects doesn't apply to a '%s' object"
                        % _tname(self))
    return (str.__str__(self),)


_native.class_dict_set(str, "__rmod__", _str_rmod)
_native.class_dict_set(str, "__getnewargs__", _str_getnewargs)


def _bytes_mod_dunder(t):
    def __mod__(self, value, /):
        if not isinstance(self, t):
            return NotImplemented
        r = _percent(self, value, True)
        return r if t is bytes else bytearray(r)

    def __rmod__(self, value, /):
        if not isinstance(value, t):
            return NotImplemented
        r = _percent(value, self, True)
        return r if t is bytes else bytearray(r)
    return __mod__, __rmod__


def _bytes_check(self, name):
    if not isinstance(self, bytes):
        raise TypeError("descriptor '%s' for 'bytes' objects doesn't apply to a '%s' object"
                        % (name, _tname(self)))


def _bytes_bytes(self, /):
    _bytes_check(self, "__bytes__")
    return self if type(self) is bytes else bytes(memoryview(self))


def _bytes_getnewargs(self, /):
    _bytes_check(self, "__getnewargs__")
    return (bytes(memoryview(self)),)


for _t in (bytes, bytearray):
    _m, _r = _bytes_mod_dunder(_t)
    _native.class_dict_set(_t, "__mod__", _m)
    _native.class_dict_set(_t, "__rmod__", _r)
_native.class_dict_set(bytes, "__bytes__", _bytes_bytes)
_native.class_dict_set(bytes, "__getnewargs__", _bytes_getnewargs)


_code_type = type(_g.__code__)


def _code_lines(self, /):
    return iter(_native.code_lines(self))


def _code_positions(self, /):
    # Positions per two-byte code unit, as CPython yields them. Columns are not kept.
    for start, end, line in _native.code_lines(self):
        for _ in range(start - start % 2, end, 2):
            yield (line, line, None, None)


_CODE_KEYS = ("co_argcount", "co_posonlyargcount", "co_kwonlyargcount", "co_nlocals", "co_stacksize",
              "co_flags", "co_firstlineno", "co_code", "co_consts", "co_names", "co_varnames",
              "co_freevars", "co_cellvars", "co_filename", "co_name", "co_qualname", "co_linetable",
              "co_exceptiontable")


def _code_replace(self, /, *args, **kw):
    if args:
        raise TypeError("replace() takes no positional arguments")
    new = {"co_name": None, "co_qualname": None, "co_filename": None, "co_firstlineno": None,
           "co_flags": None, "co_consts": None, "co_names": None, "co_varnames": None}
    for k, v in kw.items():
        if k not in _CODE_KEYS:
            raise TypeError("replace() got an unexpected keyword argument '%s'" % k)
        if k in ("co_firstlineno", "co_flags"):
            v = _index(v)
            if v > 2147483647 or v < -2147483648:
                raise OverflowError("Python int too large to convert to C int")
            if k == "co_firstlineno" and v < 0:
                raise ValueError("co_firstlineno must be a positive integer")
            if k == "co_flags" and v < 0:
                raise ValueError("code: co_flags must be a non-negative integer")
        elif k in ("co_name", "co_qualname", "co_filename"):
            if not isinstance(v, str):
                raise TypeError("replace() argument '%s' must be str, not %s"
                                % (k, "None" if v is None else _tname(v)))
        elif k in ("co_consts", "co_names", "co_varnames"):
            if not isinstance(v, tuple):
                raise TypeError("replace() argument '%s' must be tuple, not %s" % (k, _tname(v)))
            if len(v) != len(getattr(self, k)):
                raise ValueError("replace() cannot change the length of %s" % k)
            if k != "co_consts" and not all(type(x) is str for x in v):
                raise TypeError("%s must contain only strings" % k)
            v = tuple(v)
        elif k in ("co_code", "co_linetable", "co_exceptiontable"):
            if not isinstance(v, bytes):
                raise TypeError("replace() argument '%s' must be bytes, not %s" % (k, _tname(v)))
            if k == "co_code" and v != self.co_code:
                raise ValueError("replace() cannot change co_code")
            continue
        elif v != getattr(self, k):
            raise ValueError("replace() cannot change %s" % k)
        else:
            continue
        new[k] = v
    return _native.code_replace(self, new["co_name"], new["co_qualname"], new["co_filename"],
                                new["co_firstlineno"], new["co_flags"], new["co_consts"],
                                new["co_names"], new["co_varnames"])


_native.class_dict_set(_code_type, "co_lines", _code_lines)
_native.class_dict_set(_code_type, "co_positions", _code_positions)
_native.class_dict_set(_code_type, "replace", _code_replace)
_native.class_dict_set(_code_type, "__replace__", _code_replace)


_GEN_STATES = ("GEN_CREATED", "GEN_SUSPENDED", "GEN_RUNNING", "GEN_CLOSED")


def _gen_state_name(self):
    return _GEN_STATES[_native.gen_state(self)]


_native.class_dict_set(_generator_type, "gi_state", property(_gen_state_name))
# The run records no coroutine origins, as CPython with an origin tracking depth of 0.
_native.class_dict_set(_coroutine_type, "cr_origin", property(lambda self: None))
_native.class_dict_set(_coroutine_type, "cr_state",
                       property(lambda self: "CORO_" + _GEN_STATES[_native.gen_state(self)][4:]))
_native.class_dict_set(_generator_type, "__class_getitem__", classmethod(_class_getitem))


class coroutine_wrapper:
    # The iterator `coroutine.__await__` returns, which forwards to the coroutine.
    def __init__(self, coro):
        self._coro = coro

    def __iter__(self):
        return self

    def __next__(self):
        return self._coro.send(None)

    def send(self, value):
        return self._coro.send(value)

    def throw(self, *args):
        return self._coro.throw(*args)

    def close(self):
        return self._coro.close()


def _coroutine_await(self, /):
    return coroutine_wrapper(self)


_native.class_dict_set(_coroutine_type, "__await__", _coroutine_await)


_frame_type = type(sys._getframe())
# Trace settings of frames that differ from the defaults (None, True, False), by frame.
_frame_trace = {}


def _frame_builtins(self):
    b = self.f_globals.get("__builtins__", _B)
    return b.__dict__ if type(b) is type(sys) else b


def _frame_setting(index, default, check):
    def get(self):
        s = _frame_trace.get(self)
        return default if s is None else s[index]

    def set(self, value):
        if check and type(value) is not bool:
            raise TypeError("attribute value type must be bool")
        s = list(_frame_trace.get(self, (None, True, False)))
        s[index] = value
        if index == 2:
            _native.trace_opcodes(self, value)
        if s == [None, True, False]:
            _frame_trace.pop(self, None)
        else:
            _frame_trace[self] = tuple(s)

    def delete(self):
        set(self, default)
    return property(get, set, delete)


def _frame_clear(self, /):
    f = sys._getframe(1)
    while f is not None:
        if f is self:
            raise RuntimeError("cannot clear an executing frame")
        f = f.f_back
    g = self.f_generator
    if g is not None and _native.gen_state(g) == 1:
        raise RuntimeError("cannot clear an suspended frame")
    _frame_trace.pop(self, None)


_native.class_dict_set(_frame_type, "f_builtins", property(_frame_builtins))
_native.class_dict_set(_frame_type, "f_trace", _frame_setting(0, None, False))
_native.class_dict_set(_frame_type, "f_trace_lines", _frame_setting(1, True, True))
_native.class_dict_set(_frame_type, "f_trace_opcodes", _frame_setting(2, False, True))
_native.class_dict_set(_frame_type, "clear", _frame_clear)


def _frame_set_lineno(self, value):
    n = _native.frame_jump(self, value, False)
    if n:
        import warnings
        warnings.warn("assigning None to %d unbound local%s" % (n, "" if n == 1 else "s"), RuntimeWarning, stacklevel=2)
    _native.frame_jump(self, value, True)


_native.class_dict_set(_frame_type, "f_lineno", property(_frame_type.__dict__["f_lineno"].__get__, _frame_set_lineno))


def _exc_setstate(self, state, /):
    if state is not None:
        if not isinstance(state, dict):
            raise TypeError("state is not a dictionary")
        for k, v in state.items():
            setattr(self, k, v)


def _chars_get(self):
    d = _native.exc_attrs(self)
    if "characters_written" not in d:
        raise AttributeError("characters_written")
    return d["characters_written"]


def _chars_set(self, v):
    _native.exc_attrs(self)["characters_written"] = _index(v)


def _chars_del(self):
    d = _native.exc_attrs(self)
    if "characters_written" not in d:
        raise AttributeError("characters_written")
    del d["characters_written"]


_native.class_dict_set(BaseException, "__setstate__", _exc_setstate)
_native.class_dict_set(OSError, "characters_written", property(_chars_get, _chars_set, _chars_del))
for _c, _names in ((SyntaxError, ("msg", "filename", "lineno", "offset", "text", "end_lineno",
                                  "end_offset", "print_file_and_line", "_metadata")),
                   (ImportError, ("name_from",)),
                   (UnicodeEncodeError, ("encoding", "object", "start", "end", "reason")),
                   (UnicodeDecodeError, ("encoding", "object", "start", "end", "reason")),
                   (UnicodeTranslateError, ("encoding", "object", "start", "end", "reason"))):
    for _n in _names:
        _native.class_dict_set(_c, _n, _exc_attr(_n))
for _t in (BaseExceptionGroup, ExceptionGroup):
    _native.class_dict_set(_t, "__class_getitem__", classmethod(_class_getitem))


def _exc_reduce(self, /):
    d = self.__dict__
    return (type(self), self.args, d) if d else (type(self), self.args)


def _oserror_reduce(self, /):
    args = self.args
    d = _native.exc_attrs(self)
    if d.get("filename") is not None:
        args = (d.get("errno"), d.get("strerror"), d["filename"])
        if d.get("filename2") is not None:
            args += (None, d["filename2"])
    elif "characters_written" in d and isinstance(self, BlockingIOError) and len(args) == 2:
        args += (d["characters_written"],)
    return (type(self), args, self.__dict__) if self.__dict__ else (type(self), args)


def _import_error_init(self, *args, **kw):
    BaseException.__init__(self, *args, **kw)
    _native.exc_attrs(self)["msg"] = args[0] if len(args) == 1 else None


def _import_error_reduce(self, /):
    state = dict(self.__dict__)
    for k in ("name", "path", "name_from"):
        v = _native.exc_attrs(self).get(k)
        if v is not None:
            state[k] = v
    return (type(self), self.args, state) if state else (type(self), self.args)


def _attribute_error_reduce(self, /):
    state = dict(self.__dict__)
    name = _native.exc_attrs(self).get("name")
    if name is not None:
        state["name"] = name
    state["args"] = self.args
    return (type(self), self.args, state)


_native.class_dict_set(BaseException, "__reduce__", _exc_reduce)
_native.class_dict_set(OSError, "__reduce__", _oserror_reduce)
_native.class_dict_set(ImportError, "__init__", _import_error_init)
_native.class_dict_set(ImportError, "__reduce__", _import_error_reduce)
_native.class_dict_set(AttributeError, "__reduce__", _attribute_error_reduce)


def _super_get(self, obj, owner=None, /):
    if obj is None or self.__self__ is not None:
        return self
    return type(self)(self.__thisclass__, obj)


def _property_fget_name(fget):
    name = getattr(fget, "__name__", _MISSING)
    if name is _MISSING:
        raise AttributeError("'property' object has no attribute '__name__'")
    return name


def _wrapped_annotations_get(self):
    d = self.__dict__
    if "__annotations__" in d:
        return d["__annotations__"]
    ann = self.__func__.__annotations__
    d["__annotations__"] = ann
    return ann


def _wrapped_annotations_set(self, value):
    self.__dict__["__annotations__"] = value


def _wrapped_annotations_del(self):
    d = self.__dict__
    if "__annotations__" not in d:
        raise AttributeError("__annotations__")
    del d["__annotations__"]


def _wrapped_annotate_get(self):
    d = self.__dict__
    if "__annotate__" in d:
        return d["__annotate__"]
    annotate = getattr(self.__func__, "__annotate__", None)
    d["__annotate__"] = annotate
    return annotate


def _wrapped_annotate_set(self, value):
    self.__dict__["__annotate__"] = value


def _wrapped_annotate_del(self):
    d = self.__dict__
    if "__annotate__" not in d:
        raise AttributeError("__annotate__")
    del d["__annotate__"]


def _staticmethod_call(self, /, *args, **kwargs):
    return self.__func__(*args, **kwargs)


_native.class_dict_set(super, "__get__", _super_get)
for _t in (staticmethod, classmethod):
    _native.class_dict_set(_t, "__annotations__", property(_wrapped_annotations_get, _wrapped_annotations_set,
                                                         _wrapped_annotations_del))
    _native.class_dict_set(_t, "__annotate__", property(_wrapped_annotate_get, _wrapped_annotate_set,
                                                      _wrapped_annotate_del))
_native.class_dict_set(staticmethod, "__call__", _staticmethod_call)


def _wrapped_attr(name):
    # An attribute the wrapper copies from its function, as CPython's functools.wraps does.
    def get(self):
        d = self.__dict__
        if name in d:
            return d[name]
        v = getattr(self.__func__, name, _MISSING)
        if v is _MISSING:
            raise AttributeError("'%s' object has no attribute '%s'" % (_tname(self), name))
        return v

    def set(self, value):
        self.__dict__[name] = value
    return property(get, set)


def _wrapped_init(self, function, /):
    # The wrapper copies its function's names and doc into its dict, as CPython's `sm_init`.
    # The parameter's name is the one `inspect.signature` reports for CPython's wrappers.
    d = self.__dict__
    for n in ("__module__", "__name__", "__qualname__", "__doc__"):
        try:
            d[n] = getattr(function, n)
        except AttributeError:
            pass


for _t in (staticmethod, classmethod):
    for _n in ("__name__", "__qualname__"):
        _native.class_dict_set(_t, _n, _wrapped_attr(_n))
    _native.class_dict_set(_t, "__init__", _wrapped_init)
_native.class_dict_set(staticmethod, "__repr__", lambda self: "<staticmethod(%r)>" % (self.__func__,))


def _type_params_get(obj):
    # Only the object's own dict holds its type parameters (PEP 695). The dict of `type`
    # holds this property itself.
    value = obj.__dict__.get("__type_params__", ())
    return () if type(value) is property else value


def _fn_type_params_set(f, value):
    if not isinstance(value, tuple):
        raise TypeError("__type_params__ must be set to a tuple")
    f.__dict__["__type_params__"] = value


def _type_type_params_set(cls, value):
    _type_check_mutable(cls, "__type_params__")
    if not isinstance(value, tuple):
        raise TypeError("__type_params__ must be set to a tuple, not %s" % _tname(value))
    _native.class_dict_set(cls, "__type_params__", value)


_native.class_dict_set(type(_g), "__type_params__", property(_type_params_get, _fn_type_params_set))
_native.class_dict_set(type, "__type_params__", property(_type_params_get, _type_type_params_set))
_native.class_dict_set(classmethod, "__repr__", lambda self: "<classmethod(%r)>" % (self.__func__,))
for _t in (enumerate, slice, staticmethod, classmethod, _MappingProxy, _coroutine_type,
           _async_generator_type):
    _native.class_dict_set(_t, "__class_getitem__", classmethod(_class_getitem))


def _type_check_mutable(cls, name):
    if _native.class_layout(cls) & ((1 << 8) | (1 << 14)):
        raise TypeError("cannot set '%s' attribute of immutable type '%s'" % (name, cls.__name__))


def _type_abstract_get(cls):
    if cls is not type:
        d = _native.class_dict(cls)
        if "__abstractmethods__" in d:
            return d["__abstractmethods__"]
    raise AttributeError("__abstractmethods__")


def _type_abstract_set(cls, value):
    _type_check_mutable(cls, "__abstractmethods__")
    abstract = bool(value)
    _native.class_dict_set(cls, "__abstractmethods__", value)
    _native.set_abstract(cls, abstract)


def _type_abstract_del(cls):
    _type_check_mutable(cls, "__abstractmethods__")
    if cls is type or not _native.class_dict_del(cls, "__abstractmethods__"):
        raise AttributeError("__abstractmethods__")
    _native.set_abstract(cls, False)


def _type_params_get(cls):
    if cls is type:
        return ()
    return _native.class_dict(cls).get("__type_params__", ())


def _type_params_set(cls, value):
    _type_check_mutable(cls, "__type_params__")
    _native.class_dict_set(cls, "__type_params__", value)


_SUBCLASS_FLAGS = ((int, 1 << 24), (list, 1 << 25), (tuple, 1 << 26), (bytes, 1 << 27),
                   (str, 1 << 28), (dict, 1 << 29), (BaseException, 1 << 30), (type, 1 << 31))


_GC_TYPES = (list, dict, tuple, set, frozenset, type, BaseException, memoryview, map, zip, filter,
             reversed, enumerate, slice)
_FINAL_TYPES = (bool, memoryview, range, slice, type(None), type(NotImplemented), type(...))


def _type_flags(cls):
    # The Py_TPFLAGS_* bits that CPython sets on a class like this one.
    layout = _native.class_layout(cls)
    flags = 1 << 12
    mro = cls.__mro__
    if layout & (1 << 8) or cls.__module__ == "builtins":
        flags |= (1 << 8) | (1 << 1)
        if any(t in mro for t in _GC_TYPES):
            flags |= 1 << 14
    else:
        flags |= (1 << 9) | (1 << 14)
        if BaseException in mro:
            flags |= 1 << 3
        elif all(t is object or not _native.class_layout(t) & (1 << 8) for t in mro):
            flags |= (1 << 4) | (1 << 3) | (1 << 2)
        else:
            flags |= 1 << 4
    if not layout & (1 << 12) and cls not in _FINAL_TYPES:
        flags |= 1 << 10
    if layout & (1 << 11):
        flags |= 1 << 20
    for base, bit in _SUBCLASS_FLAGS:
        if base in mro:
            flags |= bit
    if any(t in mro for t in _SELF_MATCH):
        flags |= 1 << 22
    if any(t in mro for t in (list, tuple, range, memoryview)):
        flags |= 1 << 5
    if dict in mro:
        flags |= 1 << 6
    return flags


_native.class_dict_set(type, "__abstractmethods__",
                       property(_type_abstract_get, _type_abstract_set, _type_abstract_del))
_native.class_dict_set(type, "__type_params__", property(_type_params_get, _type_params_set))
_native.class_dict_set(type, "__flags__", property(_type_flags))
class _BuiltinDoc(int):
    # The `__doc__` or `__text_signature__` of a builtin, from the records of `docs.bin`: a key,
    # a text signature and a docstring. The first read inflates it, so startup never does. The
    # value selects the attribute: 0 and 1 read a native function's signature and doc, 2 a
    # getset's doc, 3 a builtin class's signature, and 4 its doc, which its dict then keeps.
    # Each piece of code here enters the startup image, so the class holds all of it.
    __slots__ = ()
    table = {}

    def __get__(self, obj, cls=None):
        kind = int(self)
        if kind == 3:
            obj = cls if obj is None else obj
            return self.lookup(obj.__name__, 0) if _native.class_layout(obj) & (1 << 8) else None
        if obj is not None and kind < 4:
            if kind == 2:
                if obj is _dict_descr:
                    return "dictionary for instance variables"
                if obj is _weakref_descr:
                    return "list of weak references to the object"
                return self.lookup(obj.__objclass__.__name__ + "." + obj.__name__, 1)
            owner = _native.native_owner(obj)
            if owner is None:
                return None
            return self.lookup(obj.__name__ if owner == "builtins"
                               else owner.__name__ + "." + obj.__name__, kind)
        for c in (type(obj) if cls is None else cls).__mro__:
            if _native.class_dict(c).get("__doc__") is self:
                doc = self.lookup(c.__name__, 1)
                if kind == 4:
                    _native.class_dict_set(c, "__doc__", doc)
                return doc
        return None

    @staticmethod
    def lookup(key, index):
        # Field `index` of the record `key`: 0 for the text signature, 1 for the docstring.
        table = _BuiltinDoc.table
        if not table:
            data = _native.zlib_inflate(_native.doc_data(), 15, None, 0, -1)[1].decode()
            fields = [None if f == "\x01" else f for f in data.split("\x00")]
            assert fields[-1] == ""
            assert len(fields) % 3 == 1
            for i in range(0, len(fields) - 1, 3):
                table[fields[i]] = (fields[i + 1], fields[i + 2])
        found = table.get(key)
        return None if found is None else found[index]


for _t in (_method_descriptor_type, _builtin_type):
    _native.class_dict_set(_t, "__text_signature__", _BuiltinDoc(0))
    _native.class_dict_set(_t, "__doc__", _BuiltinDoc(1))
_native.class_dict_set(type(int.real), "__doc__", _BuiltinDoc(2))


def _getset_qualname(d):
    return d.__objclass__.__qualname__ + "." + d.__name__

class _TypeTextSignature(_BuiltinDoc):
    # `type.__text_signature__` is a data descriptor, so a class's own attribute of that
    # name never answers for the class, as in CPython.
    __slots__ = ()

    def __set__(self, obj, value):
        raise AttributeError("attribute '__text_signature__' of 'type' objects is not writable")


_native.class_dict_set(type, "__text_signature__", _TypeTextSignature(3))
_t = _BuiltinDoc(4)
for _c in list(_B.__dict__.values()) + [type(None), type(NotImplemented), type(...)]:
    if (isinstance(_c, type) and _native.class_layout(_c) & (1 << 8)
            and _native.class_dict(_c).get("__doc__", 0) is None):
        _native.class_dict_set(_c, "__doc__", _t)


@_export
def breakpoint(*args, **kws):
    hook = getattr(sys, "breakpointhook", _MISSING)
    if hook is _MISSING:
        raise RuntimeError("lost sys.breakpointhook")
    return hook(*args, **kws)


class Quitter:
    def __init__(self, name, eof):
        self.name = name
        self.eof = eof

    def __repr__(self):
        return "Use %s() or %s to exit" % (self.name, self.eof)

    def __call__(self, code=None):
        try:
            sys.stdin.close()
        except:
            pass
        raise SystemExit(code)


class _Printer:
    def __init__(self, name, data):
        self.__name = name
        self.__data = data

    def __repr__(self):
        lines = self.__data.split("\n")
        if len(lines) <= 23:
            return self.__data
        return "Type %s() to see the full %s text" % (self.__name, self.__name)

    def __call__(self):
        print(self.__data)


class _Helper(object):
    """Define the builtin 'help'.

    This is a wrapper around pydoc.help that provides a helpful message
    when 'help' is typed at the Python interactive prompt.

    Calling help() at the Python prompt starts an interactive help session.
    Calling help(thing) prints help for the python object 'thing'.
    """

    def __repr__(self):
        return "Type help() for interactive help, or help(object) for help about object."

    def __call__(self, *args, **kwds):
        import pydoc
        return pydoc.help(*args, **kwds)


class _StdlibImporter:
    # Loads the packed standard modules of CPython 3.15 (`tools/gen_stdlib.py`) and the
    # library's stand-ins once `importlib` runs imports.

    @classmethod
    def find_spec(cls, fullname, path=None, target=None):
        package = _native.stdlib_kind(fullname)
        if package is None:
            return None
        # The origin names the file CPython would load, which `runpy` sets as `sys.argv[0]`.
        tail = "/__init__.py" if package else ".py"
        origin = "%s/lib/python3.15/%s%s" % (sys.prefix, fullname.replace(".", "/"), tail)
        return _import_boot[0].ModuleSpec(fullname, cls, origin=origin, is_package=package)

    @staticmethod
    def create_module(spec):
        return None

    @staticmethod
    def exec_module(module):
        exec(_native.stdlib_code(module.__spec__.name), module.__dict__)

    @staticmethod
    def get_code(fullname):
        return _native.stdlib_code(fullname)

    @staticmethod
    def get_source(fullname):
        return None

    @staticmethod
    def is_package(fullname):
        package = _native.stdlib_kind(fullname)
        if package is None:
            raise ImportError("No module named %r" % fullname, name=fullname)
        return package


class BuiltinImporter:
    _ORIGIN = "built-in"

    @classmethod
    def find_spec(cls, fullname, path=None, target=None):
        if fullname not in sys.builtin_module_names:
            return None
        try:
            from importlib.machinery import ModuleSpec
        except ImportError:
            return None
        return ModuleSpec(fullname, cls, origin=cls._ORIGIN)

    @staticmethod
    def create_module(spec):
        if spec.name not in sys.builtin_module_names:
            raise ImportError("%r is not a built-in module" % spec.name, name=spec.name)
        return __import__(spec.name)

    @staticmethod
    def exec_module(module):
        pass

    @classmethod
    def get_code(cls, fullname):
        return None

    @classmethod
    def get_source(cls, fullname):
        return None

    @classmethod
    def is_package(cls, fullname):
        return False


for _c in (Quitter, _Printer, _Helper):
    _c.__module__ = "_sitebuiltins"
    for _v in _c.__dict__.values():
        if type(_v) is _function_type:
            _v.__module__ = "_sitebuiltins"
BuiltinImporter.__module__ = "_frozen_importlib"
_B.exit = Quitter("exit", "Ctrl-D (i.e. EOF)")
_B.quit = Quitter("quit", "Ctrl-D (i.e. EOF)")
_B.copyright = _Printer("copyright", getattr(sys, "copyright", ""))
_B.credits = _Printer("credits", "Thanks to CWI, CNRI, BeOpen, Zope Corporation, the Python Software\n"
                      "Foundation, and a cast of thousands for supporting Python\n"
                      "development.  See www.python.org for more information.")
_B.license = _Printer("license", "See https://www.python.org/psf/license/")
_B.help = _Helper()
_B.__loader__ = BuiltinImporter
del Quitter

# The prelude's names that library modules read. Its dict stays out of a guest's reach, since
# natives call its helpers by name.
_native.ast_state = _ast_state
_native.builtin_doc = _BuiltinDoc
_native.index = _index
