"""Functions to run when the program ends, as CPython's `atexit` module."""

_callbacks = []


def register(func, *args, **kwargs):
    if not callable(func):
        raise TypeError("the first argument must be callable")
    _callbacks.append((func, args, kwargs))
    return func


def unregister(func, /):
    _callbacks[:] = [c for c in _callbacks if c[0] != func]


def _ncallbacks():
    return len(_callbacks)


def _clear():
    del _callbacks[:]


def _run_exitfuncs():
    import sys
    while _callbacks:
        func, args, kwargs = _callbacks.pop()
        try:
            func(*args, **kwargs)
        except BaseException as e:
            if isinstance(e, SystemExit):
                continue
            hook = getattr(sys, "unraisablehook", None)
            sys.stderr.write("Exception ignored in atexit callback %r:\n" % (func,))
            import traceback
            traceback.print_exception(type(e), e, e.__traceback__, file=sys.stderr)
