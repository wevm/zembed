"""The accelerator names `asyncio` imports from `_asyncio`, served by its Python code.

This interpreter runs the futures, tasks and running-loop functions of `asyncio`'s own
modules, so `_asyncio` re-exports them under the accelerator's names. `asyncio.events`,
`asyncio.futures` and `asyncio.tasks` import from here at their ends, after they define their
Python versions, so each name resolves on first use through the module's `__getattr__`.
The classes are the Python classes, and each function wraps its Python function without
binding as a method, as a C builtin does. Both share one registry of tasks.
"""

import sys as _sys

_names = {
    "Future": ("asyncio.futures", "_PyFuture"),
    "future_add_to_awaited_by": ("asyncio.futures", "_py_future_add_to_awaited_by"),
    "future_discard_from_awaited_by": ("asyncio.futures", "_py_future_discard_from_awaited_by"),
    "Task": ("asyncio.tasks", "_PyTask"),
    "current_task": ("asyncio.tasks", "_py_current_task"),
    "all_tasks": ("asyncio.tasks", "_py_all_tasks"),
    "_register_task": ("asyncio.tasks", "_py_register_task"),
    "_register_eager_task": ("asyncio.tasks", "_py_register_eager_task"),
    "_unregister_task": ("asyncio.tasks", "_py_unregister_task"),
    "_unregister_eager_task": ("asyncio.tasks", "_py_unregister_eager_task"),
    "_enter_task": ("asyncio.tasks", "_py_enter_task"),
    "_leave_task": ("asyncio.tasks", "_py_leave_task"),
    "_swap_current_task": ("asyncio.tasks", "_py_swap_current_task"),
    "_get_running_loop": ("asyncio.events", "_py__get_running_loop"),
    "_set_running_loop": ("asyncio.events", "_py__set_running_loop"),
    "get_running_loop": ("asyncio.events", "_py_get_running_loop"),
    "get_event_loop": ("asyncio.events", "_py_get_event_loop"),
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


_Builtin.__module__ = "_asyncio"


def __getattr__(name):
    target = _names.get(name)
    module = None if target is None else _sys.modules.get(target[0])
    if module is None or not hasattr(module, target[1]):
        raise AttributeError("module '_asyncio' has no attribute '%s'" % name)
    value = getattr(module, target[1])
    if not isinstance(value, type):
        value = _Builtin(value, name)
    globals()[name] = value
    return value
