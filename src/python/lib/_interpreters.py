"""Interpreter primitives, as CPython's `_interpreters` module, for a sandbox with one interpreter.

The machine runs only its main interpreter, so the introspection functions report it alone,
and `create` raises InterpreterError: a second interpreter needs an isolated realm with its
own modules, which the machine does not offer. Running code in the main interpreter through
this module raises InterpreterError, as CPython's does with `restrict`, where CPython runs it
without `restrict`. `is_shareable` applies CPython's rules.
"""

WHENCE_UNKNOWN = 0
WHENCE_RUNTIME = 1
WHENCE_LEGACY_CAPI = 2
WHENCE_CAPI = 3
WHENCE_XI = 4
WHENCE_STDLIB = 5


class InterpreterError(Exception):
    """A cross-interpreter operation failed"""


class InterpreterNotFoundError(InterpreterError):
    """An interpreter was not found"""


class NotShareableError(ValueError):
    pass


for _cls in (InterpreterError, InterpreterNotFoundError, NotShareableError):
    _cls.__module__ = "concurrent.interpreters"
del _cls

_shareable = (type(None), bool, int, float, str, bytes, tuple, memoryview)


def _check(id):
    if not isinstance(id, int):
        raise TypeError("interpreter ID must be an int, got %s" % type(id).__name__)
    if id < 0:
        raise ValueError("interpreter ID must be a non-negative int, got %d" % id)
    if id != 0:
        raise InterpreterNotFoundError("unrecognized interpreter ID %d" % id)


def _refuse(what, id):
    _check(id)
    raise InterpreterError("cannot %s for unrecognized interpreter %d" % (what, id))


def is_shareable(obj):
    return type(obj) in _shareable


def get_current():
    return (0, WHENCE_RUNTIME)


def get_main():
    return (0, WHENCE_RUNTIME)


def list_all(*, require_ready=False):
    return [(0, WHENCE_RUNTIME)]


def whence(id):
    _check(id)
    return WHENCE_RUNTIME


def is_running(id, *, restrict=False):
    _check(id)
    return True


def create(config="isolated", *, reqrefs=False):
    raise InterpreterError("interpreter creation failed: the sandbox runs one interpreter")


def destroy(id, *, restrict=False):
    _check(id)
    raise InterpreterError("cannot destroy the current interpreter")


def incref(id, *, implieslink=False, restrict=False):
    _check(id)


def decref(id, *, restrict=False):
    _check(id)


def exec(id, code, shared={}, *, restrict=False):
    _refuse("exec code", id)


def call(id, callable, args=None, kwargs=None, *, preserve_exc=False, restrict=False):
    _refuse("call", id)


def run_string(id, script, shared={}, *, restrict=False):
    _refuse("run string", id)


def run_func(id, func, shared={}, *, restrict=False):
    _refuse("run func", id)


def set___main___attrs(id, updates, *, restrict=False):
    _refuse("update __main__", id)
