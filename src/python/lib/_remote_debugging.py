"""The record types of CPython's `_remote_debugging` module, for a runtime with one process.

`asyncio.tools` builds its task trees from these struct sequences, which hold plain data. The
runtime runs no other process, so `RemoteUnwinder` raises PermissionError, as a denied
`process_vm_readv` does.
"""

import errno as _errno


def _record(name, fields):
    def __new__(cls, seq):
        values = tuple(seq)
        if len(values) != len(fields):
            raise TypeError("_remote_debugging.%s() takes a %d-sequence (%d-sequence given)"
                            % (name, len(fields), len(values)))
        return tuple.__new__(cls, values)

    def __repr__(self):
        shown = ", ".join("%s=%r" % (f, v) for f, v in zip(fields, self))
        return "_remote_debugging.%s(%s)" % (name, shown)

    def __reduce__(self):
        return (type(self), (tuple(self),))

    ns = {f: property(lambda self, i=i: tuple.__getitem__(self, i)) for i, f in enumerate(fields)}
    ns.update(__new__=__new__, __repr__=__repr__, __reduce__=__reduce__,
              __module__="_remote_debugging", __match_args__=fields, n_fields=len(fields),
              n_sequence_fields=len(fields), n_unnamed_fields=0)
    return type(name, (tuple,), ns)


LocationInfo = _record("LocationInfo", ("lineno", "end_lineno", "col_offset", "end_col_offset"))
FrameInfo = _record("FrameInfo", ("filename", "location", "funcname", "opcode"))
CoroInfo = _record("CoroInfo", ("call_stack", "task_name"))
TaskInfo = _record("TaskInfo", ("task_id", "task_name", "coroutine_stack", "awaited_by"))
AwaitedInfo = _record("AwaitedInfo", ("thread_id", "awaited_by"))
ThreadInfo = _record("ThreadInfo", ("thread_id", "status", "frame_info"))
InterpreterInfo = _record("InterpreterInfo", ("interpreter_id", "threads"))

PROCESS_VM_READV_SUPPORTED = 0
THREAD_STATUS_HAS_GIL = 1
THREAD_STATUS_ON_CPU = 2
THREAD_STATUS_UNKNOWN = 4
THREAD_STATUS_GIL_REQUESTED = 8
THREAD_STATUS_HAS_EXCEPTION = 16
THREAD_STATUS_MAIN_THREAD = 32


class RemoteUnwinder:
    """RemoteUnwinder(pid): Inspect stack of a remote Python process."""

    def __init__(self, pid, *args, **kwargs):
        raise PermissionError(_errno.EPERM, "the runtime cannot inspect process %d" % pid)

