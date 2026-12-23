"""The `_thread` module, as CPython's C module, over green threads.

Each thread keeps its own frame chain, and `_native.thread_switch` swaps the running chain
between instructions. A thread runs until it blocks: on a lock, a join, a sleep, or a read
that has no data yet. The scheduler then runs the next thread that can continue, in turn.
When no thread can continue, the earliest timeout expires at once on the sandbox's clock
(`time` adds the waited seconds), and with no timeout left the waiting thread raises
RuntimeError instead of hanging.
"""

import _contextvars
import _native

error = RuntimeError
TIMEOUT_MAX = 9223372036.0
_main_ident = 1
_next_ident = [1]


class _Thread:
    __slots__ = ("ident", "rec", "handle", "ready", "deadline", "error", "done", "daemon",
                 "context")

    def __init__(self, ident, rec, handle):
        self.ident = ident
        # The frame, the handled exception, the depth, and whether it ever ran.
        self.rec = rec
        self.handle = handle
        # A test that returns True once the thread can continue, or None to run now.
        self.ready = None
        self.deadline = None
        self.error = None
        self.done = False
        # The interpreter's exit waits only for threads that are not daemons.
        self.daemon = True
        # The current context while another thread runs. `_start` gives a new thread an empty
        # one. The module creates no context while it loads, since `-X lazy_imports=all`
        # imports `_contextvars` at its first use, and that import needs this module's locks.
        self.context = None


_main = _Thread(_main_ident, [None, None, 1, True], None)
_current = [_main]
# The live threads in the order they started, the main thread first.
_threads = [_main]
# The scheduler is choosing a thread, so a preemption waits.
_busy = [False]
# Fuel between preemptions while more than one thread lives.
_slice = 20000


def _now():
    import time
    return time.monotonic()


def _advance(secs):
    import time
    time._skew[0] += max(secs, 0.0)


def _can_run(t, now):
    if t.error is not None or t.ready is None:
        return True
    if t.deadline is not None and now >= t.deadline:
        return True
    return t.ready()


def _next(me):
    """The thread after `me` that can continue, or None."""
    n = len(_threads)
    if n < 2:
        return None
    now = _now()
    start = _threads.index(me) if me in _threads else -1
    for k in range(1, n + 1):
        t = _threads[(start + k) % n]
        if t is not me and _can_run(t, now):
            return t
    return None


def _earliest(me):
    best = None
    for t in _threads:
        if t.deadline is not None and (best is None or t.deadline < best):
            best = t.deadline
    return best


def _switch(me, other):
    _current[0] = other
    me.context = _contextvars._current
    _contextvars._current = other.context
    _native.thread_switch(me.rec, other.rec)


def _wait(ready, timeout=None):
    """Block the current thread until `ready()` holds or `timeout` seconds pass, and return
    whether `ready()` held. With other threads unable to continue, the earliest timeout
    expires at once."""
    if ready():
        return True
    me = _current[0]
    deadline = None if timeout is None else _now() + timeout
    me.ready = ready
    me.deadline = deadline
    _busy[0] = True
    collected = False
    try:
        while True:
            if me.error is not None:
                e, me.error = me.error, None
                raise e
            if ready():
                return True
            # A due interval timer interrupts the main thread's wait with its signal, and
            # the wait goes on after the handler returns, as PEP 475 retries a system call.
            alarm = _alarm_at(me)
            if alarm is not None and _now() >= alarm:
                import _signal
                _signal._deliver_alarm()
                continue
            if deadline is not None and _now() >= deadline:
                return False
            me.deadline = deadline if alarm is None or (
                deadline is not None and deadline <= alarm) else alarm
            other = _next(me)
            if other is not None:
                _switch(me, other)
                continue
            soonest = _earliest(me)
            if soonest is None:
                # CPython frees an unreachable socket or file at once, and its finalizer, which
                # runs before the next instruction here, can wake a waiting thread: a closed
                # socket ends a server's read. Only a wait that a collection leaves stuck fails.
                if not collected:
                    collected = True
                    import gc
                    gc.collect()
                    continue
                raise RuntimeError("deadlock: every thread is waiting and none can wake it")
            _advance(soonest - _now())
    finally:
        me.ready = None
        me.deadline = None
        _busy[0] = False


def _alarm_at(me):
    """When the real interval timer next fires, if `me` is the main thread, else None."""
    import sys
    sig = sys.modules.get("_signal")
    if sig is None or me is not _main:
        return None
    return sig._itimer[0]


def _yield():
    """Let another thread that can continue run before the current one goes on."""
    if _busy[0]:
        return
    _busy[0] = True
    try:
        me = _current[0]
        other = _next(me)
        if other is not None:
            _switch(me, other)
    finally:
        _busy[0] = False


def _pass():
    """Let another thread that can continue run, and report whether one ran. Unlike
    `_yield`, it also runs inside a thread that another thread's wait switched to."""
    _busy[0] = True
    try:
        me = _current[0]
        other = _next(me)
        if other is None:
            return False
        _switch(me, other)
        return True
    finally:
        _busy[0] = False


def _sleep(secs):
    """`time.sleep`: other threads run while the current one sleeps."""
    if len(_threads) < 2 and _alarm_at(_current[0]) is None:
        _advance(secs)
        return
    _wait(lambda: False, secs)


def _check_acquire(blocking, timeout):
    if timeout != timeout:
        raise ValueError("Invalid value NaN (not a number)")
    if not blocking and timeout != -1:
        raise ValueError("can't specify a timeout for a non-blocking call")
    if timeout < 0 and timeout != -1:
        raise ValueError("timeout value must be a non-negative number")
    if timeout > TIMEOUT_MAX:
        raise OverflowError("timeout value is too large")


def _wait_for(lock, ready, timeout):
    """`_wait` on `ready`, counting the current thread among `lock`'s waiters."""
    lock._waiters += 1
    try:
        return _wait(ready, timeout)
    finally:
        lock._waiters -= 1


class LockType:
    def __init__(self):
        self._locked = False
        self._waiters = 0

    def acquire(self, blocking=True, timeout=-1):
        _check_acquire(blocking, timeout)
        if not self._locked:
            self._locked = True
            return True
        if not blocking:
            return False
        if not _wait_for(self, lambda: not self._locked, None if timeout == -1 else timeout):
            return False
        self._locked = True
        return True

    acquire_lock = acquire

    def release(self):
        if not self._locked:
            raise RuntimeError("release unlocked lock")
        self._locked = False
        # A release lets a thread that blocked on the lock take it. A preemption that lands
        # while a thread holds a lock gives the waiting thread a turn that ends at once, and a
        # loop that takes the lock again before the next preemption would starve it.
        if self._waiters:
            _yield()

    release_lock = release

    def locked(self):
        return self._locked

    locked_lock = locked

    def _at_fork_reinit(self):
        self._locked = False
        self._waiters = 0

    def __enter__(self):
        # A free lock takes no argument checks, since `with` passes none.
        if not self._locked:
            self._locked = True
            return True
        return self.acquire()

    def __exit__(self, *exc):
        if not self._locked:
            raise RuntimeError("release unlocked lock")
        self._locked = False
        if self._waiters:
            _yield()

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
        _check_acquire(blocking, timeout)
        me = get_ident()
        if self._owner == me:
            self._count += 1
            return True
        if self._owner is None:
            self._owner = me
            self._count = 1
            return True
        if not blocking:
            return False
        if not _wait(lambda: self._owner is None, None if timeout == -1 else timeout):
            return False
        self._owner = me
        self._count = 1
        return True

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
        if self._count == 0:
            raise RuntimeError("cannot release un-acquired lock")
        state = (self._count, self._owner)
        self._count = 0
        self._owner = None
        return state

    def _acquire_restore(self, state):
        count, owner = state
        if self._owner is not None:
            _wait(lambda: self._owner is None)
        self._count, self._owner = count, owner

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
    return _current[0].ident


def get_native_id():
    return _current[0].ident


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
    return len(_threads) - 1


def _count_threads():
    return len(_threads) - 1


class _ThreadHandle:
    def __init__(self, ident=None):
        self.ident = ident
        self._done = ident is None
        self._thread = None

    def is_done(self):
        return self._done

    def _set_done(self):
        self._done = True

    set_done = _set_done

    def join(self, timeout=None):
        if timeout is not None and timeout != timeout:
            raise ValueError("Invalid value NaN (not a number)")
        if timeout is not None and timeout < 0:
            timeout = 0
        if self._thread is not None and self._thread is _current[0]:
            raise RuntimeError("Cannot join current thread")
        _wait(lambda: self._done, timeout)

    def __repr__(self):
        return "<_thread._ThreadHandle object: ident=%s>" % self.ident


def _make_thread_handle(ident):
    h = _ThreadHandle(ident)
    h._done = False
    if ident == _main_ident:
        h._thread = _main
    return h


def _shutdown():
    """Wait for every thread that is not a daemon, as the interpreter does at exit. A thread
    that can never end leaves the wait, where CPython's process would hang."""
    me = _current[0]
    try:
        _wait(lambda: all(t is me or t.daemon or t.done for t in _threads))
    except RuntimeError:
        pass


def _bootstrap(t, function, args, kwargs):
    _busy[0] = False
    try:
        function(*args, **kwargs)
    except SystemExit:
        pass
    except BaseException as e:
        try:
            _excepthook(_ExceptHookArgs((type(e), e, e.__traceback__, None)))
        except BaseException:
            pass
    finally:
        e = None
        _finish(t)


def _finish(t):
    """End thread `t` and run another. Its frames are dropped, so this never returns."""
    _busy[0] = True
    t.done = True
    if t.handle is not None:
        t.handle._done = True
    while True:
        other = _next(t)
        if other is None:
            soonest = _earliest(t)
            if soonest is not None:
                _advance(soonest - _now())
                continue
            # Every other thread waits for something no thread can do.
            for w in _threads:
                if w is not t and w.ready is not None:
                    w.error = RuntimeError("deadlock: every thread is waiting and none can wake it")
                    other = w
                    break
        _threads.remove(t)
        if len(_threads) < 2:
            _native.thread_preempt(None, 0, None)
        _current[0] = other
        _contextvars._current = other.context
        _native.thread_switch([None, None, 1, True], other.rec)
        return


def _start(function, args, kwargs, handle, daemon=True):
    _next_ident[0] += 1
    ident = _next_ident[0]
    t = _Thread(ident, [None, None, 1, False], handle)
    t.context = _contextvars.Context()
    t.daemon = daemon
    if handle is not None:
        handle.ident = ident
        handle._done = False
        handle._thread = t
    t.rec[0] = _native.thread_frame(_bootstrap, (t, function, args, kwargs))
    _threads.append(t)
    if len(_threads) == 2:
        _native.thread_preempt(_yield, _slice, globals())
    return ident


def start_new_thread(function, args, kwargs=None):
    if not callable(function):
        raise TypeError("first arg must be callable")
    if not isinstance(args, tuple):
        raise TypeError("2nd arg must be a tuple")
    if kwargs is not None and not isinstance(kwargs, dict):
        raise TypeError("optional 3rd arg must be a dictionary")
    return _start(function, args, kwargs or {}, None)


start_new = start_new_thread


def start_joinable_thread(function, handle=None, daemon=True):
    if handle is None:
        handle = _ThreadHandle(None)
    elif not handle._done or handle.ident is not None:
        raise RuntimeError("thread already started")
    _start(function, (), {}, handle, bool(daemon))
    return handle


class _ExceptHookArgs(tuple):
    exc_type = property(lambda self: self[0])
    exc_value = property(lambda self: self[1])
    exc_traceback = property(lambda self: self[2])
    thread = property(lambda self: self[3])


_ExceptHookArgs.__name__ = _ExceptHookArgs.__qualname__ = "ExceptHookArgs"


def _excepthook(args):
    import sys
    if args.exc_type is SystemExit:
        return
    stderr = sys.stderr
    if stderr is None and args.thread is not None:
        stderr = getattr(args.thread, "_stderr", None)
    if stderr is None:
        return
    name = args.thread.name if args.thread is not None else get_ident()
    stderr.write("Exception in thread %s:\n" % name)
    import traceback
    traceback.print_exception(args.exc_type, args.exc_value, args.exc_traceback, file=stderr)
    stderr.flush()


def interrupt_main(signum=2):
    import signal
    handler = signal.getsignal(signum)
    if handler in (signal.SIG_IGN, signal.SIG_DFL):
        return
    if signum == 2 and handler is signal.default_int_handler:
        raise KeyboardInterrupt
    handler(signum, None)


def exit():
    raise SystemExit


exit_thread = exit


class _local:
    """Attributes that each thread sees on its own. The instance dict holds the running
    thread's attributes, and an access from another thread swaps them first."""

    __slots__ = ("_local__impl", "__dict__", "__weakref__")

    def __new__(cls, *args, **kw):
        if (args or kw) and cls.__init__ is object.__init__:
            raise TypeError("Initialization arguments are not supported")
        self = object.__new__(cls)
        object.__setattr__(self, "_local__impl", [get_ident(), {}, args, kw])
        return self

    def __getattribute__(self, name):
        _local_enter(self)
        return object.__getattribute__(self, name)

    def __setattr__(self, name, value):
        if name == "__dict__":
            raise AttributeError("%r object attribute '__dict__' is read-only"
                                 % type(self).__name__)
        _local_enter(self)
        object.__setattr__(self, name, value)

    def __delattr__(self, name):
        if name == "__dict__":
            raise AttributeError("%r object attribute '__dict__' is read-only"
                                 % type(self).__name__)
        _local_enter(self)
        object.__delattr__(self, name)


_local.__module__ = "_thread"


def _local_enter(self):
    impl = object.__getattribute__(self, "_local__impl")
    me = get_ident()
    if impl[0] == me:
        return
    d = object.__getattribute__(self, "__dict__")
    impl[1][impl[0]] = dict(d)
    d.clear()
    impl[0] = me
    mine = impl[1].pop(me, None)
    if mine is not None:
        d.update(mine)
        return
    init = type(self).__init__
    if init is not object.__init__:
        init(self, *impl[2], **impl[3])


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
