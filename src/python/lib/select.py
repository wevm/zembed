"""The `select` module for a sandbox whose descriptors are regular files, pipes and socket pairs.

POSIX reports a regular file ready for reading and writing at once. An end of a socket pair
or a pipe is readable when it holds bytes or its stream ended, as `_socket` and `posix`
record. When nothing is ready, a wait runs the other threads until one makes a descriptor
ready or the timeout passes on the sandbox clock. A wait without a timeout that no thread can
end raises RuntimeError instead of hanging. `epoll` reports the readiness `poll` reports,
and an edge-triggered registration reports a descriptor again only when a bit rises. A regular
file refuses registration, as Linux's epoll refuses it.
"""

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
EPOLLIN = 1
EPOLLPRI = 2
EPOLLOUT = 4
EPOLLERR = 8
EPOLLHUP = 16
EPOLLRDNORM = 64
EPOLLRDBAND = 128
EPOLLWRNORM = 256
EPOLLWRBAND = 512
EPOLLMSG = 1024
EPOLLRDHUP = 8192
EPOLLWAKEUP = 1 << 29
EPOLLONESHOT = 1 << 30
EPOLLET = 1 << 31
EPOLL_CLOEXEC = 0o2000000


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
    p = end[0]
    return end[1] and (end[2] or p.readers == 0 or len(p.data) < _posix._PIPE_SIZE)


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
    if not readable and not writable and timeout != 0 and _run_children(
            _fd(obj) for obj in rlist + wlist):
        readable = [obj for obj in rlist if _readable(_fd(obj))]
        writable = [obj for obj in wlist if _writable(_fd(obj))]
    if not readable and not writable:
        rfds = [_fd(obj) for obj in rlist]
        wfds = [_fd(obj) for obj in wlist]
        if _wait(timeout, lambda: any(map(_readable, rfds)) or any(map(_writable, wfds))):
            readable = [obj for obj in rlist if _readable(_fd(obj))]
            writable = [obj for obj in wlist if _writable(_fd(obj))]
    return readable, writable, []


def _run_children(fds):
    """Run the nested children that write to the pipes `fds` read, or read the full pipes
    `fds` write, when nothing else is ready and the wait would block, and report whether any
    ran. A wait that does not block leaves a child to the writes and closes its parent makes
    before the next wait."""
    ran = False
    for fd in fds:
        end = _posix._pipes.get(fd)
        if end is None:
            continue
        p = end[0]
        if not end[1] and not p.data and p.writers:
            _posix._run_readers_of(p)
            ran = True
        elif end[1] and p.readers and not _writable(fd):
            _posix._run_consumers_of(p)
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
        if not events and timeout != 0 and _run_children(
                fd for fd, mask in self._fds.items() if mask & (POLLIN | POLLOUT)):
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
            ready = _events(fd, mask)
            if ready:
                events.append((fd, ready))
        return events


def _events(fd, mask):
    """The events of `mask` that descriptor `fd` reports now, in poll's bits."""
    ready = 0
    if _readable(fd):
        ready |= POLLIN | POLLRDNORM
    if _writable(fd):
        ready |= POLLOUT | POLLWRNORM
    return mask & ready


# The interest lists of open epoll descriptors: each maps a descriptor to its event mask and
# the readiness an edge-triggered registration last reported.
_epolls = {}


def _open(fd):
    """Whether `fd` names an open descriptor: a file, a pipe end, a socket or a standard one."""
    return fd < 3 or fd in _posix._fds or fd in _socket._meta or fd in _socket._pairs


class epoll:
    """An epoll object over the sandbox's descriptors. Its interest list lives under its
    descriptor, so `fromfd` shares it, as the kernel's does."""

    def __init__(self, sizehint=-1, flags=0):
        if sizehint != -1 and sizehint <= 0:
            raise ValueError("negative sizehint")
        if flags not in (0, EPOLL_CLOEXEC):
            raise OSError(_errno.EINVAL, "Invalid argument")
        self._epfd = _posix._new_fd(["<epoll>", 0, _posix.O_RDWR, False])
        _epolls[self._epfd] = {}

    @classmethod
    def fromfd(cls, fd, /):
        self = cls.__new__(cls)
        self._epfd = fd
        return self

    def _list(self):
        if self._epfd < 0:
            raise ValueError("I/O operation on closed epoll object")
        entry = _posix._fds.get(self._epfd)
        if entry is None or entry[0] != "<epoll>":
            raise OSError(_errno.EBADF, "Bad file descriptor")
        return _epolls.setdefault(self._epfd, {})

    @property
    def closed(self):
        return self._epfd < 0

    def close(self):
        if self._epfd >= 0:
            fd, self._epfd = self._epfd, -1
            _epolls.pop(fd, None)
            _posix.close(fd)

    def fileno(self):
        if self._epfd < 0:
            raise ValueError("I/O operation on closed epoll object")
        return self._epfd

    def _registered(self, fd):
        interest = self._list()
        fd = _fd(fd)
        if not _open(fd):
            raise OSError(_errno.EBADF, "Bad file descriptor")
        if fd not in interest:
            raise FileNotFoundError(_errno.ENOENT, "No such file or directory")
        return interest, fd

    def register(self, fd, eventmask=EPOLLIN | EPOLLPRI | EPOLLOUT):
        interest = self._list()
        fd = _fd(fd)
        if not _open(fd):
            raise OSError(_errno.EBADF, "Bad file descriptor")
        entry = _posix._fds.get(fd)
        if entry is not None and fd not in _posix._pipes and entry[0] != "<epoll>":
            raise PermissionError(_errno.EPERM, "Operation not permitted")
        if fd in interest:
            raise FileExistsError(_errno.EEXIST, "File exists")
        interest[fd] = [eventmask, 0]

    def modify(self, fd, eventmask):
        interest, fd = self._registered(fd)
        interest[fd] = [eventmask, 0]

    def unregister(self, fd):
        interest, fd = self._registered(fd)
        del interest[fd]

    def poll(self, timeout=None, maxevents=-1):
        interest = self._list()
        if maxevents == -1:
            maxevents = 1 << 30
        elif maxevents <= 0:
            raise ValueError("maxevents must be greater than 0, got %d" % maxevents)
        seconds = None if timeout is None or timeout < 0 else float(timeout)
        found = _epoll_ready(interest, maxevents, True)
        if not found and seconds != 0 and _run_children(
                fd for fd, r in interest.items() if r[0] & (EPOLLIN | EPOLLOUT)):
            found = _epoll_ready(interest, maxevents, True)
        if not found and seconds != 0:
            if _wait(seconds, lambda: bool(_epoll_ready(interest, 1, False))):
                found = _epoll_ready(interest, maxevents, True)
        return found

    def __enter__(self):
        self.fileno()
        return self

    def __exit__(self, *args):
        self.close()


def _epoll_ready(interest, limit, take):
    """The events of `interest` to report, at most `limit`. A closed descriptor leaves the
    list, as the kernel drops it. An edge-triggered registration reports only when a bit
    rises, and a one-shot one disarms once it reports. `take` records the report."""
    found = []
    for fd in [fd for fd in interest if not _open(fd)]:
        del interest[fd]
    for fd, reg in interest.items():
        mask = reg[0]
        ready = _events(fd, mask)
        report = ready if not mask & EPOLLET or ready & ~reg[1] else 0
        if take:
            reg[1] = ready
        if report:
            found.append((fd, report))
            if take and mask & EPOLLONESHOT:
                reg[0] = 0
            if len(found) == limit:
                break
    return found


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
