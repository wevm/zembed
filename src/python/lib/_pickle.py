"""The accelerator names `pickle` imports from `_pickle`, served by its Python classes.

This interpreter runs `pickle`'s own `_Pickler` and `_Unpickler`, so `_pickle` re-exports
them under the accelerator's names. `pickle` imports `_pickle` while it loads: before its
classes exist this module raises ImportError, which `pickle` already handles."""

import pickle as _p

if not hasattr(_p, "_Unpickler"):
    raise ImportError("_pickle is unavailable until pickle defines its classes")

PickleError = _p.PickleError
PicklingError = _p.PicklingError
UnpicklingError = _p.UnpicklingError
Pickler = _p._Pickler
Unpickler = _p._Unpickler
dump = _p._dump
dumps = _p._dumps
load = _p._load
loads = _p._loads
