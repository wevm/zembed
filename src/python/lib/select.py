"""The `select` module for a sandbox whose descriptors are regular files, pipes and socket pairs.

POSIX reports a regular file ready for reading and writing at once. An end of a socket pair
or a pipe is readable when it holds bytes or its stream ended, as `_socket` and `posix`
record. When nothing is ready, a wait runs the other threads until one makes a descriptor
ready or the timeout passes on the sandbox clock. A wait without a timeout that no thread can
end raises RuntimeError instead of hanging. `epoll` is absent, so `selectors` picks its poll
selector."""

import errno as _errno
import _socket
import posix as _posix

error = OSError

PIPE_BUF = 4096
POLLERR = 8
POLLHUP = 16
POLLIN = 1
POLLMSG = 1024
POLLNVAL = 32
POLLOUT = 4
POLLPRI = 2
POLLRDBAND = 128
POLLRDHUP = 8192
POLLRDNORM = 64
POLLWRBAND = 512
POLLWRNORM = 256


def _fd(obj):
    if isinstance(obj, int):
        fd = obj
    else:
        f = getattr(obj, "fileno", None)
        if f is None:
            raise TypeError("argument must be an int, or have a fileno() method.")
        fd = f()
        if not isinstance(fd, int):
            raise TypeError("fileno() returned a non-integer")
    if fd < 0:
        raise ValueError("file descriptor cannot be a negative integer (%d)" % fd)
    return fd


def _readable(fd):
    end = _posix._pipes.get(fd)
    if end is None:
        return _socket._readable(fd)
    return not end[1] and (bool(end[0].data) or end[0].writers == 0)


def _writable(fd):
    end = _posix._pipes.get(fd)
    if end is None:
        return _socket._writable(fd)
    return end[1]


def select(rlist, wlist, xlist, timeout=None, /):
    if timeout is not None:
        timeout = float(timeout)
        if timeout < 0:
            raise ValueError("timeout must be non-negative")
    rlist, wlist, xlist = list(rlist), list(wlist), list(xlist)
    for obj in rlist + wlist + xlist:
        _fd(obj)
    readable = [obj for obj in rlist if _readable(_fd(obj))]
    writable = [obj for obj in wlist if _writable(_fd(obj))]
    if not readable and not writable and _run_children(_fd(obj) for obj in rlist):
        readable = [obj for obj in rlist if _readable(_fd(obj))]
    if not readable and not writable:
        rfds = [_fd(obj) for obj in rlist]
        wfds = [_fd(obj) for obj in wlist]
        if _wait(timeout, lambda: any(map(_readable, rfds)) or any(map(_writable, wfds))):
            readable = [obj for obj in rlist if _readable(_fd(obj))]
            writable = [obj for obj in wlist if _writable(_fd(obj))]
    return readable, writable, []


def _run_children(fds):
    """Run the nested children that write to the pipes `fds` read, when nothing else is
    ready, and report whether any ran."""
    ran = False
    for fd in fds:
        end = _posix._pipes.get(fd)
        if end is not None and not end[0].data and end[0].writers:
            _posix._run_readers_of(end[0])
            ran = True
    return ran


def _wait(timeout, ready):
    """Block until `ready()` holds or `timeout` seconds pass, and report whether it held.
    Only another thread can make a descriptor ready, so the wait runs the other threads, and
    a wait without a timeout that no thread can end raises RuntimeError instead of hanging."""
    import _thread
    return _thread._wait(ready, timeout)


class poll:
    def __init__(self):
        self._fds = {}

    def register(self, fd, eventmask=POLLIN | POLLPRI | POLLOUT, /):
        self._fds[_fd(fd)] = eventmask

    def modify(self, fd, eventmask, /):
        fd = _fd(fd)
        if fd not in self._fds:
            raise FileNotFoundError(_errno.ENOENT, "No such file or directory")
        self._fds[fd] = eventmask

    def unregister(self, fd, /):
        fd = _fd(fd)
        if fd not in self._fds:
            raise KeyError(fd)
        del self._fds[fd]

    def poll(self, timeout=None, /):
        events = self._events()
        if not events and _run_children(fd for fd, mask in self._fds.items() if mask & POLLIN):
            events = self._events()
        if not events and timeout != 0:
            # A negative timeout waits without a bound, as poll(2)'s does.
            seconds = None if timeout is None or timeout < 0 else timeout / 1000
            if _wait(seconds, lambda: bool(self._events())):
                events = self._events()
        return events

    def _events(self):
        events = []
        for fd, mask in self._fds.items():
            ready = 0
            if _readable(fd):
                ready |= POLLIN | POLLRDNORM
            if _writable(fd):
                ready |= POLLOUT | POLLWRNORM
            if mask & ready:
                events.append((fd, mask & ready))
        return events


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
