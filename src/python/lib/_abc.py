"""The machinery behind `abc`, as CPython's C module `_abc`.

Each abstract class keeps its registry and its positive and negative caches in an `_abc_data`
object under `_abc_impl`. The sets hold weak references, which compare and hash as their
referents do, so a class that dies leaves only a dead reference behind. Unlike `_py_abc`,
the module imports neither `_weakrefset` nor `types`, so `abc` loads without them, as
CPython's does."""

from _weakref import ref as _ref

_counter = [0]


class _abc_data:
    """Internal state held by ABC machinery."""

    __slots__ = ("_abc_registry", "_abc_cache", "_abc_negative_cache",
                 "_abc_negative_cache_version")

    def __init__(self):
        self._abc_registry = set()
        self._abc_cache = set()
        self._abc_negative_cache = set()
        self._abc_negative_cache_version = _counter[0]


_abc_data.__module__ = "_abc"


def get_cache_token():
    """Returns the current ABC cache token."""
    return _counter[0]


def _get_impl(cls):
    impl = getattr(cls, "_abc_impl")
    if type(impl) is not _abc_data:
        raise TypeError("_abc_impl is set to a wrong type")
    return impl


def _abc_init(cls):
    """Internal ABC helper for class set-up. Should be never used outside abc module."""
    abstracts = {name for name, value in cls.__dict__.items()
                 if getattr(value, "__isabstractmethod__", False)}
    for base in cls.__bases__:
        for name in getattr(base, "__abstractmethods__", ()):
            value = getattr(cls, name, None)
            if getattr(value, "__isabstractmethod__", False):
                abstracts.add(name)
    cls.__abstractmethods__ = frozenset(abstracts)
    cls._abc_impl = _abc_data()


def _abc_register(cls, subclass):
    """Internal ABC helper for subclasss registration. Should be never used outside abc
    module."""
    if not isinstance(subclass, type):
        raise TypeError("Can only register classes")
    if issubclass(subclass, cls):
        return subclass
    if issubclass(cls, subclass):
        raise RuntimeError("Refusing to create an inheritance cycle")
    _get_impl(cls)._abc_registry.add(_ref(subclass))
    _counter[0] += 1
    return subclass


def _abc_instancecheck(cls, instance):
    """Internal ABC helper for instance checks. Should be never used outside abc module."""
    impl = _get_impl(cls)
    try:
        subclass = instance.__class__
    except AttributeError:
        # An instance without `__class__` checks by its type, as `isinstance` does.
        subclass = type(instance)
    if _ref(subclass) in impl._abc_cache:
        return True
    subtype = type(instance)
    if subtype is subclass:
        if (impl._abc_negative_cache_version == _counter[0]
                and _ref(subclass) in impl._abc_negative_cache):
            return False
        return cls.__subclasscheck__(subclass)
    return any(cls.__subclasscheck__(c) for c in (subclass, subtype))


def _abc_subclasscheck(cls, subclass):
    """Internal ABC helper for subclasss checks. Should be never used outside abc module."""
    if not isinstance(subclass, type):
        raise TypeError("issubclass() arg 1 must be a class")
    impl = _get_impl(cls)
    key = _ref(subclass)
    if key in impl._abc_cache:
        return True
    if impl._abc_negative_cache_version < _counter[0]:
        impl._abc_negative_cache = set()
        impl._abc_negative_cache_version = _counter[0]
    elif key in impl._abc_negative_cache:
        return False
    ok = cls.__subclasshook__(subclass)
    if ok is not NotImplemented:
        if ok is not True and ok is not False:
            raise AssertionError(
                "__subclasshook__ must return either False, True, or NotImplemented")
        (impl._abc_cache if ok else impl._abc_negative_cache).add(key)
        return ok
    if cls in getattr(subclass, "__mro__", ()):
        impl._abc_cache.add(key)
        return True
    for entry in list(impl._abc_registry):
        rcls = entry()
        if rcls is not None and issubclass(subclass, rcls):
            impl._abc_cache.add(key)
            return True
    for scls in cls.__subclasses__():
        if issubclass(subclass, scls):
            impl._abc_cache.add(key)
            return True
    impl._abc_negative_cache.add(key)
    return False


def _live(refs):
    return {r for r in refs if r() is not None}


def _get_dump(cls):
    """Internal ABC helper for cache and registry debugging."""
    impl = _get_impl(cls)
    return (_live(impl._abc_registry), _live(impl._abc_cache),
            _live(impl._abc_negative_cache), impl._abc_negative_cache_version)


def _reset_registry(cls):
    """Internal ABC helper to reset registry of a given class."""
    _get_impl(cls)._abc_registry.clear()


def _reset_caches(cls):
    """Internal ABC helper to reset both caches of a given class."""
    impl = _get_impl(cls)
    impl._abc_cache.clear()
    impl._abc_negative_cache.clear()
