"""The accelerator names `pickle` imports from `_pickle`, served by its Python classes.

This interpreter runs `pickle`'s own `_Pickler` and `_Unpickler`, so `_pickle` re-exports
them under the accelerator's names. `pickle` imports `PickleBuffer` from here before it
defines its classes, so the other names resolve on first use through the module's
`__getattr__`, by which time `pickle` defines them."""

import sys as _sys

_names = {
    "PickleError": "PickleError",
    "PicklingError": "PicklingError",
    "UnpicklingError": "UnpicklingError",
    "Pickler": "_Pickler",
    "Unpickler": "_Unpickler",
    "dump": "_dump",
    "dumps": "_dumps",
    "load": "_load",
    "loads": "_loads",
}


class _Builtin:
    """A function that a class body stores without binding, as a C builtin."""

    __slots__ = ("_function", "__name__")

    def __init__(self, function, name):
        self._function = function
        self.__name__ = name

    def __call__(self, /, *args, **kwargs):
        return self._function(*args, **kwargs)

    def __repr__(self):
        return "<built-in function %s>" % self.__name__

    def __reduce__(self):
        return self.__name__


_Builtin.__module__ = "_pickle"


def __getattr__(name):
    p = _sys.modules.get("pickle")
    target = _names.get(name)
    if target is None or p is None or not hasattr(p, target):
        raise AttributeError("module '_pickle' has no attribute '%s'" % name)
    value = getattr(p, target)
    if name in ("dump", "dumps", "load", "loads"):
        value = _Builtin(value, name)
    globals()[name] = value
    return value


class PickleBuffer:
    """A wrapper of a buffer that protocol 5 pickles out of band, as CPython's."""

    __slots__ = ("_view", "__weakref__")

    def __init__(self, buffer, /):
        self._view = memoryview(buffer)

    def _check(self):
        if self._view is None:
            raise ValueError("operation forbidden on released PickleBuffer object")
        return self._view

    def raw(self):
        """A one-dimensional unsigned byte view of the whole buffer."""
        view = self._check()
        if not view.contiguous:
            raise BufferError("cannot extract raw buffer from non-contiguous buffer")
        return view.cast("B") if view.format != "B" or view.ndim != 1 else memoryview(view)

    def release(self):
        if self._view is not None:
            self._view.release()
            self._view = None

    def __buffer__(self, flags, /):
        return memoryview(self._check())

    def __release_buffer__(self, view, /):
        pass

    def __reduce_ex__(self, protocol):
        raise TypeError("cannot pickle 'pickle.PickleBuffer' object")


PickleBuffer.__module__ = "pickle"
