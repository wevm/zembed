"""Signal handlers, as CPython's `_signal` module.

A sandbox receives no signals from outside. `raise_signal` and `pthread_kill` on the main
thread run the handler at once. `alarm` and the real interval timer fire only while the main
thread waits on a lock, a socket, a sleep or a select. Waiting for a signal blocks forever, so
it raises instead.
"""

SIG_DFL = 0
SIG_IGN = 1
SIG_BLOCK = 0
SIG_UNBLOCK = 1
SIG_SETMASK = 2
NSIG = 65
ITIMER_REAL = 0
ITIMER_VIRTUAL = 1
ITIMER_PROF = 2

_NUMBERS = {
    "SIGHUP": 1, "SIGINT": 2, "SIGQUIT": 3, "SIGILL": 4, "SIGTRAP": 5, "SIGABRT": 6,
    "SIGIOT": 6, "SIGBUS": 7, "SIGFPE": 8, "SIGKILL": 9, "SIGUSR1": 10, "SIGSEGV": 11,
    "SIGUSR2": 12, "SIGPIPE": 13, "SIGALRM": 14, "SIGTERM": 15, "SIGSTKFLT": 16, "SIGCHLD": 17,
    "SIGCLD": 17, "SIGCONT": 18, "SIGSTOP": 19, "SIGTSTP": 20, "SIGTTIN": 21, "SIGTTOU": 22,
    "SIGURG": 23, "SIGXCPU": 24, "SIGXFSZ": 25, "SIGVTALRM": 26, "SIGPROF": 27, "SIGWINCH": 28,
    "SIGIO": 29, "SIGPOLL": 29, "SIGPWR": 30, "SIGSYS": 31, "SIGRTMIN": 34, "SIGRTMAX": 64,
}
globals().update(_NUMBERS)

_DESCRIPTIONS = {
    1: "Hangup", 2: "Interrupt", 3: "Quit", 4: "Illegal instruction", 5: "Trace/breakpoint trap",
    6: "Aborted", 7: "Bus error", 8: "Floating point exception", 9: "Killed",
    10: "User defined signal 1", 11: "Segmentation fault", 12: "User defined signal 2",
    13: "Broken pipe", 14: "Alarm clock", 15: "Terminated", 16: "Stack fault",
    17: "Child exited", 18: "Continued", 19: "Stopped (signal)", 20: "Stopped",
    21: "Stopped (tty input)", 22: "Stopped (tty output)", 23: "Urgent I/O condition",
    24: "CPU time limit exceeded", 25: "File size limit exceeded",
    26: "Virtual timer expired", 27: "Profiling timer expired", 28: "Window changed",
    29: "I/O possible", 30: "Power failure", 31: "Bad system call",
}


class ItimerError(OSError):
    pass


ItimerError.__module__ = "signal"


def default_int_handler(signalnum, frame, /):
    raise KeyboardInterrupt


_handlers = {n: SIG_DFL for n in range(1, NSIG)}
_handlers[SIGINT] = default_int_handler
_handlers[SIGPIPE] = SIG_IGN
_handlers[SIGXFSZ] = SIG_IGN


def _check(signalnum):
    if not isinstance(signalnum, int):
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(signalnum).__name__)
    if not 1 <= signalnum < NSIG:
        raise ValueError("signal number out of range")


def signal(signalnum, handler, /):
    _check(signalnum)
    if handler not in (SIG_DFL, SIG_IGN) and not callable(handler):
        raise TypeError("signal handler must be signal.SIG_IGN, signal.SIG_DFL, or a callable object")
    if signalnum in (SIGKILL, SIGSTOP):
        raise OSError(22, "Invalid argument")
    old = _handlers[signalnum]
    _handlers[signalnum] = handler
    return old


def getsignal(signalnum, /):
    _check(signalnum)
    return _handlers[signalnum]


def raise_signal(signalnum, /):
    _check(signalnum)
    handler = _handlers[signalnum]
    if handler == SIG_IGN:
        return
    if handler == SIG_DFL:
        if signalnum in (SIGCHLD, SIGURG, SIGWINCH, SIGCONT):
            return
        raise SystemExit(128 + signalnum)
    import sys
    handler(signalnum, sys._getframe(1))


def pthread_kill(thread_id, signalnum, /):
    if signalnum == 0:
        return
    raise_signal(signalnum)


def strsignal(signalnum, /):
    _check(signalnum)
    if 34 <= signalnum <= 64:
        return "Real-time signal %d" % (signalnum - 34)
    return _DESCRIPTIONS.get(signalnum)


def valid_signals():
    return {n for n in range(1, NSIG) if n not in (32, 33)}


_wakeup_fd = -1


def set_wakeup_fd(fd, /, *, warn_on_full_buffer=True):
    global _wakeup_fd
    old = _wakeup_fd
    _wakeup_fd = fd
    return old


# The real interval timer: when it next fires on the monotonic clock, or None, and its
# interval. It fires only while the main thread waits, which `_thread._wait` checks.
_itimer = [None, 0.0]


def _itimer_left():
    if _itimer[0] is None:
        return 0.0
    import time
    return max(_itimer[0] - time.monotonic(), 0.0)


def _itimer_set(seconds, interval):
    import time
    _itimer[0] = time.monotonic() + seconds if seconds > 0 else None
    _itimer[1] = interval if seconds > 0 else 0.0


def _deliver_alarm():
    """Fire the due real timer: rearm it by its interval and run SIGALRM's handler."""
    _itimer_set(_itimer[1], _itimer[1])
    handler = _handlers[SIGALRM]
    if callable(handler):
        import sys
        handler(SIGALRM, sys._getframe(1))


def alarm(seconds, /):
    if not isinstance(seconds, int):
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(seconds).__name__)
    left = _itimer_left()
    _itimer_set(seconds, 0.0)
    return int(left + 0.5) if left else 0


def pause():
    raise OSError(4, "Interrupted system call")


def siginterrupt(signalnum, flag, /):
    _check(signalnum)


_mask = set()


def pthread_sigmask(how, mask, /):
    old = set(_mask)
    mask = {int(m) for m in mask}
    if how == SIG_BLOCK:
        _mask.update(mask)
    elif how == SIG_UNBLOCK:
        _mask.difference_update(mask)
    elif how == SIG_SETMASK:
        _mask.clear()
        _mask.update(mask)
    else:
        raise OSError(22, "Invalid argument")
    return old


def sigpending():
    return set()


def sigwait(sigset, /):
    raise OSError(38, "Function not implemented")


def setitimer(which, seconds, interval=0.0, /):
    if which not in (ITIMER_REAL, ITIMER_VIRTUAL, ITIMER_PROF):
        raise ItimerError(22, "Invalid argument")
    seconds = float(seconds)
    interval = float(interval)
    if seconds < 0 or interval < 0:
        raise ItimerError(22, "Invalid argument")
    if which != ITIMER_REAL:
        return (0.0, 0.0)
    old = (_itimer_left(), _itimer[1])
    _itimer_set(seconds, interval)
    return old


def getitimer(which, /):
    if which not in (ITIMER_REAL, ITIMER_VIRTUAL, ITIMER_PROF):
        raise ItimerError(22, "Invalid argument")
    if which != ITIMER_REAL:
        return (0.0, 0.0)
    return (_itimer_left(), _itimer[1])


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
