# The C API bridge's helpers (src/python/capi). C API functions that need the guest's
# semantics call these in nested runs, so an operation behaves as the same Python does.

import sys as _sys

_missing = object()


def call(f, args, kwargs):
    if kwargs is None:
        return f(*args)
    return f(*args, **kwargs)


# The __module__ of each C function, which CPython keeps in its m_module. The interpreter's
# own builtins have none, so reading theirs raises AttributeError as before.
_builtin_modules = {}


def _builtin_module_get(f):
    try:
        return _builtin_modules[f]
    except KeyError:
        raise AttributeError(
            "'builtin_function_or_method' object has no attribute '__module__'") from None


def _builtin_module_set(f, module):
    _builtin_modules[f] = module


def set_builtin_module(f, module):
    _builtin_modules[f] = module


import _native

_native.class_dict_set(type(len), "__module__", property(_builtin_module_get, _builtin_module_set))

# The tp_flags of each C type, which its `__flags__` reports, so a static type lacks
# Py_TPFLAGS_HEAPTYPE. Other classes keep the interpreter's flags.
_c_type_flags = {}
_type_flags = type.__dict__["__flags__"].fget


def _flags_get(cls):
    try:
        return _c_type_flags[cls]
    except KeyError:
        return _type_flags(cls)


def set_type_flags(cls, flags):
    _c_type_flags[cls] = flags


_native.class_dict_set(type, "__flags__", property(_flags_get))


# The sizes and offsets of each type's struct, which `type_sizes` (c/cython.c) reads.
def _type_size(field):
    return property(lambda cls: type_sizes(cls)[field])


for _field, _name in enumerate(("__basicsize__", "__itemsize__", "__dictoffset__",
                                "__weaklistoffset__")):
    _native.class_dict_set(type, _name, _type_size(_field))


# `types.CodeType(...)` with CPython 3.11's 18 arguments, which Cython calls for the code of
# each function it compiles. The code of an empty function with the same parameters, file,
# first line and names stands in, since the interpreter runs no other bytecode.
def _code_new(cls, argcount, posonlyargcount, kwonlyargcount, nlocals, stacksize, flags,
              codestring, constants, names, varnames, filename, name, qualname, firstlineno,
              linetable, exceptiontable, freevars=(), cellvars=()):
    params = list(varnames[:argcount])
    if posonlyargcount:
        params.insert(posonlyargcount, "/")
    at = argcount
    if flags & 0x04:
        params.append("*" + varnames[argcount + kwonlyargcount])
    elif kwonlyargcount:
        params.append("*")
    params.extend(varnames[at:at + kwonlyargcount])
    if flags & 0x08:
        params.append("**" + varnames[argcount + kwonlyargcount + bool(flags & 0x04)])
    module = compile("def f(%s): pass\n" % ", ".join(params), filename, "exec")
    code = [c for c in module.co_consts if isinstance(c, cls)][0]
    return code.replace(co_name=name, co_qualname=qualname, co_firstlineno=max(firstlineno, 1))


_native.class_dict_set(type(_code_new.__code__), "__new__", staticmethod(_code_new))
del _native, _field, _name


def make_class(name, base, ns, meta):
    if meta is None:
        return type(name, (base,), ns)
    return type.__new__(meta, name, (base,), ns)


mappingproxy = type(type.__dict__)
callable_iterator = type(iter(lambda: 0, 0))
wrapper_descriptor = type(object.__init__)
classmethod_descriptor = type(dict.__dict__["fromkeys"])
GenericAlias = type(list[int])


def spec(name):
    class ModuleSpec:
        pass

    s = ModuleSpec()
    s.name = name
    s.origin = None
    return s


def new_exception(name, base, ns):
    module, _, short = name.rpartition(".")
    ns = {} if ns is None else dict(ns)
    ns.setdefault("__module__", module or "builtins")
    bases = base if type(base) is tuple else (base,)
    return type(short, bases, ns)


def datetime_new(base, cls, args, kwargs):
    # The value comes from the datetime class itself, and its slots move through the class's
    # own descriptors, since a C subclass may name a member like a slot, as pandas' _year.
    made = base.__new__(base, *(args or ()), **(kwargs or {}))
    if cls is base or type(made) is not base:
        return made
    obj = object.__new__(cls)
    for klass in base.__mro__:
        names = klass.__dict__.get("__slots__", ())
        for name in (names,) if type(names) is str else names:
            d = klass.__dict__[name]
            try:
                d.__set__(obj, d.__get__(made, base))
            except AttributeError:
                pass
    return obj


def subclass_new(base, cls, args, kwargs):
    return base.__new__(cls, *(args or ()), **(kwargs or {}))


def warn(message, category):
    import warnings

    warnings.warn(message, category, stacklevel=2)


def print_exception(e):
    import traceback

    traceback.print_exception(e)


def unraisable(e, obj):
    print(f"Exception ignored in: {obj!r}", file=_sys.stderr)
    import traceback

    traceback.print_exception(e)


getattr = getattr
setattr = setattr
delattr = delattr
hasattr = hasattr
repr = repr
str = str
ascii = ascii
bytes = bytes
hash = hash
len = len
iter = iter
isinstance = isinstance
issubclass = issubclass
callable = callable
format = format
dir = dir
type = type
float = float
int = int
complex = complex
tuple = tuple
list = list
dict = dict


def register_doc(key, doc):
    # The builtin doc table answers `__doc__` for native functions, so a C callable's doc
    # goes there under its owner's name. The first lookup fills the table.
    d = type(len).__dict__["__doc__"]
    d.lookup("", 1)
    sig = None
    if doc.startswith(key.rpartition(".")[2] + "(") and "\n--\n\n" in doc:
        sig, _, doc = doc.partition("\n--\n\n")
        sig = sig[sig.index("("):]
    type(d).table[key] = (sig, doc)


def import_module(name):
    __import__(name)
    return _sys.modules[name]


def generic_getattr(o, name):
    return object.__getattribute__(o, name)


def generic_setattr(o, name, value):
    object.__setattr__(o, name, value)


def generic_delattr(o, name):
    object.__delattr__(o, name)


def truth(o):
    return True if o else False


def compare(a, b, op):
    if op == 0:
        return a < b
    if op == 1:
        return a <= b
    if op == 2:
        return a == b
    if op == 3:
        return a != b
    if op == 4:
        return a > b
    return a >= b


def getitem(o, k):
    return o[k]


def setitem(o, k, v):
    o[k] = v


def delitem(o, k):
    del o[k]


def seq_iter(o):
    # The sequence protocol's iterator, which reads o[0], o[1] and on until IndexError or
    # StopIteration without calling __iter__, since a type's tp_iter may return it.
    i = 0
    while True:
        try:
            v = o[i]
        except (IndexError, StopIteration):
            return
        yield v
        i += 1


def contains(o, v):
    return v in o


def next_or_missing(it):
    return next(it, _missing)


missing = _missing


def length_hint(o, default):
    try:
        return len(o)
    except TypeError:
        pass
    hint = getattr(type(o), "__length_hint__", None)
    if hint is None:
        return default
    n = hint(o)
    return default if n is NotImplemented else n


def index(o):
    if isinstance(o, int):
        return o
    method = getattr(type(o), "__index__", None)
    if method is None:
        raise TypeError(f"'{type(o).__name__}' object cannot be interpreted as an integer")
    return method(o)


def add(a, b):
    return a + b


def sub(a, b):
    return a - b


def mul(a, b):
    return a * b


def matmul(a, b):
    return a @ b


def truediv(a, b):
    return a / b


def floordiv(a, b):
    return a // b


def mod(a, b):
    return a % b


def divmod_(a, b):
    return divmod(a, b)


def pow_(a, b, c):
    return pow(a, b) if c is None else pow(a, b, c)


def lshift(a, b):
    return a << b


def rshift(a, b):
    return a >> b


def and_(a, b):
    return a & b


def or_(a, b):
    return a | b


def xor(a, b):
    return a ^ b


def iadd(a, b):
    a += b
    return a


def isub(a, b):
    a -= b
    return a


def imul(a, b):
    a *= b
    return a


def itruediv(a, b):
    a /= b
    return a


def ifloordiv(a, b):
    a //= b
    return a


def imod(a, b):
    a %= b
    return a


def ilshift(a, b):
    a <<= b
    return a


def irshift(a, b):
    a >>= b
    return a


def iand(a, b):
    a &= b
    return a


def ior(a, b):
    a |= b
    return a


def ixor(a, b):
    a ^= b
    return a


def imatmul(a, b):
    a @= b
    return a


def ipow(a, b, c):
    if c is None:
        a **= b
        return a
    return pow(a, b, c)


def is_number(o):
    t = type(o)
    return hasattr(t, "__index__") or hasattr(t, "__float__") or hasattr(t, "__int__")


def as_double(o):
    t = type(o)
    method = getattr(t, "__float__", None)
    if method is not None:
        r = method(o)
        if type(r) is not float:
            if not isinstance(r, float):
                raise TypeError(f"{t.__name__}.__float__ returned non-float (type {type(r).__name__})")
            r = float(r)
        return r
    method = getattr(t, "__index__", None)
    if method is not None:
        return float(method(o))
    raise TypeError(f"must be real number, not {t.__name__}")


def is_index(o):
    return hasattr(type(o), "__index__")


def to_base(o, base):
    n = index(o)
    return {2: bin, 8: oct, 10: str, 16: hex}[base](n)


def is_sequence(o):
    t = type(o)
    return hasattr(t, "__getitem__") and not issubclass(t, dict)


def is_mapping(o):
    return hasattr(type(o), "__getitem__")


def neg(a):
    return -a


def pos(a):
    return +a


def abs_(a):
    return abs(a)


def invert(a):
    return ~a


def concat(a, b):
    return a + b


def repeat(a, n):
    return a * n


def sequence_tuple(o):
    return tuple(o)


def sequence_list(o):
    return list(o)


def dict_update(d, other):
    d.update(other)


def dict_merge(d, other, override):
    if override:
        d.update(other)
        return
    for k in other.keys():
        if k not in d:
            d[k] = other[k]


def dict_items(d):
    return list(d.items())


def dict_keys(d):
    return list(d.keys())


def dict_values(d):
    return list(d.values())


def setdefault(d, k, v):
    return d.setdefault(k, v)


def list_append(l, v):
    l.append(v)


def list_insert(l, i, v):
    l.insert(i, v)


def list_extend(l, it):
    l.extend(it)


def list_clear(l):
    l.clear()


def get_slice(o, lo, hi):
    return o[lo:hi]


def set_slice(o, lo, hi, v):
    if v is None:
        del o[lo:hi]
    else:
        o[lo:hi] = v


def dict_get(d, k):
    return dict.get(d, k, _missing) if isinstance(d, dict) else _dict_get(d, k)


def _dict_get(d, k):
    try:
        return d[k]
    except KeyError:
        return _missing


def dict_clear(d):
    d.clear()


def seq_index(o, v):
    return o.index(v)


def seq_count(o, v):
    return o.count(v)


def slice_unpack(s):
    m = _sys.maxsize

    def clamp(x):
        return -m - 1 if x < -m - 1 else m if x > m else x

    step = 1 if s.step is None else index(s.step)
    if step == 0:
        raise ValueError("slice step cannot be zero")
    step = max(step, -m)
    start = (m if step < 0 else 0) if s.start is None else clamp(index(s.start))
    stop = (-m - 1 if step < 0 else m) if s.stop is None else clamp(index(s.stop))
    return (start, stop, min(step, m))


def list_sort(l):
    l.sort()


def list_reverse(l):
    l.reverse()


def slice_(start, stop, step):
    return slice(start, stop, step)


def encode(s, encoding, errors):
    return s.encode(encoding or "utf-8", errors or "strict")


def decode(b, encoding, errors):
    return b.decode(encoding or "utf-8", errors or "strict")


def format_str(fmt, args):
    return fmt % args


def str_replace(s, old, new, count):
    return s.replace(old, new, count)


def str_exact(o):
    if not isinstance(o, str):
        raise TypeError(f"Can't convert '{type(o).__name__}' object to str implicitly")
    return str(o)


def tailmatch(s, sub, start, end, forward):
    if forward:
        return s.endswith(sub, start, end)
    return s.startswith(sub, start, end)


def char_test(c, name):
    return getattr(c, name)()


def str_join(sep, seq):
    return sep.join(seq)


def str_split(s, sep, maxsplit):
    return s.split(sep, maxsplit)


def builtins():
    import builtins as b

    return b.__dict__


def sys_get(name):
    return _sys.__dict__.get(name)
