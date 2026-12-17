"""The `select` module for a sandbox whose descriptors are regular files and socket pairs.

POSIX reports a regular file ready for reading and writing at once. An end of a socket pair
is readable when it holds bytes or its stream ended, as `_socket` records. When nothing is
ready, a wait sleeps for its timeout on the host clock and returns nothing. `epoll` is
absent, so `selectors` picks its poll selector."""

import errno as _errno
import _socket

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


def select(rlist, wlist, xlist, timeout=None, /):
    if timeout is not None:
        timeout = float(timeout)
        if timeout < 0:
            raise ValueError("timeout must be non-negative")
    rlist, wlist, xlist = list(rlist), list(wlist), list(xlist)
    for obj in rlist + wlist + xlist:
        _fd(obj)
    readable = [obj for obj in rlist if _socket._readable(_fd(obj))]
    writable = [obj for obj in wlist if _socket._writable(_fd(obj))]
    if not readable and not writable:
        _wait(timeout)
    return readable, writable, []


def _wait(timeout):
    # Nothing else in the sandbox can make a descriptor ready, so a wait only lets time pass.
    if timeout:
        import time
        time.sleep(timeout)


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
        events = []
        for fd, mask in self._fds.items():
            ready = 0
            if _socket._readable(fd):
                ready |= POLLIN | POLLRDNORM
            if _socket._writable(fd):
                ready |= POLLOUT | POLLWRNORM
            if mask & ready:
                events.append((fd, mask & ready))
        if not events and timeout is not None and timeout > 0:
            _wait(timeout / 1000)
        return events
