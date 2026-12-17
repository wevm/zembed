"""Weak references, as CPython's `_weakref` module, over the machine's weak cells.

A weak cell holds its referent without keeping it alive, and a collection clears it once
nothing else reaches the referent. The machine has no reference counts, so a referent dies at
the next collection after its last use, and callbacks run when `gc.collect` returns."""

import _native

_cell = _native.weak_new
_get = _native.weak_get
_installed = []
# Live references with a callback or a referent that `getweakrefs` reports, by referent id:
# a list of [weak cell of the referent, weak cell of the reference, callback].
_registry = {}


def _immortal(ob):
    t = type(ob)
    if t in (int, float, bool, type(None), str, tuple, bytes) and t is not ob:
        return True
    return not _native.weakrefable(t)


class ReferenceType:
    __slots__ = ("_wr_cell", "_wr_hash", "__callback__")

    def __new__(cls, ob, callback=None, /, *args, **kwargs):
        if _immortal(ob):
            raise TypeError("cannot create weak reference to '%s' object" % type(ob).__name__)
        if callback is None and cls is ReferenceType:
            for entry in _registry.get(id(ob), ()):
                r = _get(entry[1])
                if r is not None and type(r) is ReferenceType and r.__callback__ is None and _get(entry[0]) is ob:
                    return r
        self = object.__new__(cls)
        self._wr_cell = _cell(ob)
        self._wr_hash = None
        self.__callback__ = callback
        _registry.setdefault(id(ob), []).append([self._wr_cell, _cell(self), callback])
        return self

    def __init__(self, ob, callback=None, /, *args, **kwargs):
        pass

    def __call__(self):
        return _get(self._wr_cell)

    def __hash__(self):
        if self._wr_hash is None:
            ob = _get(self._wr_cell)
            if ob is None:
                raise TypeError("weak object has gone away")
            self._wr_hash = hash(ob)
        return self._wr_hash

    def __eq__(self, other):
        if not isinstance(other, ReferenceType):
            return NotImplemented
        a = self()
        b = other()
        if a is None or b is None:
            return self is other
        return a == b

    def __ne__(self, other):
        r = self.__eq__(other)
        return r if r is NotImplemented else not r

    def __repr__(self):
        ob = self()
        if ob is None:
            return "<weakref at %#x; dead>" % id(self)
        name = getattr(ob, "__name__", None)
        if isinstance(name, str):
            return "<weakref at %#x; to '%s' at %#x (%s)>" % (id(self), type(ob).__qualname__, id(ob), name)
        return "<weakref at %#x; to '%s' at %#x>" % (id(self), type(ob).__qualname__, id(ob))

    def __class_getitem__(cls, item):
        import types
        return types.GenericAlias(cls, item)


ReferenceType.__name__ = ReferenceType.__qualname__ = "ReferenceType"
ReferenceType.__module__ = "weakref"
ref = ReferenceType


def _target(proxy):
    ob = _get(object.__getattribute__(proxy, "_wr_cell"))
    if ob is None:
        raise ReferenceError("weakly-referenced object no longer exists")
    return ob


class ProxyType:
    __slots__ = ("_wr_cell", "__callback__", "__weakref__")

    def __getattribute__(self, name):
        return getattr(_target(self), name)

    def __setattr__(self, name, value):
        setattr(_target(self), name, value)

    def __delattr__(self, name):
        delattr(_target(self), name)

    def __repr__(self):
        ob = _get(object.__getattribute__(self, "_wr_cell"))
        return "<weakproxy at %#x; to '%s' at %#x>" % (id(self), type(ob).__name__, id(ob))

    def __str__(self):
        return str(_target(self))

    def __bool__(self):
        return bool(_target(self))

    def __hash__(self):
        raise TypeError("unhashable type: 'weakref.ProxyType'")

    def __len__(self):
        return len(_target(self))

    def __iter__(self):
        return iter(_target(self))

    def __next__(self):
        return next(_target(self))

    def __contains__(self, item):
        return item in _target(self)

    def __getitem__(self, key):
        return _target(self)[key]

    def __setitem__(self, key, value):
        _target(self)[key] = value

    def __delitem__(self, key):
        del _target(self)[key]

    def __bytes__(self):
        return bytes(_target(self))

    def __index__(self):
        return _target(self).__index__()

    def __reversed__(self):
        return reversed(_target(self))


def _binary(name, op):
    def forward(self, other):
        if isinstance(other, (ProxyType, CallableProxyType)):
            other = _target(other)
        return op(_target(self), other)
    forward.__name__ = name
    return forward


def _install():
    import operator
    for name in ("add", "sub", "mul", "matmul", "truediv", "floordiv", "mod", "pow", "lshift",
                 "rshift", "and", "or", "xor", "lt", "le", "eq", "ne", "gt", "ge"):
        op = getattr(operator, name if name not in ("and", "or") else name + "_")
        setattr(ProxyType, "__%s__" % name, _binary(name, op))
        if name not in ("lt", "le", "eq", "ne", "gt", "ge"):
            setattr(ProxyType, "__r%s__" % name, _binary("r" + name, lambda a, b, op=op: op(b, a)))
            setattr(ProxyType, "__i%s__" % name, _binary("i" + name, getattr(operator, "i" + (name if name not in ("and", "or") else name + "_"))))
    for name, op in (("neg", operator.neg), ("pos", operator.pos), ("abs", abs), ("invert", operator.invert),
                     ("int", int), ("float", float)):
        setattr(ProxyType, "__%s__" % name, lambda self, op=op: op(_target(self)))


class CallableProxyType(ProxyType):
    __slots__ = ()

    def __call__(self, *args, **kwargs):
        return _target(self)(*args, **kwargs)


ProxyType.__module__ = CallableProxyType.__module__ = "weakref"


def proxy(ob, callback=None, /):
    if not _installed:
        _installed.append(True)
        _install()
    if _immortal(ob):
        raise TypeError("cannot create weak reference to '%s' object" % type(ob).__name__)
    cls = CallableProxyType if callable(ob) else ProxyType
    p = object.__new__(cls)
    object.__setattr__(p, "_wr_cell", _cell(ob))
    object.__setattr__(p, "__callback__", callback)
    _registry.setdefault(id(ob), []).append([object.__getattribute__(p, "_wr_cell"), _cell(p), callback])
    return p


def _live(ob):
    out = []
    for entry in _registry.get(id(ob), ()):
        r = _get(entry[1])
        if r is not None and _get(entry[0]) is ob:
            out.append(r)
    return out


def getweakrefcount(ob, /):
    return len(_live(ob))


def getweakrefs(ob, /):
    return _live(ob)


def _remove_dead_weakref(d, key, /):
    r = d.get(key)
    if r is not None and r() is None:
        del d[key]


def _process():
    """Run the callbacks of references whose referents died, newest reference first."""
    ready = []
    for key in list(_registry):
        entries = _registry[key]
        keep = []
        for entry in entries:
            if _get(entry[0]) is not None:
                if _get(entry[1]) is not None:
                    keep.append(entry)
                continue
            r = _get(entry[1])
            if r is not None and entry[2] is not None:
                ready.append((r, entry[2]))
        if keep:
            _registry[key] = keep
        else:
            del _registry[key]
    for r, callback in reversed(ready):
        try:
            callback(r)
        except Exception as e:
            import sys
            sys.unraisablehook(type("UnraisableHookArgs", (), {
                "exc_type": type(e), "exc_value": e, "exc_traceback": e.__traceback__,
                "err_msg": "Exception ignored while calling weakref callback %r" % (callback,),
                "object": callback})()) if hasattr(sys, "unraisablehook") else None
