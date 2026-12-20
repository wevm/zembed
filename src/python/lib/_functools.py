"""The accelerator names `functools` imports from `_functools`, served by its Python code.

This interpreter runs `functools`'s own `partial`, `reduce`, `cmp_to_key` and LRU cache
wrapper, so `_functools` re-exports them under the accelerator's names. `functools` imports
each name after it defines it, so the names resolve on first use through the module's
`__getattr__`. The functions stay unbound when a class stores them, as C builtins do."""

import _native
import sys as _sys

_names = ("cmp_to_key", "partial", "Placeholder", "_PlaceholderType", "_lru_cache_wrapper",
          "reduce")


def __getattr__(name):
    f = _sys.modules.get("functools")
    if name not in _names or f is None or not hasattr(f, name):
        raise AttributeError("module '_functools' has no attribute '%s'" % name)
    value = getattr(f, name)
    if name == "cmp_to_key" or name == "reduce":
        _native.unbound(value)
    globals()[name] = value
    return value
