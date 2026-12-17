"""The collector's interface, as CPython's `gc` module. The machine collects when its
heap fills, so `collect` runs a collection and the switches only record their state."""
import _native
import sys as _sys

_enabled = [True]
garbage = []
callbacks = []


def collect(generation=2):
    _native.gc_collect()
    weak = _sys.modules.get("_weakref")
    if weak is not None:
        weak._process()
    return 0


def enable():
    _enabled[0] = True


def disable():
    _enabled[0] = False


def isenabled():
    return _enabled[0]


def get_threshold():
    return (2000, 10, 0)


def set_threshold(*args):
    pass


def get_count():
    return (0, 0, 0)


def is_tracked(obj):
    return not isinstance(obj, (int, float, str, bytes, bool, type(None)))


def freeze():
    pass


def unfreeze():
    pass


def get_freeze_count():
    return 0


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
