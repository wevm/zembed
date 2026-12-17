"""The Python half of the builtins. The machine runs this module once at init. Natives call
its underscore helpers for the slow paths of the data model, and `_export` installs the
public names in the builtins module."""


def _export(f):
    setattr(_B, f.__name__, f)
    return f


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
    d = _native.class_dict(cls)
    for k in list(d):
        v = d[k]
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
    return type(o).__name__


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


def _call_dunder(f, obj, *args):
    # Class attributes found by `_lookup` bind as an instance attribute would.
    t = type(f)
    if t is _function_type or t is _method_descriptor_type:
        return f(obj, *args)
    if t is staticmethod:
        return f.__func__(*args)
    if t is classmethod:
        return f.__func__(type(obj), *args)
    get = _lookup(t, "__get__", _MISSING)
    if get is not _MISSING:
        return get(f, obj, type(obj))(*args)
    return f(*args)


def _binary(a, b, op, inplace):
    name, rname, iname, sym = _BIN[op]
    ta = type(a)
    tb = type(b)
    if inplace:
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
        r = _call_dunder(fb, b, a)
        if r is not NotImplemented:
            return r
        fb = _MISSING
    if fa is not _MISSING and fa is not None:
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
    raise TypeError("unsupported operand type(s) for %s: '%s' and '%s'" % (sym, ta.__name__, tb.__name__))


_CMP = (
    ("__lt__", "__gt__", "<"),
    ("__le__", "__ge__", "<="),
    ("__eq__", "__eq__", "=="),
    ("__ne__", "__ne__", "!="),
    ("__gt__", "__lt__", ">"),
    ("__ge__", "__le__", ">="),
)


def _compare(a, b, op):
    name, rname, sym = _CMP[op]
    ta = type(a)
    tb = type(b)
    checked = False
    if ta is not tb and issubclass(tb, ta):
        f = _lookup(tb, rname, _MISSING)
        if f is not _MISSING and f is not None:
            checked = True
            r = _call_dunder(f, b, a)
            if r is not NotImplemented:
                return r
    f = _lookup(ta, name, _MISSING)
    if f is not _MISSING and f is not None:
        r = _call_dunder(f, a, b)
        if r is not NotImplemented:
            return r
    if not checked:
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
        r = _call_dunder(f, v)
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
    r = _str_of(x)
    if cls is str:
        return r if type(r) is str else str.__new__(str, r)
    return str.__new__(cls, r)


def _hash(v):
    f = _lookup(type(v), "__hash__", _MISSING)
    if f is None or f is _MISSING:
        raise TypeError("unhashable type: '%s'" % _tname(v))
    r = _call_dunder(f, v)
    if not isinstance(r, int):
        raise TypeError("__hash__ method should return an integer")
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


def _iter(v):
    t = type(v)
    f = _lookup(t, "__iter__", _MISSING)
    if f is None:
        raise TypeError("'%s' object is not iterable" % t.__name__)
    if f is _MISSING:
        g = _lookup(t, "__getitem__", _MISSING)
        if g is _MISSING or g is None:
            raise TypeError("'%s' object is not iterable" % t.__name__)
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
        raise TypeError("argument of type '%s' is not a container or iterable" % t.__name__)
    for x in c:
        if x is item or x == item:
            return True
    return False


def _contains_slow(c, item):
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
    out = []
    for x in (a, b):
        if x is None:
            x = type(None)
        if type(x) is _UnionType:
            items = x.__args__
        elif isinstance(x, type) or type(x) is _GenericAlias:
            items = (x,)
        else:
            return NotImplemented
        for i in items:
            if i not in out:
                out.append(i)
    if len(out) == 1:
        return out[0]
    return _UnionType(tuple(out))




def _class_getitem(cls, args):
    return _GenericAlias(cls, args)


# Generators.

def _g():
    yield


def _gen_close(g):
    state = _native.gen_state(g)
    if state == 0 or state == 3:
        _native.gen_close(g)
        return None
    if state == 2:
        raise ValueError("generator already executing")
    try:
        g.throw(GeneratorExit)
    except GeneratorExit:
        return None
    except StopIteration as e:
        return e.value
    raise RuntimeError("generator ignored GeneratorExit")


def _gen_throw_value(g, typ, val):
    if isinstance(val, BaseException):
        exc = val
    elif val is None:
        exc = typ()
    elif isinstance(val, tuple):
        exc = typ(*val)
    else:
        exc = typ(val)
    return g.throw(exc)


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
        raise TypeError("argument after ** must be a mapping, not %s" % _tname(other))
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
    if _key_in(s, key, h) is _MISSING:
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
    if isinstance(v, list):
        return "[" + ", ".join([repr(x) for x in v]) + "]"
    if isinstance(v, tuple):
        if len(v) == 1:
            return "(" + repr(v[0]) + ",)"
        return "(" + ", ".join([repr(x) for x in v]) + ")"
    if isinstance(v, dict):
        return "{" + ", ".join([repr(k) + ": " + repr(v[k]) for k in v]) + "}"
    if isinstance(v, (set, frozenset)):
        name = _tname(v)
        if not v:
            return name + "()"
        body = "{" + ", ".join([repr(x) for x in v]) + "}"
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
    items = list(l)
    if reverse:
        items.reverse()
    keys = items if key is None else [key(x) for x in items]
    order = _merge_sort(keys, list(range(len(items))))
    out = [items[i] for i in order]
    if reverse:
        out.reverse()
    _native.list_set_items(l, out)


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


def _index_getitem(o, k):
    base = _seq_base(o)
    if base is dict:
        return _dict_getitem_slow(o, k)
    return base.__getitem__(o, _index_key(o, base, k))


def _index_setitem(o, k, v):
    base = _seq_base(o)
    if base is dict:
        return _setitem_slow(o, k, v)
    base.__setitem__(o, _index_key(o, base, k), v)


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
    raise OverflowError("Python int too large to convert to C ssize_t")


def _range_iter(r):
    raise OverflowError("Python int too large to convert to C ssize_t")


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

def _import(name, globals=None, fromlist=None, level=0):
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


def _import_star(ns, module):
    names = getattr(module, "__all__", None)
    if names is None:
        names = [k for k in module.__dict__ if not k.startswith("_")]
    for n in names:
        if not isinstance(n, str):
            raise TypeError("Item in %s.__all__ must be str, not %s" % (module.__name__, _tname(n)))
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


def _complex_new(cls, re, im, has_re, has_im):
    if has_re and isinstance(re, str):
        if has_im:
            raise TypeError("complex() can't take second arg if first is a string")
        r = complex(re)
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
    raise TypeError("unsupported operand type(s) for divmod(): '%s' and '%s'" % (ta.__name__, tb.__name__))


def _pow2(base, exp):
    return _binary(base, exp, 7, False)


def _pow3(base, exp, mod):
    f = _lookup(type(base), "__pow__", _MISSING)
    if f is not _MISSING:
        r = _call_dunder(f, base, exp, mod)
        if r is not NotImplemented:
            return r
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
        if maxsplit < 0 or maxsplit >= len(parts) - 1:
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


def _norm_codec(name):
    n = name.lower().replace("_", "-")
    if n in ("utf8", "utf-8", "u8", "utf", "cp65001"):
        return "utf-8"
    if n in ("ascii", "us-ascii", "646"):
        return "ascii"
    if n in ("latin-1", "latin1", "iso-8859-1", "iso8859-1", "l1", "8859", "cp819"):
        return "latin-1"
    if n in ("utf-16", "utf16"):
        return "utf-16"
    if n in ("utf-16-le", "utf-16le"):
        return "utf-16-le"
    if n in ("utf-16-be", "utf-16be"):
        return "utf-16-be"
    if n in ("utf-32", "utf32"):
        return "utf-32"
    return n


def _encode(s, encoding, errors):
    codec = _norm_codec(encoding)
    if errors is None:
        errors = "strict"
    out = bytearray()
    limit = {"ascii": 0x80, "latin-1": 0x100}.get(codec)
    i = 0
    n = len(s)
    while i < n:
        c = s[i]
        o = ord(c)
        if codec == "utf-8":
            if 0xD800 <= o < 0xE000:
                if errors == "surrogateescape" and 0xDC80 <= o < 0xDD00:
                    out.append(o - 0xDC00)
                elif errors == "surrogatepass":
                    out += bytes([0xE0 | (o >> 12), 0x80 | ((o >> 6) & 0x3F), 0x80 | (o & 0x3F)])
                else:
                    _encode_fail(codec, s, i, errors, "surrogates not allowed", out)
            else:
                out += _native.encode(c, "utf-8")
        elif codec in ("utf-16", "utf-16-le", "utf-16-be", "utf-32"):
            return _encode_wide(s, codec)
        elif limit is not None:
            if o < limit:
                out.append(o)
            elif errors == "surrogateescape" and 0xDC80 <= o < 0xDD00:
                out.append(o - 0xDC00)
            else:
                _encode_fail(codec, s, i, errors, "ordinal not in range(%d)" % limit, out)
        else:
            raise LookupError("unknown encoding: " + encoding)
        i += 1
    return bytes(out)


def _encode_wide(s, codec):
    out = bytearray()
    big = codec.endswith("-be")
    if codec == "utf-16":
        out += b"\xff\xfe"
    if codec == "utf-32":
        out += b"\xff\xfe\x00\x00"
        for c in s:
            out += ord(c).to_bytes(4, "little")
        return bytes(out)
    for c in s:
        o = ord(c)
        if o >= 0x10000:
            o -= 0x10000
            units = (0xD800 | (o >> 10), 0xDC00 | (o & 0x3FF))
        else:
            units = (o,)
        for u in units:
            out += u.to_bytes(2, "big" if big else "little")
    return bytes(out)


def _encode_fail(codec, s, i, errors, reason, out):
    if errors == "strict":
        raise UnicodeEncodeError(codec, s, i, i + 1, reason)
    if errors == "ignore":
        return
    if errors == "replace":
        out.append(63)
        return
    if errors == "backslashreplace":
        o = ord(s[i])
        if o < 0x100:
            out += ("\\x%02x" % o).encode()
        elif o < 0x10000:
            out += ("\\u%04x" % o).encode()
        else:
            out += ("\\U%08x" % o).encode()
        return
    if errors == "xmlcharrefreplace":
        out += ("&#%d;" % ord(s[i])).encode()
        return
    raise LookupError("unknown error handler name '%s'" % errors)


def _decode(b, encoding, errors):
    codec = _norm_codec(encoding)
    if errors is None:
        errors = "strict"
    b = bytes(b)
    if codec in ("utf-16", "utf-16-le", "utf-16-be", "utf-32"):
        return _decode_wide(b, codec)
    if codec not in ("utf-8", "ascii", "latin-1"):
        raise LookupError("unknown encoding: " + encoding)
    if errors == "strict":
        return _native.decode(b, codec)
    out = []
    i = 0
    n = len(b)
    while i < n:
        o = b[i]
        if o < 0x80 or codec == "latin-1":
            out.append(chr(o))
            i += 1
            continue
        if codec == "utf-8":
            size = 2 if 0xC2 <= o < 0xE0 else 3 if 0xE0 <= o < 0xF0 else 4 if 0xF0 <= o < 0xF5 else 0
            if size and i + size <= n:
                try:
                    out.append(_native.decode(b[i:i + size], "utf-8"))
                    i += size
                    continue
                except UnicodeDecodeError:
                    pass
        if errors == "ignore":
            pass
        elif errors == "replace":
            out.append("\ufffd")
        elif errors == "surrogateescape":
            out.append(chr(0xDC00 + o))
        elif errors == "backslashreplace":
            out.append("\\x%02x" % o)
        else:
            raise LookupError("unknown error handler name '%s'" % errors)
        i += 1
    return "".join(out)


def _decode_wide(b, codec):
    if codec == "utf-32":
        if b[:4] == b"\xff\xfe\x00\x00":
            b = b[4:]
        return "".join(chr(int.from_bytes(b[i:i + 4], "little")) for i in range(0, len(b), 4))
    order = "little"
    if codec == "utf-16-be":
        order = "big"
    elif codec == "utf-16":
        if b[:2] == b"\xff\xfe":
            b = b[2:]
        elif b[:2] == b"\xfe\xff":
            b = b[2:]
            order = "big"
    out = []
    i = 0
    while i + 1 < len(b):
        u = int.from_bytes(b[i:i + 2], order)
        i += 2
        if 0xD800 <= u < 0xDC00 and i + 1 < len(b):
            v = int.from_bytes(b[i:i + 2], order)
            if 0xDC00 <= v < 0xE000:
                i += 2
                u = 0x10000 + ((u - 0xD800) << 10) + (v - 0xDC00)
        out.append(chr(u))
    return "".join(out)


def _encode_error(codec, s, start, end, reason):
    raise UnicodeEncodeError(codec, s, start, end, reason)


def _decode_error(codec, b, start, end, reason):
    raise UnicodeDecodeError(codec, bytes(b), start, end, reason)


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
    f = _lookup(t, "__index__", _MISSING)
    if f is not _MISSING:
        n = _index(x)
        if n < 0:
            raise ValueError("negative count")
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
    if isinstance(sep, bytes):
        sep = sep.decode()
    if len(sep) != 1:
        raise ValueError("sep must be length 1.")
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


def _pct_int(v, conv):
    if conv in "xXo":
        if _lookup(type(v), "__index__", _MISSING) is _MISSING:
            raise TypeError("%%%s format: an integer is required, not %s" % (conv, _tname(v)))
        return _index(v)
    if isinstance(v, int):
        return int(v)
    if isinstance(v, float):
        return int(v)
    f = _lookup(type(v), "__int__", _MISSING)
    if f is _MISSING:
        f = _lookup(type(v), "__index__", _MISSING)
    if f is _MISSING or isinstance(v, (str, bytes)):
        raise TypeError("%%%s format: a real number is required, not %s" % (conv, _tname(v)))
    return int(v)


def _pct_float(v, conv):
    if isinstance(v, float):
        return v
    if isinstance(v, (str, bytes, bytearray)) or (_lookup(type(v), "__float__", _MISSING) is _MISSING and _lookup(type(v), "__index__", _MISSING) is _MISSING):
        raise TypeError("must be real number, not %s" % _tname(v))
    return float(v)


def _percent(fmt, args, is_bytes):
    if is_bytes:
        fmt = bytes(fmt).decode("latin-1")
    mapping = None
    if type(args) is tuple or isinstance(args, tuple):
        items = args
    else:
        items = (args,)
        if not isinstance(args, (str, bytes, bytearray)) and _lookup(type(args), "__getitem__", _MISSING) is not _MISSING:
            mapping = args
    out = []
    n = len(fmt)
    i = 0
    ai = 0
    used_mapping = False
    while i < n:
        j = fmt.find("%", i)
        if j < 0:
            out.append(fmt[i:])
            break
        if j > i:
            out.append(fmt[i:j])
        i = j + 1
        if i >= n:
            raise ValueError("incomplete format")
        key = None
        if fmt[i] == "(":
            depth = 1
            k = i + 1
            while k < n and depth:
                if fmt[k] == "(":
                    depth += 1
                elif fmt[k] == ")":
                    depth -= 1
                k += 1
            if depth:
                raise ValueError("incomplete format key")
            key = fmt[i + 1:k - 1]
            i = k
            if mapping is None:
                raise TypeError("format requires a mapping")
            used_mapping = True
        flags = ""
        while i < n and fmt[i] in "-+ #0":
            flags += fmt[i]
            i += 1
        width = None
        if i < n and fmt[i] == "*":
            if ai >= len(items):
                raise TypeError("not enough arguments for format string")
            width = items[ai]
            ai += 1
            if not isinstance(width, int):
                raise TypeError("* wants int")
            if width < 0:
                flags += "-"
                width = -width
            i += 1
        else:
            k = i
            while i < n and fmt[i].isdigit():
                i += 1
            if i > k:
                width = int(fmt[k:i])
        prec = None
        if i < n and fmt[i] == ".":
            i += 1
            if i < n and fmt[i] == "*":
                if ai >= len(items):
                    raise TypeError("not enough arguments for format string")
                prec = items[ai]
                ai += 1
                if not isinstance(prec, int):
                    raise TypeError("* wants int")
                i += 1
            else:
                k = i
                while i < n and fmt[i].isdigit():
                    i += 1
                prec = int(fmt[k:i]) if i > k else 0
        while i < n and fmt[i] in "hlL":
            i += 1
        if i >= n:
            raise ValueError("incomplete format")
        conv = fmt[i]
        i += 1
        if conv == "%":
            out.append("%")
            continue
        if key is not None:
            v = mapping[key.encode("latin-1") if is_bytes else key]
        else:
            if ai >= len(items):
                raise TypeError("not enough arguments for format string")
            v = items[ai]
            ai += 1
        out.append(_pct_one(v, conv, flags, width, prec, is_bytes, j))
    if ai < len(items) and mapping is None:
        raise TypeError("not all arguments converted during %s formatting" % ("bytes" if is_bytes else "string"))
    s = "".join(out)
    if is_bytes:
        return s.encode("latin-1")
    return s


def _pct_one(v, conv, flags, width, prec, is_bytes, at):
    left = "-" in flags
    if conv in "sra" or (is_bytes and conv == "b"):
        if conv == "r" or conv == "a":
            s = ascii(v) if (conv == "a" or is_bytes) else repr(v)
        elif is_bytes:
            if isinstance(v, (bytes, bytearray)):
                s = bytes(v).decode("latin-1")
            elif _lookup(type(v), "__bytes__", _MISSING) is not _MISSING:
                s = bytes(v).decode("latin-1")
            else:
                raise TypeError("%%b requires a bytes-like object, or an object that implements __bytes__, not '%s'" % _tname(v))
        else:
            s = str(v)
        if prec is not None:
            s = s[:prec]
    elif conv in "diu":
        s = _pct_num(_pct_int(v, conv), "d", flags, prec)
    elif conv in "xXo":
        s = _pct_num(_pct_int(v, conv), conv, flags, prec)
    elif conv in "eEfFgG":
        x = _pct_float(v, conv)
        spec = ""
        if "+" in flags:
            spec += "+"
        elif " " in flags:
            spec += " "
        if "#" in flags:
            spec += "#"
        spec += "." + str(6 if prec is None else prec) + conv
        s = format(x, spec)
    elif conv == "c":
        if is_bytes:
            if isinstance(v, int):
                if not 0 <= v < 256:
                    raise OverflowError("%c arg not in range(256)")
                s = chr(v)
            elif isinstance(v, (bytes, bytearray)) and len(v) == 1:
                s = chr(v[0])
            else:
                raise TypeError("%c requires an integer in range(256) or a single byte, not " + _tname(v))
        elif isinstance(v, str):
            if len(v) != 1:
                raise TypeError("%%c requires an int or a unicode character, not a string of length %d" % len(v))
            s = v
        elif isinstance(v, int):
            if not 0 <= v <= 0x10FFFF:
                raise OverflowError("%c arg not in range(0x110000)")
            s = chr(v)
        else:
            raise TypeError("%%c requires an int or a unicode character, not %s" % _tname(v))
    else:
        raise ValueError("unsupported format character '%s' (0x%x) at index %d" % (conv, ord(conv), at + 1 + 0))
    if width is not None and len(s) < width:
        pad = width - len(s)
        if left:
            s = s + " " * pad
        elif "0" in flags and conv not in "srac":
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
    # Neumaier's compensated sum, as CPython's sum() adds floats.
    c = 0.0
    while True:
        if type(x) is float or type(x) is int:
            x = float(x)
            t = f + x
            if abs(f) >= abs(x):
                c += (f - t) + x
            else:
                c += (x - t) + f
            f = t
        else:
            if c and c - c == 0.0:
                f += c
            result = f + x
            for y in it:
                result = result + y
            return result
        x = next(it, _MISSING)
        if x is _MISSING:
            break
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
    d = self.__dict__
    if 2 <= len(args) <= 5:
        d["errno"] = args[0]
        d["strerror"] = args[1]
        if len(args) >= 3:
            d["filename"] = args[2]
        if len(args) >= 5:
            d["filename2"] = args[4]


def _oserror_str(self):
    d = self.__dict__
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
    BaseException.__init__(self, *args)
    if len(args) == 5:
        self.encoding, self.object, self.start, self.end, self.reason = args


def _uee_str(self):
    if len(self.args) != 5:
        return BaseException.__str__(self)
    s = self.object
    if self.end == self.start + 1:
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
    if len(self.args) != 5:
        return BaseException.__str__(self)
    if self.end == self.start + 1:
        return "'%s' codec can't decode byte 0x%02x in position %d: %s" % (self.encoding, self.object[self.start], self.start, self.reason)
    return "'%s' codec can't decode bytes in position %d-%d: %s" % (self.encoding, self.start, self.end - 1, self.reason)


def _syntax_init(self, *args):
    BaseException.__init__(self, *args)
    self.msg = args[0] if args else None
    if len(args) == 2 and isinstance(args[1], tuple):
        d = args[1]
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
    def get(self):
        return self.__dict__.get(name)
    return property(get, lambda self, v: self.__dict__.__setitem__(name, v))




def _str_format(self, *args, **kwargs):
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
# characters, which have no case and are neither letters, digits nor spaces.
def _b2s(b):
    return "".join([chr(c) if c < 128 else chr(0xE000 + c) for c in b])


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


def _bytes_method(name):
    def method(self, *args, **kwargs):
        cls = bytearray if isinstance(self, bytearray) else bytes
        s = _b2s(self)
        args = tuple([_bytes_arg(a) for a in args])
        for k in kwargs:
            kwargs[k] = _bytes_arg(kwargs[k])
        return _bytes_back(getattr(s, name)(*args, **kwargs), cls)
    method.__name__ = name
    return method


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
    if isinstance(s, (bytes, bytearray)):
        s = s.decode()
    out = []
    i = 0
    n = len(s)
    while i < n:
        if s[i].isspace():
            i += 1
            continue
        if i + 1 >= n or s[i + 1].isspace():
            raise ValueError("non-hexadecimal number found in fromhex() arg at position %d" % (i + 1 if i + 1 < n else i))
        try:
            out.append(int(s[i:i + 2], 16))
        except ValueError:
            raise ValueError("non-hexadecimal number found in fromhex() arg at position %d" % i) from None
        i += 2
    return cls(bytes(out))


def _sys_exit(code=None):
    raise SystemExit(code)


def _sys_intern(s):
    if type(s) is not str:
        raise TypeError("intern() argument must be str, not %s" % _tname(s))
    return s


def _sys_getrecursionlimit():
    return 1000


def _sys_setrecursionlimit(n):
    if not isinstance(n, int):
        raise TypeError("'%s' object cannot be interpreted as an integer" % _tname(n))
    if n < 1:
        raise ValueError("recursion limit must be greater or equal than 1")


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


class _UnionType:
    def __init__(self, args):
        self.__args__ = args

    def __repr__(self):
        return " | ".join("None" if a is type(None) else (a.__name__ if isinstance(a, type) else repr(a))
                          for a in self.__args__)

    def __or__(self, other):
        return _union(self, other)

    def __ror__(self, other):
        return _union(other, self)

    def __eq__(self, other):
        return type(other) is _UnionType and set(self.__args__) == set(other.__args__)

    def __hash__(self):
        return hash(frozenset(self.__args__))


_UnionType.__module__ = "types"


_UnionType.__name__ = _UnionType.__qualname__ = "UnionType"


class _GenericAlias:
    def __init__(self, origin, args):
        self.__origin__ = origin
        self.__args__ = args if isinstance(args, tuple) else (args,)

    def __repr__(self):
        def r(a):
            if a is Ellipsis:
                return "..."
            if isinstance(a, type):
                if a.__module__ == "builtins":
                    return a.__qualname__
                return a.__module__ + "." + a.__qualname__
            return repr(a)
        return "%s[%s]" % (r(self.__origin__), ", ".join(r(a) for a in self.__args__))

    def __call__(self, *a, **k):
        return self.__origin__(*a, **k)

    def __eq__(self, other):
        return type(other) is _GenericAlias and self.__origin__ == other.__origin__ and self.__args__ == other.__args__

    def __hash__(self):
        return hash((self.__origin__, self.__args__))

    def __or__(self, other):
        return _union(self, other)

    def __mro_entries__(self, bases):
        return (self.__origin__,)

    def __getattr__(self, name):
        if name.startswith("__"):
            raise AttributeError(name)
        return getattr(self.__origin__, name)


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
_native.class_dict_set(_coroutine_type, "close", _gen_close)
_co.close()
del _co


_INDEX_NAMES = {list: "list", tuple: "tuple", bytearray: "bytearray", range: "range"}


_SELF_MATCH = (bool, bytearray, bytes, dict, float, frozenset, int, list, set, str, tuple)


# Builtin functions and classes written in Python.

@_export
def ascii(o):
    r = repr(o)
    out = []
    for c in r:
        o2 = ord(c)
        if o2 < 0x80:
            out.append(c)
        elif o2 < 0x100:
            out.append("\\x%02x" % o2)
        elif o2 < 0x10000:
            out.append("\\u%04x" % o2)
        else:
            out.append("\\U%08x" % o2)
    return "".join(out)


@_export
def sorted(iterable, /, *, key=None, reverse=False):
    l = list(iterable)
    l.sort(key=key, reverse=reverse)
    return l


@_export
def max(*args, key=None, default=_MISSING):
    return _minmax("max", args, key, default, _gt)


@_export
def min(*args, key=None, default=_MISSING):
    return _minmax("min", args, key, default, _lt)


@_export
def sum(iterable, /, start=0):
    if isinstance(start, str):
        raise TypeError("sum() can't sum strings [use ''.join(seq) instead]")
    if isinstance(start, bytes):
        raise TypeError("sum() can't sum bytes [use b''.join(seq) instead]")
    if isinstance(start, bytearray):
        raise TypeError("sum() can't sum bytearray [use b''.join(seq) instead]")
    result = start
    it = iter(iterable)
    for x in it:
        if type(result) is float and (type(x) is float or type(x) is int):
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
        raise TypeError("vars() without arguments is not supported here")
    if len(args) > 1:
        raise TypeError("vars expected at most 1 argument, got %d" % len(args))
    try:
        return args[0].__dict__
    except AttributeError:
        raise TypeError("vars() argument must have __dict__ attribute") from None


@_export
def dir(*args):
    if not args:
        raise TypeError("dir() without arguments is not supported here")
    o = args[0]
    f = _lookup(type(o), "__dir__", _MISSING)
    if f is not _MISSING:
        return sorted(_call_dunder(f, o))
    return sorted(_dir_names(o))


_native.class_dict_set(object, "__dir__", _object_dir)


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


@_export
class enumerate:
    def __init__(self, iterable, start=0):
        self._it = iter(iterable)
        self._n = start

    def __iter__(self):
        return self

    def __next__(self):
        v = next(self._it)
        n = self._n
        self._n = n + 1
        return (n, v)

    def __reduce__(self):
        return (enumerate, (self._it, self._n))


@_export
class zip:
    def __init__(self, *iterables, strict=False):
        self._its = [iter(i) for i in iterables]
        self._strict = strict

    def __iter__(self):
        return self

    def __next__(self):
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
                        raise ValueError("zip() argument %d is shorter than argument%s%s" % (i + 1, "s 1-" if i > 1 else " ", i)) from None
                    for j in range(1, len(its)):
                        try:
                            next(its[j])
                        except StopIteration:
                            continue
                        raise ValueError("zip() argument %d is longer than argument%s%s" % (j + 1, "s 1-" if j > 1 else " ", j)) from None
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

    def __iter__(self):
        return self

    def __next__(self):
        if len(self._its) == 1:
            return self._f(next(self._its[0]))
        args = [next(it) for it in self._its]
        return self._f(*args)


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
            raise StopIteration
        self._i = i - 1
        return self._seq[i]

    def __length_hint__(self):
        return self._i + 1 if self._i >= 0 else 0


_native.class_dict_set(BaseException, "__repr__", _exc_repr)
_native.class_dict_set(BaseException, "add_note", _exc_add_note)


_ERRNO_CLASS = {2: FileNotFoundError, 17: FileExistsError, 21: IsADirectoryError, 20: NotADirectoryError,
                13: PermissionError, 1: PermissionError, 110: TimeoutError}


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
        exceptions = tuple(exceptions)
        if not exceptions:
            raise ValueError("second argument (exceptions) must be a non-empty sequence")
        for e in exceptions:
            if not isinstance(e, BaseException):
                raise ValueError("Item %d of second argument (exceptions) is not an exception" % exceptions.index(e))
        if cls is BaseExceptionGroup and all(isinstance(e, Exception) for e in exceptions):
            cls = ExceptionGroup
        self = BaseException.__new__(cls, message, exceptions)
        self._message = message
        self._exceptions = exceptions
        return self

    def __init__(self, *args):
        pass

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
_B.ExceptionGroup = ExceptionGroup


# Standard streams.

class _TextIO:
    def __init__(self, fd, name):
        self._fd = fd
        self.name = name
        self.encoding = "utf-8"
        self.errors = "strict"
        self.closed = False

    def write(self, s):
        if not isinstance(s, str):
            raise TypeError("write() argument must be str, not " + _tname(s))
        return _native.write(self._fd, s)

    def writelines(self, lines):
        for line in lines:
            self.write(line)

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
        return _native.read_stdin(False)

    def readline(self, n=-1):
        return _native.read_stdin(True)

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

    @property
    def buffer(self):
        return _BinaryOut(self._fd)


class _BinaryOut:
    def __init__(self, fd):
        self._fd = fd

    def write(self, b):
        return _native.write(self._fd, bytes(b))

    def flush(self):
        pass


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
_native.class_dict_set(slice, "__repr__", _slice_repr)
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
        if isinstance(self, _Namespace) and isinstance(other, _Namespace):
            return self.__dict__ == other.__dict__
        return NotImplemented

    def __repr__(self):
        items = ["%s=%r" % (k, v) for k, v in self.__dict__.items()]
        return "namespace(%s)" % ", ".join(items)


_Namespace.__name__ = _Namespace.__qualname__ = "SimpleNamespace"
_Namespace.__module__ = "types"


sys.version_info = _VersionInfo((3, 14, 7, "final", 0))
sys.version = "3.14.7 (main) [Zembed]"
sys.hexversion = 0x030E07F0
sys.implementation = _Namespace(name="cpython", cache_tag="cpython-314", version=sys.version_info, _multiarch="x86_64-linux-gnu")
sys.byteorder = "little"
sys.maxsize = 9223372036854775807
sys.maxunicode = 1114111
sys.platform = "linux"
sys.executable = ""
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
    data = list(b)
    if isinstance(i, slice):
        if isinstance(v, int):
            raise TypeError("can assign only bytes, buffers, or iterables of ints in range(0, 256)")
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
    data = list(b)
    try:
        data.remove(v)
    except ValueError:
        raise ValueError("value not found in bytearray") from None
    _native.bytearray_set(b, bytes(data))


def _ba_reverse(b):
    _native.bytearray_set(b, bytes(b)[::-1])


def _ba_copy(b):
    return bytearray(b)


def _ba_iadd(b, other):
    b.extend(_bytes_items(other) if not isinstance(other, (bytes, bytearray)) else other)
    return b


def _ba_mul(b, n):
    return bytearray(bytes(b) * n)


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

_ERRNO_TEXT = {2: "No such file or directory", 12: "Cannot allocate memory", 13: "Permission denied",
               17: "File exists", 20: "Not a directory", 21: "Is a directory", 22: "Invalid argument",
               28: "No space left on device", 39: "Directory not empty"}
_cwd = [_native.getcwd()]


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
    if f is _MISSING:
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
                out.pop()
            continue
        out.append(part)
    return "/" + "/".join(out)


class _File:
    def __init__(self, path, mode, binary, encoding, errors, newline):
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
                    data = b""
                else:
                    data = _fs(_native.file_read(self._full), path)
            else:
                _fs(_native.file_write(self._full, b"", False), path)
                data = b""
        self._data = data if binary else self._decode(data)
        self._pos = 0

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

    def fileno(self):
        raise _io_unsupported("fileno")

    def read(self, size=-1):
        self._check_read()
        if size is None or size < 0:
            r = self._data[self._pos:]
        else:
            r = self._data[self._pos:self._pos + size]
        self._pos += len(r)
        return r

    def readline(self, size=-1):
        self._check_read()
        nl = b"\n" if self._binary else "\n"
        i = self._data.find(nl, self._pos)
        end = len(self._data) if i < 0 else i + 1
        if size is not None and size >= 0:
            end = min(end, self._pos + size)
        r = self._data[self._pos:end]
        self._pos = end
        return r

    def readlines(self, hint=-1):
        out = []
        total = 0
        while True:
            line = self.readline()
            if not line:
                return out
            out.append(line)
            total += len(line)
            if 0 < hint <= total:
                return out

    def __iter__(self):
        self._check()
        return self

    def __next__(self):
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
        if self._append:
            self._pos = len(self._data)
        if self._pos == len(self._data):
            _fs(_native.file_write(self._full, self._encode(s), True), self.name)
            self._data += s
            self._pos += len(s)
            return len(s)
        d = self._data
        if self._pos > len(d):
            d = d + ((b"\0" if self._binary else "\0") * (self._pos - len(d)))
        self._data = d[:self._pos] + s + d[self._pos + len(s):]
        self._pos += len(s)
        self._rewrite()
        return len(s)

    def _encode(self, s):
        return s if self._binary else s.encode(self._encoding, self._errors)

    def _rewrite(self):
        _fs(_native.file_write(self._full, self._encode(self._data), False), self.name)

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
        self._data = self._data[:size]
        self._rewrite()
        return size

    def flush(self):
        self._check()

    def close(self):
        if not self._closed:
            self._closed = True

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
    if isinstance(file, int):
        raise OSError(9, "Bad file descriptor")
    path = _fspath(file)
    return _File(path, mode.replace("t", ""), binary, encoding, errors, newline)


_B.open = open
_native.fs = _fs
_native.abspath = _abspath
_native.fspath = _fspath
_native.cwd = _cwd


if _native.tool():
    class _Tool:
        def __init__(self, path):
            self._path = path

        def __getattr__(self, name):
            return _Tool(self._path + "." + name if self._path else name)

        def __call__(self, value=None):
            return _native.tool(self._path, value)

    _B.tools = _Tool("")
