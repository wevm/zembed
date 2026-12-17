"""The warnings entry points `importlib` imports at startup.

`warnings` imports its other names from `_py_warnings`, since this module lacks them. A warning
raised while `warnings` itself loads goes to `_py_warnings`, or nowhere if that is loading too.
"""
import sys


def _target():
    for name in ("warnings", "_py_warnings"):
        m = sys.modules.get(name)
        if m is not None and hasattr(m, "warn_explicit") and hasattr(m, "filters"):
            return m
    if "warnings" in sys.modules:
        return None
    import warnings
    return warnings


def warn(message, category=None, stacklevel=1, source=None, *, skip_file_prefixes=()):
    w = _target()
    if w is not None:
        w.warn(message, category, stacklevel + 1, source, skip_file_prefixes=skip_file_prefixes)


def warn_explicit(message, category, filename, lineno, module=None, registry=None,
                  module_globals=None, source=None):
    w = _target()
    if w is not None:
        w.warn_explicit(message, category, filename, lineno, module, registry, module_globals,
                        source)
