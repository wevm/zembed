"""The `_thread` module for a machine that runs one thread, as CPython's C module.

Locks keep CPython's state and errors. A blocking acquire of a held lock can never succeed,
since no other thread runs to release it, so it waits out its timeout at once and returns
False, or raises RuntimeError with no timeout instead of hanging. A new thread runs its
function to completion when it starts."""

import _native

error = RuntimeError
TIMEOUT_MAX = 9223372036.0
_main_ident = 1
_next_ident = [1]
_current = [1]
_running = [0]


class LockType:
    def __init__(self):
        self._locked = False

    def acquire(self, blocking=True, timeout=-1):
        if not blocking and timeout != -1:
            raise ValueError("can't specify a timeout for a non-blocking call")
        if timeout < 0 and timeout != -1:
            raise ValueError("timeout value must be a non-negative number")
        if not self._locked:
            self._locked = True
            return True
        if blocking and timeout == -1:
            raise RuntimeError("deadlock: acquiring a held lock in a single-threaded sandbox")
        return False

    acquire_lock = acquire

    def release(self):
        if not self._locked:
            raise RuntimeError("release unlocked lock")
        self._locked = False

    release_lock = release

    def locked(self):
        return self._locked

    locked_lock = locked

    def _at_fork_reinit(self):
        self._locked = False

    def __enter__(self):
        return self.acquire()

    def __exit__(self, *exc):
        self.release()

    def __repr__(self):
        return "<%s %s object at %#x>" % ("locked" if self._locked else "unlocked",
                                          type(self).__qualname__, id(self))


LockType.__name__ = LockType.__qualname__ = "lock"
LockType.__module__ = "_thread"
lock = LockType


def allocate_lock():
    return LockType()


allocate = allocate_lock


class RLock:
    def __init__(self):
        self._owner = None
        self._count = 0

    def acquire(self, blocking=True, timeout=-1):
        me = get_ident()
        if self._owner == me:
            self._count += 1
            return True
        if self._owner is None:
            self._owner = me
            self._count = 1
            return True
        if blocking and timeout == -1:
            raise RuntimeError("deadlock: acquiring a held lock in a single-threaded sandbox")
        return False

    def release(self):
        if self._owner != get_ident():
            raise RuntimeError("cannot release un-acquired lock")
        self._count -= 1
        if self._count == 0:
            self._owner = None

    def locked(self):
        return self._owner is not None

    def _is_owned(self):
        return self._owner == get_ident()

    def _release_save(self):
        state = (self._count, self._owner)
        self._count = 0
        self._owner = None
        return state

    def _acquire_restore(self, state):
        self._count, self._owner = state

    def _recursion_count(self):
        return self._count if self._owner == get_ident() else 0

    def _at_fork_reinit(self):
        self._owner = None
        self._count = 0

    __enter__ = acquire

    def __exit__(self, *exc):
        self.release()

    def __repr__(self):
        return "<%s %s.%s object owner=%r count=%d at %#x>" % (
            "locked" if self._owner is not None else "unlocked", type(self).__module__,
            type(self).__qualname__, self._owner, self._count, id(self))


RLock.__module__ = "_thread"


def get_ident():
    return _current[0]


def get_native_id():
    return _current[0]


def _get_main_thread_ident():
    return _main_ident


def _is_main_interpreter():
    return True


def daemon_threads_allowed():
    return True


def set_name(name):
    pass


def stack_size(size=0):
    if size != 0 and size < 32768:
        raise ValueError("size not valid: %d bytes" % size)
    return 0


def _count():
    return _running[0]


def _count_threads():
    return _running[0]


class _ThreadHandle:
    def __init__(self, ident=None):
        self.ident = ident
        self._done = ident is None

    def is_done(self):
        return self._done

    def _set_done(self):
        self._done = True

    def join(self, timeout=None):
        pass

    def set_done(self):
        self._done = True


def _make_thread_handle(ident):
    h = _ThreadHandle(ident)
    h._done = False
    return h


def _shutdown():
    pass


def _run(function, args, kwargs, handle):
    _next_ident[0] += 1
    ident = _next_ident[0]
    if handle is not None:
        handle.ident = ident
    saved = _current[0]
    _current[0] = ident
    _running[0] += 1
    try:
        function(*args, **kwargs)
    except SystemExit:
        pass
    except BaseException as e:
        _excepthook(_ExceptHookArgs((type(e), e, e.__traceback__, None)))
    finally:
        _running[0] -= 1
        _current[0] = saved
        if handle is not None:
            handle._done = True
    return ident


def start_new_thread(function, args, kwargs=None):
    if not isinstance(args, tuple):
        raise TypeError("2nd arg must be a tuple")
    if kwargs is not None and not isinstance(kwargs, dict):
        raise TypeError("optional 3rd arg must be a dictionary")
    return _run(function, args, kwargs or {}, None)


start_new = start_new_thread


def start_joinable_thread(function, handle=None, daemon=True):
    if handle is None:
        handle = _ThreadHandle(None)
    handle._done = False
    _run(function, (), {}, handle)
    return handle


class _ExceptHookArgs(tuple):
    exc_type = property(lambda self: self[0])
    exc_value = property(lambda self: self[1])
    exc_traceback = property(lambda self: self[2])
    thread = property(lambda self: self[3])


def _excepthook(args):
    import sys
    if args.exc_type is SystemExit:
        return
    sys.stderr.write("Exception in thread:\n")
    if args.exc_value is not None:
        sys.stderr.write("%s: %s\n" % (args.exc_type.__name__, args.exc_value))


def interrupt_main(signum=2):
    raise KeyboardInterrupt


def exit():
    raise SystemExit


exit_thread = exit


class _local:
    pass
