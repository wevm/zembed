"""The `_socket` module for a runtime whose sockets reach no other host, as CPython's C module.

Sockets can be created, configured and closed, and the pure helpers (`inet_*`, `htons` and
the rest) compute as CPython's do. `socketpair` connects two sockets in memory, which event
loops use to wake themselves. Every call that would reach a network, such as `connect`,
`bind`, or a name lookup, raises PermissionError, as a denied grant does.

A pair's state lives in `_pairs` under each end's descriptor, because `socket.socketpair`
detaches both ends and wraps their descriptors in new objects. `select` reads it to report
which ends are ready."""

import errno as _errno

error = OSError
timeout = TimeoutError


class herror(OSError):
    __module__ = "socket"


class gaierror(OSError):
    __module__ = "socket"


has_ipv6 = True
_default_timeout = [None]
_next_fd = [1000]
# The open ends of socket pairs, by descriptor.
_pairs = {}


class _End:
    """One end of a connected stream: bytes sent to it and not yet received, and its
    shutdowns. `records` splits the inbox into [length, descriptors, boundary] runs once a
    send passes descriptors or the stream keeps message boundaries, as SCTP does."""

    __slots__ = ("peer", "inbox", "read_shut", "write_shut", "records")

    def __init__(self, peer):
        self.peer = peer
        self.inbox = bytearray()
        self.read_shut = False
        self.write_shut = False
        self.records = []


def _push(end, data, fds):
    """Append `data` to `end`'s inbox, with the descriptors passed alongside it."""
    bounded = _meta.get(end.peer, (0, 0, 0))[2] == IPPROTO_SCTP
    records = end.records
    if fds is not None or bounded or records:
        if not records and end.inbox:
            records.append([len(end.inbox), None, False])
        last = records[-1] if records else None
        if fds is None and not bounded and last is not None and last[1] is None and not last[2]:
            last[0] += len(data)
        else:
            records.append([len(data), fds, bounded])
    end.inbox += data


def _pull(end, bufsize, peek):
    """Take up to `bufsize` bytes from `end`, as Linux reads a stream: a read stops after a
    run with descriptors and at a message boundary. Returns the bytes, the descriptors and
    whether the read ended a message."""
    records = end.records
    if not records:
        data = bytes(end.inbox[:bufsize])
        if not peek:
            del end.inbox[:bufsize]
        return data, None, False
    n = 0
    fds = None
    eor = False
    for r in records:
        if n >= bufsize:
            break
        take = min(r[0], bufsize - n)
        n += take
        if r[1] is not None:
            fds = (fds or []) + r[1]
        if r[2] or r[1] is not None:
            eor = r[2] and take == r[0]
            break
    data = bytes(end.inbox[:n])
    if peek:
        return data, None, eor
    del end.inbox[:n]
    left = n
    while records and left:
        r = records[0]
        take = min(r[0], left)
        r[0] -= take
        r[1] = None
        left -= take
        if r[0] == 0:
            records.pop(0)
    return data, fds, eor


# The state of each open descriptor, kept by descriptor because `socket.socket` detaches and
# rewraps descriptors: its family, type and protocol, its local and peer addresses, its
# options, the connections a listener has not yet accepted, and a datagram socket's queue.
_meta = {}
_local = {}
_peer = {}
_options = {}
_backlog = {}
_datagrams = {}
# Bound descriptors by (kind, family, port), where kind is "stream" or "dgram", or by
# (kind, path) for AF_UNIX.
_bound = {}
_next_port = [40000]


def _kind(fd):
    return "dgram" if _meta.get(fd, (0, SOCK_STREAM))[1] & 0xF == SOCK_DGRAM else "stream"


def _readable(fd):
    """Whether a receive or accept on `fd` returns at once."""
    if fd in _backlog:
        return bool(_backlog[fd]) or fd not in _meta
    if fd in _datagrams:
        return bool(_datagrams[fd])
    end = _pairs.get(fd)
    if end is None:
        return True
    peer = _pairs.get(end.peer)
    return bool(end.inbox) or end.read_shut or peer is None or peer.write_shut


# The bytes a stream holds unreceived before a send blocks, near what Linux's loopback
# buffers by default, so a sender that outruns its reader waits as on a host.
_stream_buffer = 1 << 20


def _room(end):
    """Whether a send on `end` returns at once: its peer has room, or the send fails."""
    peer = _pairs.get(end.peer)
    return end.write_shut or peer is None or peer.read_shut or len(peer.inbox) < _stream_buffer


def _writable(fd):
    if fd in _backlog:
        return False
    end = _pairs.get(fd)
    return end is None or not end.write_shut and _room(end)


def _denied(what):
    return PermissionError(_errno.EACCES, "%s: a socket reaches no other host, so fetch with urllib.request" % what)


def _loopback(family, address, what):
    """The loopback form of an address, as a key and the address `getsockname` reports.
    Any host off this machine raises PermissionError: only `urllib.request` reaches the network."""
    if family == AF_UNIX:
        if isinstance(address, str):
            path = address.encode("utf-8", "surrogateescape")
        elif isinstance(address, (bytes, bytearray, memoryview)):
            path = bytes(address)
        else:
            raise TypeError("%s(): AF_UNIX address must be str or bytes, not %s"
                            % (what, type(address).__name__))
        # Linux's `sun_path` holds 108 bytes, and an empty bind takes a free abstract name.
        if len(path) > 108:
            raise OSError("AF_UNIX path too long")
        if not path and what == "bind":
            _next_port[0] += 1
            path = b"\0%05x" % (_next_port[0] & 0xFFFFF)
        return path, path if path[:1] == b"\0" else path.decode("utf-8", "surrogateescape")
    if not isinstance(address, tuple):
        raise TypeError("%s(): AF_INET%s address must be tuple, not %s"
                        % (what, "6" if family == AF_INET6 else "", type(address).__name__))
    if family == AF_INET6:
        if not 2 <= len(address) <= 4:
            raise TypeError("AF_INET6 address must be a tuple (host, port[, flowinfo[, scopeid]])")
        if len(address) > 2 and not 0 <= address[2] <= 0xFFFFF:
            raise OverflowError("%s(): flowinfo must be 0-1048575." % what)
    elif len(address) != 2:
        raise TypeError("AF_INET address must be a pair (host, port)")
    host, port = address[0], address[1]
    if not isinstance(port, int):
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(port).__name__)
    if not 0 <= port <= 65535:
        raise OverflowError("%s(): port must be 0-65535." % what)
    if isinstance(host, (bytes, bytearray)):
        host = bytes(host).decode()
    if not isinstance(host, str):
        raise TypeError("str, bytes or bytearray expected, not %s" % type(host).__name__)
    if family == AF_INET6:
        if host in ("", "::"):
            host = "::"
        elif host in ("::1", "localhost", "zembed"):
            host = "::1"
        else:
            raise _denied(what)
        return port, (host, port, 0, 0)
    if host in ("", "0.0.0.0"):
        host = "0.0.0.0"
    elif host in ("localhost", "zembed") or (host.startswith("127.") and _is_ipv4(host)):
        host = "127.0.0.1" if not host.startswith("127.") else host
    elif host == "<broadcast>" or _is_ipv4(host):
        raise _denied(what)
    else:
        raise gaierror(-3, "Temporary failure in name resolution")
    return port, (host, port)


def _v6_pack(text):
    """The 16 bytes of an IPv6 address in text, or None, as inet_pton reads it."""
    head, gap, tail = text.partition("::")
    if "::" in tail:
        return None
    groups = []
    for part in (head, tail):
        words = part.split(":") if part else []
        if words and "." in words[-1]:
            if not _is_ipv4(words[-1]) or words[-1].count(".") != 3:
                return None
            v4 = bytes(int(n) for n in words.pop().split("."))
            words += ["%x" % (v4[0] << 8 | v4[1]), "%x" % (v4[2] << 8 | v4[3])]
        for w in words:
            if not 1 <= len(w) <= 4 or w.strip("0123456789abcdefABCDEF"):
                return None
        groups.append([int(w, 16) for w in words])
    count = len(groups[0]) + len(groups[1])
    if count > 8 or (gap and count == 8) or (not gap and count != 8):
        return None
    words = groups[0] + [0] * (8 - count) + groups[1]
    return b"".join(w.to_bytes(2, "big") for w in words)


def _v6_text(packed):
    """An IPv6 address in RFC 5952 form: lowercase, the longest run of zero words cut."""
    words = [packed[i] << 8 | packed[i + 1] for i in range(0, 16, 2)]
    best, at = 1, -1
    i = 0
    while i < 8:
        j = i
        while j < 8 and words[j] == 0:
            j += 1
        if j - i > best:
            best, at = j - i, i
        i = j + 1
    if words[:6] == [0, 0, 0, 0, 0, 0xFFFF]:
        return "::ffff:%d.%d.%d.%d" % tuple(packed[12:])
    text = ["%x" % w for w in words]
    if at < 0:
        return ":".join(text)
    return ":".join(text[:at]) + "::" + ":".join(text[at + best:])


def _is_ipv4(host):
    parts = host.split(".")
    return len(parts) == 4 and all(p.isdigit() and int(p) < 256 for p in parts)


def _bind_key(fd, key):
    family = _meta[fd][0]
    return (_kind(fd), key) if family == AF_UNIX else (_kind(fd), family, key)


def _autobind(fd):
    """Bind an unbound socket to a free port, as the kernel does on connect, listen or send."""
    if fd in _local:
        return
    family = _meta[fd][0]
    if family == AF_UNIX:
        _local[fd] = ""
        return
    while True:
        _next_port[0] = 40000 + (_next_port[0] - 40000 + 1) % 20000
        if _bind_key(fd, _next_port[0]) not in _bound:
            break
    port = _next_port[0]
    _bound[_bind_key(fd, port)] = fd
    _local[fd] = ("::1", port, 0, 0) if family == AF_INET6 else ("127.0.0.1", port)


def _wait(sock, ready, flags=0):
    """Wait until `ready()` holds, as the socket's timeout and MSG_DONTWAIT allow."""
    if ready():
        return
    if sock._timeout == 0.0 or flags & MSG_DONTWAIT:
        raise BlockingIOError(_errno.EAGAIN, "Resource temporarily unavailable")
    import _thread
    try:
        ok = _thread._wait(ready, sock._timeout)
    except RuntimeError:
        raise OSError(_errno.EDEADLK, "Resource deadlock avoided") from None
    if not ok:
        raise TimeoutError("timed out")


class socket:
    __module__ = "_socket"
    # As CPython's C type, the socket keeps no instance dict and no weak references, so
    # `socket.socket` may add `__weakref__` in its own `__slots__`.
    __slots__ = ("_family", "_type", "_proto", "_fd", "_timeout")

    def __init__(self, family=-1, type=-1, proto=-1, fileno=None):
        if fileno is not None:
            fileno = _socket_fd(fileno)
        if fileno is not None and fileno in _meta:
            known = _meta[fileno]
            family = known[0] if family == -1 else family
            type = known[1] if type == -1 else type
            proto = known[2] if proto == -1 else proto
        self._family = AF_INET if family == -1 else family
        self._type = SOCK_STREAM if type == -1 else type
        self._proto = 0 if proto == -1 else proto
        if fileno is None:
            if self._family not in (AF_UNIX, AF_INET, AF_INET6):
                raise OSError(_errno.EAFNOSUPPORT, "Address family not supported by protocol")
            _next_fd[0] += 1
            fileno = _next_fd[0]
            _meta[fileno] = (self._family, self._type & ~(SOCK_NONBLOCK | SOCK_CLOEXEC), self._proto)
            if self._type & 0xF == SOCK_DGRAM:
                _datagrams[fileno] = []
        self._fd = fileno
        self._timeout = 0.0 if self._type & SOCK_NONBLOCK else _default_timeout[0]
        self._type &= ~(SOCK_NONBLOCK | SOCK_CLOEXEC)

    # Read-only members, as on CPython's C type, so `socket.socket` can wrap them in properties.
    family = property(lambda self: self._family)
    type = property(lambda self: self._type)
    proto = property(lambda self: self._proto)

    def fileno(self):
        return self._fd

    def close(self):
        fd, self._fd = self._fd, -1
        if fd >= 0:
            if fd not in _meta:
                raise OSError(_errno.EBADF, "Bad file descriptor")
            _close(fd)

    def _end(self, what):
        self._check()
        end = _pairs.get(self._fd)
        if end is None:
            if self._fd in _datagrams:
                raise OSError(_errno.EDESTADDRREQ, "Destination address required")
            raise OSError(_errno.ENOTCONN, "Transport endpoint is not connected")
        return end

    def bind(self, address, /):
        self._check()
        key, local = _loopback(self._family, address, "bind")
        if self._fd in _local:
            raise OSError(_errno.EINVAL, "Invalid argument")
        if self._family != AF_UNIX and key == 0:
            _autobind(self._fd)
            port = _local[self._fd][1]
            _local[self._fd] = (local[0], port) + tuple(local[2:])
            return
        k = _bind_key(self._fd, key)
        if k in _bound:
            raise OSError(_errno.EADDRINUSE, "Address already in use")
        _bound[k] = self._fd
        _local[self._fd] = local

    def listen(self, backlog=128, /):
        self._check()
        if self._fd in _datagrams:
            raise OSError(_errno.EOPNOTSUPP, "Operation not supported")
        _autobind(self._fd)
        _backlog.setdefault(self._fd, [])

    def _accept(self):
        self._check()
        fd = self._fd
        queue = _backlog.get(fd)
        if queue is None:
            raise OSError(_errno.EINVAL, "Invalid argument")
        _wait(self, lambda: bool(queue) or fd not in _meta)
        if fd not in _meta:
            raise OSError(_errno.EBADF, "Bad file descriptor")
        server, address = queue.pop(0)
        return server, address

    def connect(self, address, /):
        err = self.connect_ex(address)
        if err:
            if err == _errno.ECONNREFUSED:
                raise ConnectionRefusedError(err, "Connection refused")
            if err == _errno.EISCONN:
                raise OSError(err, "Transport endpoint is already connected")
            raise OSError(err, _errno.errorcode.get(err, "error"))

    def connect_ex(self, address, /):
        self._check()
        key, remote = _loopback(self._family, address, "connect")
        fd = self._fd
        if fd in _datagrams:
            _autobind(fd)
            _peer[fd] = remote
            return 0
        if fd in _pairs:
            return _errno.EISCONN
        listener = _bound.get(_bind_key(fd, key))
        mapped = False
        if listener is None and self._family == AF_INET:
            # Linux's IPv6 wildcard listener takes IPv4 too unless IPV6_V6ONLY is set.
            listener = _bound.get(("stream", AF_INET6, key))
            mapped = listener is not None
            if mapped and (_local[listener][0] != "::" or _options.get(listener, {}).get(
                    (IPPROTO_IPV6, IPV6_V6ONLY))):
                listener = None
        if listener is None or listener not in _backlog:
            return _errno.ECONNREFUSED
        _autobind(fd)
        _next_fd[0] += 1
        server = _next_fd[0]
        _meta[server] = _meta[listener]
        _pairs[fd] = _End(server)
        _pairs[server] = _End(fd)
        here = _local[listener]
        if self._family != AF_UNIX and here[0] in ("0.0.0.0", "::"):
            here = (remote[0],) + tuple(here[1:])
        _local[server] = here
        _peer[server] = _local[fd]
        _peer[fd] = here
        if mapped:
            _local[server] = ("::ffff:" + remote[0], key, 0, 0)
            _peer[server] = ("::ffff:" + _local[fd][0], _local[fd][1], 0, 0)
            _peer[fd] = remote
        _backlog[listener].append((server, _peer[server]))
        return 0

    def send(self, data, flags=0, /):
        data = _buffer(data)
        if self._fd in _datagrams:
            if self._fd not in _peer:
                raise OSError(_errno.EDESTADDRREQ, "Destination address required")
            return self.sendto(data, _peer[self._fd])
        return self._send(data, None, flags)

    def _send(self, data, fds, flags):
        end = self._end("send")
        _wait(self, lambda: _room(end), flags)
        peer = _pairs.get(end.peer)
        if peer is None and not end.write_shut and self._family != AF_UNIX and not end.read_shut:
            # A TCP send after the peer closed succeeds once, and its reset fails the next.
            end.read_shut = True
            return len(data)
        if end.write_shut or peer is None or peer.read_shut:
            raise BrokenPipeError(_errno.EPIPE, "Broken pipe")
        n = min(len(data), _stream_buffer - len(peer.inbox))
        _push(peer, data[:n], fds)
        return n

    def sendall(self, data, flags=0, /):
        data = _buffer(data)
        while data:
            data = data[self.send(data, flags):]

    def sendto(self, data, *args, _extra=None):
        if not 1 <= len(args) <= 2:
            raise TypeError("sendto() takes 2 or 3 arguments (%d given)" % (len(args) + 1))
        address = args[-1]
        if len(args) == 2:
            import _operator
            _operator.index(args[0])
        data = bytes(_buffer(data))
        self._check()
        if self._fd not in _datagrams:
            return self.send(data)
        # An IP datagram holds at most 65,535 bytes with its headers, as Linux's UDP enforces.
        limit = {AF_INET: 65507, AF_INET6: 65527}.get(self._family)
        if limit is not None and len(data) > limit:
            raise OSError(_errno.EMSGSIZE, "Message too long")
        key, remote = _loopback(self._family, address, "sendto")
        _autobind(self._fd)
        target = _bound.get(_bind_key(self._fd, key))
        if target is not None and target in _datagrams:
            _datagrams[target].append((data, _local[self._fd], _extra or {}))
        return len(data)

    def sendmsg(self, buffers, ancdata=(), flags=0, address=None, /):
        self._check()
        try:
            parts = [bytes(memoryview(b).cast("B")) for b in tuple(buffers)]
        except TypeError:
            raise TypeError("sendmsg() argument 1 must be an iterable of bytes-like objects") from None
        items = []
        for item in tuple(ancdata):
            if not (isinstance(item, tuple) and len(item) == 3):
                raise TypeError("sendmsg() argument 2 must be an iterable of (int, int, bytes) tuples")
            import _operator
            items.append((_operator.index(item[0]), _operator.index(item[1]),
                          bytes(memoryview(item[2]).cast("B"))))
        if not isinstance(flags, int):
            raise TypeError("'%s' object cannot be interpreted as an integer" % type(flags).__name__)
        if address is not None:
            _loopback(self._family, address, "sendmsg")
        data = b"".join(parts)
        fds, extra = _ancillary_out(items)
        if address is not None or self._fd in _datagrams:
            if address is None:
                address = _peer.get(self._fd)
                if address is None:
                    raise OSError(_errno.EDESTADDRREQ, "Destination address required")
            return self.sendto(data, address, _extra=extra)
        return self._send(memoryview(data), fds, flags)

    def recv(self, bufsize, flags=0, /):
        if bufsize < 0:
            raise ValueError("negative buffersize in recv")
        return self.recvfrom(bufsize, flags)[0]

    def recvfrom(self, bufsize, flags=0, /):
        if bufsize < 0:
            raise ValueError("negative buffersize in recvfrom")
        self._check()
        fd = self._fd
        if fd in _datagrams:
            queue = _datagrams[fd]
            _wait(self, lambda: bool(queue), flags)
            data, source, _ = queue[0] if flags & MSG_PEEK else queue.pop(0)
            return data[:bufsize], source
        data, fds, _ = self._stream_recv(bufsize, flags)
        _discard(fds)
        return data, _peer.get(fd)

    def _stream_recv(self, bufsize, flags):
        fd = self._fd
        end = self._end("recv")
        _wait(self, lambda: _readable(fd), flags)
        return _pull(end, bufsize, flags & MSG_PEEK)

    def recv_into(self, buffer, nbytes=0, flags=0, /):
        return self.recvfrom_into(buffer, nbytes, flags)[0]

    def recvfrom_into(self, buffer, nbytes=0, flags=0, /):
        view = memoryview(buffer).cast("B")
        if nbytes < 0:
            raise ValueError("negative buffersize in recvfrom_into")
        if nbytes > len(view):
            raise ValueError("nbytes is greater than the length of the buffer")
        data, source = self.recvfrom(nbytes or len(view), flags)
        view[:len(data)] = data
        return len(data), source

    def _recvmsg(self, bufsize, ancbufsize, flags, what):
        if bufsize < 0:
            raise ValueError("negative buffer size in %s" % what)
        if ancbufsize < 0:
            raise ValueError("negative buffer size in %s" % what)
        fd = self._fd
        if fd in _datagrams:
            self._check()
            queue = _datagrams[fd]
            _wait(self, lambda: bool(queue), flags)
            data, source, extra = queue[0] if flags & MSG_PEEK else queue.pop(0)
            anc, mflags = _ancillary_in(_received(fd, extra), ancbufsize)
            if len(data) > bufsize:
                mflags |= MSG_TRUNC
            return data[:bufsize], anc, mflags, source
        self._check()
        data, fds, eor = self._stream_recv(bufsize, flags)
        if fds is None:
            anc, mflags = [], 0
        else:
            anc, mflags = _fds_in(fds, ancbufsize)
        return data, anc, mflags | (MSG_EOR if eor else 0), _peer.get(fd)

    def recvmsg(self, bufsize, ancbufsize=0, flags=0, /):
        return self._recvmsg(bufsize, ancbufsize, flags, "recvmsg")

    def recvmsg_into(self, buffers, ancbufsize=0, flags=0, /):
        views = [memoryview(b).cast("B") for b in buffers]
        if any(v.readonly for v in views):
            raise TypeError("recvmsg_into() argument 1 must be an iterable of writable buffers")
        data, anc, mflags, source = self._recvmsg(sum(len(v) for v in views), ancbufsize, flags,
                                                  "recvmsg_into")
        at = 0
        for v in views:
            n = min(len(v), len(data) - at)
            v[:n] = data[at:at + n]
            at += n
        return len(data), anc, mflags, source

    def shutdown(self, how, /):
        end = self._end("shutdown")
        if how not in (SHUT_RD, SHUT_WR, SHUT_RDWR):
            raise OSError(_errno.EINVAL, "Invalid argument")
        if how != SHUT_WR:
            end.read_shut = True
        if how != SHUT_RD:
            end.write_shut = True

    def getsockname(self):
        self._check()
        if self._fd in _local:
            return _local[self._fd]
        if self._family == AF_UNIX:
            return ""
        return ("::", 0, 0, 0) if self._family == AF_INET6 else ("0.0.0.0", 0)

    def getpeername(self):
        self._check()
        if self._fd not in _peer:
            raise OSError(_errno.ENOTCONN, "Transport endpoint is not connected")
        return _peer[self._fd]

    def detach(self):
        fd, self._fd = self._fd, -1
        return fd

    @property
    def timeout(self):
        return self._timeout

    def gettimeout(self):
        return self._timeout

    def settimeout(self, value):
        value = _timeout_of(value)
        self._check()
        self._timeout = value

    def getblocking(self):
        return self._timeout != 0.0

    def setblocking(self, flag):
        self._check()
        self._timeout = None if flag else 0.0

    def setsockopt(self, level, option, *rest):
        if not 1 <= len(rest) <= 2:
            raise TypeError("setsockopt() takes at %s arguments (%d given)"
                            % ("least 3" if not rest else "most 4", len(rest) + 2))
        value = rest[0]
        optlen = rest[1] if len(rest) == 2 else None
        for n in (level, option) + ((value,) if isinstance(value, int) else ()):
            if not -1 << 31 <= n < 1 << 31:
                raise OverflowError("Python int too large to convert to C long")
        if value is None and optlen is None:
            raise TypeError("setsockopt() requires 4 arguments when the third argument is None")
        if value is not None and optlen is not None:
            raise TypeError("setsockopt() only takes 4 arguments when the third argument is None"
                            " (got %s)" % type(value).__name__)
        if not isinstance(value, int) and value is not None:
            try:
                value = bytes(memoryview(value))
            except TypeError:
                raise TypeError("socket option should be int, bytes-like object or None (got %s)"
                                % type(value).__name__) from None
        self._check()
        _options.setdefault(self._fd, {})[(level, option)] = value

    def getsockopt(self, level, option, buflen=None, /):
        self._check()
        if level == SOL_SOCKET and option == SO_TYPE:
            value = self._type
        elif level == SOL_SOCKET and option == SO_DOMAIN:
            value = self._family
        elif level == SOL_SOCKET and option == SO_PROTOCOL:
            value = self._proto or (IPPROTO_UDP if self._fd in _datagrams else IPPROTO_TCP)
        elif level == SOL_SOCKET and option == SO_ACCEPTCONN:
            value = int(self._fd in _backlog)
        elif level == SOL_SOCKET and option in (SO_RCVBUF, SO_SNDBUF):
            value = _options.get(self._fd, {}).get((level, option), 212992)
        else:
            value = _options.get(self._fd, {}).get((level, option), 0)
        if buflen is None:
            if isinstance(value, (bytes, bytearray)):
                return int.from_bytes(bytes(value)[:4].ljust(4, b"\0"), "little")
            return value
        if isinstance(value, int):
            value = value.to_bytes(4, "little", signed=True)
        return bytes(value)[:buflen].ljust(buflen, b"\0") if len(value) < buflen else bytes(value)[:buflen]

    def _check(self):
        if self._fd not in _meta:
            raise OSError(_errno.EBADF, "Bad file descriptor")

    def __repr__(self):
        return "<socket object, fd=%d, family=%d, type=%d, proto=%d>" % (
            self._fd, self.family, self.type, self.proto)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


SocketType = socket


def _ancillary_out(items):
    """Check a sendmsg's ancillary data: the descriptors SCM_RIGHTS passes, duplicated as the
    kernel holds them in flight, and the IPv6 hop limit and traffic class it sets."""
    fds = None
    extra = {}
    for level, kind, data in items:
        if level == SOL_SOCKET and kind == SCM_RIGHTS:
            import array
            sent = array.array("i", data[:len(data) - len(data) % 4])
            fds = (fds or []) + [_dup_any(n) for n in sent]
        elif level == IPPROTO_IPV6 and kind in (IPV6_HOPLIMIT, IPV6_TCLASS):
            value = int.from_bytes(data, "little", signed=True)
            if len(data) != 4 or not -1 <= value <= 255:
                _discard(fds)
                raise OSError(_errno.EINVAL, "Invalid argument")
            extra[kind] = value
    return fds, extra


def _dup_any(fd):
    if fd in _meta:
        return dup(fd)
    import posix
    return posix.dup(fd)


def _discard(fds):
    """Close descriptors that a receive dropped, as the kernel does."""
    for n in fds or ():
        if n in _meta:
            _close(n)
        else:
            import posix
            posix.close(n)


def _received(fd, extra):
    """The IPv6 items a datagram carries to `fd`, in the order Linux writes them."""
    options = _options.get(fd, {})
    items = []
    if options.get((IPPROTO_IPV6, IPV6_RECVHOPLIMIT)):
        hops = extra.get(IPV6_HOPLIMIT, -1)
        items.append((IPPROTO_IPV6, IPV6_HOPLIMIT, 64 if hops == -1 else hops))
    if options.get((IPPROTO_IPV6, IPV6_RECVTCLASS)):
        items.append((IPPROTO_IPV6, IPV6_TCLASS, max(extra.get(IPV6_TCLASS, 0), 0)))
    return items


def _ancillary_in(items, space):
    """Fit control messages into `space` bytes as Linux's put_cmsg does: a message whose
    header does not fit ends the list, and one whose data does not fit is cut short."""
    anc = []
    for level, kind, value in items:
        data = value.to_bytes(4, "little", signed=True)
        if space < CMSG_LEN(0):
            return anc, MSG_CTRUNC
        if space < CMSG_LEN(len(data)):
            anc.append((level, kind, data[:space - CMSG_LEN(0)]))
            return anc, MSG_CTRUNC
        anc.append((level, kind, data))
        space -= min(CMSG_SPACE(len(data)), space)
    return anc, 0


def _fds_in(fds, space):
    """Fit passed descriptors into `space` bytes as Linux's scm_detach_fds does, closing
    those that do not fit."""
    import array
    room = (space - CMSG_LEN(0)) // 4 if space > CMSG_LEN(0) else 0
    kept = fds[:room]
    _discard(fds[room:])
    anc = [(SOL_SOCKET, SCM_RIGHTS, array.array("i", kept).tobytes())] if kept else []
    return anc, MSG_CTRUNC if len(kept) < len(fds) or (fds and room <= 0) else 0


def _buffer(data):
    """A byte view of `data`, with the TypeError CPython's socket calls raise."""
    try:
        return memoryview(data).cast("B")
    except TypeError:
        raise TypeError("a bytes-like object is required, not '%s'"
                        % type(data).__name__) from None


def _socket_fd(fileno):
    """Check a descriptor that `socket(fileno=...)` wraps, as CPython's getsockopt probe does."""
    import _operator
    fileno = _operator.index(fileno)
    if fileno < 0:
        raise ValueError("negative file descriptor")
    if fileno not in _meta:
        import posix
        try:
            posix.fstat(fileno)
        except OSError:
            raise OSError(_errno.EBADF, "Bad file descriptor") from None
        raise OSError(_errno.ENOTSOCK, "Socket operation on non-socket")
    return fileno


def _close(fd):
    """Release a descriptor: its binding, its pending connections and its stream end."""
    for k in [k for k, v in _bound.items() if v == fd]:
        del _bound[k]
    for server, _ in _backlog.pop(fd, ()):
        _close(server)
    _pairs.pop(fd, None)
    _datagrams.pop(fd, None)
    for table in (_meta, _local, _peer, _options):
        table.pop(fd, None)


def _host_of(host):
    if host is None or host in ("", "localhost", "zembed"):
        return "127.0.0.1"
    if isinstance(host, bytes):
        host = host.decode()
    if _is_ipv4(host):
        return host
    if ":" in host:
        if _v6_pack(host.partition("%")[0]) is None:
            raise gaierror(-2, "Name or service not known")
        return host
    raise gaierror(-3, "Temporary failure in name resolution")


_services = {"echo": 7, "ftp": 21, "ssh": 22, "telnet": 23, "smtp": 25, "domain": 53,
             "http": 80, "pop3": 110, "imap": 143, "https": 443, "imaps": 993, "pop3s": 995}


def getaddrinfo(host, port, family=0, type=0, proto=0, flags=0):
    if isinstance(port, str):
        port.encode()
        if port.isdigit():
            port = int(port)
        elif flags & AI_NUMERICSERV:
            raise gaierror(-2, "Name or service not known")
        elif port in _services:
            port = _services[port]
        else:
            raise gaierror(-8, "Servname not supported for ai_socktype")
    elif isinstance(port, bytes):
        port = int(port)
    elif port is None:
        port = 0
    elif not isinstance(port, int):
        raise OSError("Int or String expected")
    if host is None and not flags & AI_PASSIVE:
        host = "localhost"
    if host is None:
        addr = "::" if family == AF_INET6 else "0.0.0.0"
    elif family == AF_INET6 or (isinstance(host, str) and ":" in host):
        addr = "::1" if host in ("localhost", "zembed", "") else host
    else:
        addr = _host_of(host)
    fam = AF_INET6 if ":" in addr else AF_INET
    scope = 0
    if fam == AF_INET6 and addr not in ("::", "::1"):
        addr, _, name = _host_of(addr).partition("%")
        addr = _v6_text(_v6_pack(addr))
        scope = 0 if not name else int(name) if name.isdigit() else if_nametoindex(name)
    if family not in (0, fam):
        raise gaierror(-9, "Address family for hostname not supported")
    out = []
    for t, p in ((SOCK_STREAM, IPPROTO_TCP), (SOCK_DGRAM, IPPROTO_UDP), (SOCK_RAW, 0)):
        if type and t != type:
            continue
        if proto and p != proto:
            continue
        sockaddr = (addr, port, 0, scope) if fam == AF_INET6 else (addr, port)
        out.append((fam, t, p, "", sockaddr))
    return out


def gethostbyname(host):
    return _host_of(host)


def gethostbyname_ex(host):
    addr = _host_of(host)
    name = "localhost" if addr.startswith("127.") else host
    return name, [], [addr]


def gethostbyaddr(ip):
    addr = _host_of(ip)
    if addr.startswith("127.") or addr == "::1":
        return "localhost", [], [addr]
    raise herror(1, "Unknown host")


def getnameinfo(sockaddr, flags, /):
    if not isinstance(sockaddr, tuple) or len(sockaddr) < 2:
        raise TypeError("getnameinfo() argument 1 must be a tuple")
    if len(sockaddr) > 2 and not 0 <= sockaddr[2] <= 0xFFFFF:
        raise OverflowError("getnameinfo(): flowinfo must be 0-1048575.")
    host = _host_of(sockaddr[0])
    if ":" in host:
        host = _v6_text(_v6_pack(host))
        if len(sockaddr) > 3 and sockaddr[3]:
            host += "%" + if_indextoname(sockaddr[3])
    elif host.startswith("127.") and not flags & NI_NUMERICHOST:
        host = "localhost"
    service = str(sockaddr[1])
    if not flags & NI_NUMERICSERV:
        service = next((k for k, v in _services.items() if v == sockaddr[1]), service)
    return host, service


def getservbyname(name, proto=None, /):
    if name not in _services:
        raise OSError("service/proto not found")
    return _services[name]


def getservbyport(port, proto=None, /):
    if not 0 <= port <= 65535:
        raise OverflowError("getservbyport: port must be 0-65535.")
    for k, v in _services.items():
        if v == port:
            return k
    raise OSError("port/proto not found")


def getprotobyname(name, /):
    protos = {"ip": 0, "icmp": 1, "tcp": 6, "udp": 17, "ipv6": 41}
    if name not in protos:
        raise OSError("protocol not found")
    return protos[name]


def sethostname(name, /):
    raise PermissionError(_errno.EPERM, "Operation not permitted")


def if_nameindex():
    return [(1, "lo")]


def if_nametoindex(name, /):
    if not isinstance(name, (str, bytes)):
        raise TypeError("expected str, bytes or os.PathLike object, not %s"
                        % type(name).__name__)
    if name not in ("lo", b"lo"):
        raise OSError(_errno.ENODEV, "No such device")
    return 1


def if_indextoname(index, /):
    index = _unsigned(index, 32, "unsigned int")
    if index != 1:
        raise OSError(_errno.ENXIO, "No such device or address")
    return "lo"


def gethostname():
    return "zembed"


def getdefaulttimeout():
    return _default_timeout[0]


def setdefaulttimeout(value):
    _default_timeout[0] = _timeout_of(value)


def _timeout_of(value):
    """A timeout in seconds from None, an int or a float, as CPython's parser checks it."""
    if value is None:
        return None
    convert = getattr(type(value), "__float__", None)
    if not isinstance(value, int) and convert is None:
        raise TypeError("must be real number, not %s" % type(value).__name__)
    value = float(value)
    if value != value:
        raise ValueError("Invalid value NaN (not a number)")
    if value > 9223372036.0:
        raise OverflowError("timestamp out of range for C PyTime_t")
    if value < 0:
        raise ValueError("Timeout value out of range")
    return value


def _unsigned(value, bits, name):
    """`value` as a C unsigned integer of `bits` bits, with CPython's conversion errors."""
    import _operator
    value = _operator.index(value)
    if value < 0:
        raise ValueError("Cannot convert negative int")
    if value >> bits:
        raise OverflowError("Python int too large for C %s" % name)
    return value


def close(fd):
    import _operator
    fd = _operator.index(fd)
    if fd not in _meta:
        raise OSError(_errno.EBADF, "Bad file descriptor")
    _close(fd)


def dup(fd):
    _next_fd[0] += 1
    new = _next_fd[0]
    for table in (_meta, _local, _peer, _options, _pairs, _datagrams, _backlog):
        if fd in table:
            table[new] = table[fd]
    return new


def htons(x):
    x = _unsigned(x, 16, "uint16_t")
    return ((x & 0xFF) << 8) | (x >> 8)


ntohs = htons


def htonl(x):
    x = _unsigned(x, 32, "uint32_t")
    return int.from_bytes(x.to_bytes(4, "big"), "little")


ntohl = htonl


def inet_aton(s):
    parts = s.split(".")
    if not 1 <= len(parts) <= 4 or not all(p for p in parts):
        raise OSError("illegal IP address string passed to inet_aton")
    try:
        nums = [int(p, 0) for p in parts]
    except ValueError:
        raise OSError("illegal IP address string passed to inet_aton") from None
    last = nums.pop()
    if any(not 0 <= n < 256 for n in nums) or not 0 <= last < 1 << (8 * (4 - len(nums))):
        raise OSError("illegal IP address string passed to inet_aton")
    return bytes(nums) + last.to_bytes(4 - len(nums), "big")


def inet_ntoa(b):
    b = bytes(b)
    if len(b) != 4:
        raise OSError("packed IP wrong length for inet_ntoa")
    return "%d.%d.%d.%d" % tuple(b)


def inet_pton(family, s):
    if family == AF_INET:
        parts = s.split(".")
        if len(parts) != 4 or not all(p.isdigit() and int(p) < 256 for p in parts):
            raise OSError("illegal IP address string passed to inet_pton")
        return bytes(int(p) for p in parts)
    if family == AF_INET6:
        packed = _v6_pack(s)
        if packed is None:
            raise OSError("illegal IP address string passed to inet_pton")
        return packed
    raise OSError(_errno.EAFNOSUPPORT, "Address family not supported by protocol")


def inet_ntop(family, b):
    b = bytes(b)
    if family == AF_INET:
        if len(b) != 4:
            raise ValueError("invalid length of packed IP address string")
        return inet_ntoa(b)
    if family == AF_INET6:
        if len(b) != 16:
            raise ValueError("invalid length of packed IP address string")
        return _v6_text(b)
    raise ValueError("unknown address family %d" % family)


# A control message's length is a C int on Linux, as `socklen_t` limits CPython's check.
def CMSG_LEN(length):
    if not 0 <= length <= 0x7FFFFFFF - 16:
        raise OverflowError("CMSG_LEN() argument out of range")
    return 16 + length


def CMSG_SPACE(length):
    if not 0 <= length <= 0x7FFFFFFF - 24:
        raise OverflowError("CMSG_SPACE() argument out of range")
    return 16 + ((length + 7) & ~7)


# Generated from CPython 3.15's `_socket` on x86_64 Linux by gen_socket.py.
AF_ALG = 38
AF_APPLETALK = 5
AF_ASH = 18
AF_ATMPVC = 8
AF_ATMSVC = 20
AF_AX25 = 3
AF_BRIDGE = 7
AF_CAN = 29
AF_DECnet = 12
AF_ECONET = 19
AF_INET = 2
AF_INET6 = 10
AF_IPX = 4
AF_IRDA = 23
AF_KEY = 15
AF_LLC = 26
AF_NETBEUI = 13
AF_NETLINK = 16
AF_NETROM = 6
AF_PACKET = 17
AF_PPPOX = 24
AF_RDS = 21
AF_ROSE = 11
AF_ROUTE = 16
AF_SECURITY = 14
AF_SNA = 22
AF_TIPC = 30
AF_UNIX = 1
AF_UNSPEC = 0
AF_VSOCK = 40
AF_WANPIPE = 25
AF_X25 = 9
AI_ADDRCONFIG = 32
AI_ALL = 16
AI_CANONNAME = 2
AI_NUMERICHOST = 4
AI_NUMERICSERV = 1024
AI_PASSIVE = 1
AI_V4MAPPED = 8
ALG_OP_DECRYPT = 0
ALG_OP_ENCRYPT = 1
ALG_OP_SIGN = 2
ALG_OP_VERIFY = 3
ALG_SET_AEAD_ASSOCLEN = 4
ALG_SET_AEAD_AUTHSIZE = 5
ALG_SET_IV = 2
ALG_SET_KEY = 1
ALG_SET_OP = 3
ALG_SET_PUBKEY = 6
CAN_BCM = 2
CAN_BCM_CAN_FD_FRAME = 2048
CAN_BCM_RX_ANNOUNCE_RESUME = 256
CAN_BCM_RX_CHANGED = 12
CAN_BCM_RX_CHECK_DLC = 64
CAN_BCM_RX_DELETE = 6
CAN_BCM_RX_FILTER_ID = 32
CAN_BCM_RX_NO_AUTOTIMER = 128
CAN_BCM_RX_READ = 7
CAN_BCM_RX_RTR_FRAME = 1024
CAN_BCM_RX_SETUP = 5
CAN_BCM_RX_STATUS = 10
CAN_BCM_RX_TIMEOUT = 11
CAN_BCM_SETTIMER = 1
CAN_BCM_STARTTIMER = 2
CAN_BCM_TX_ANNOUNCE = 8
CAN_BCM_TX_COUNTEVT = 4
CAN_BCM_TX_CP_CAN_ID = 16
CAN_BCM_TX_DELETE = 2
CAN_BCM_TX_EXPIRED = 9
CAN_BCM_TX_READ = 3
CAN_BCM_TX_RESET_MULTI_IDX = 512
CAN_BCM_TX_SEND = 4
CAN_BCM_TX_SETUP = 1
CAN_BCM_TX_STATUS = 8
CAN_EFF_FLAG = 2147483648
CAN_EFF_MASK = 536870911
CAN_ERR_FLAG = 536870912
CAN_ERR_MASK = 536870911
CAN_ISOTP = 6
CAN_ISOTP_CHK_PAD_DATA = 32
CAN_ISOTP_CHK_PAD_LEN = 16
CAN_ISOTP_DEFAULT_EXT_ADDRESS = 0
CAN_ISOTP_DEFAULT_FLAGS = 0
CAN_ISOTP_DEFAULT_FRAME_TXTIME = 50000
CAN_ISOTP_DEFAULT_LL_MTU = 16
CAN_ISOTP_DEFAULT_LL_TX_DL = 8
CAN_ISOTP_DEFAULT_LL_TX_FLAGS = 0
CAN_ISOTP_DEFAULT_PAD_CONTENT = 204
CAN_ISOTP_DEFAULT_RECV_BS = 0
CAN_ISOTP_DEFAULT_RECV_STMIN = 0
CAN_ISOTP_DEFAULT_RECV_WFTMAX = 0
CAN_ISOTP_EXTEND_ADDR = 2
CAN_ISOTP_FORCE_RXSTMIN = 256
CAN_ISOTP_FORCE_TXSTMIN = 128
CAN_ISOTP_HALF_DUPLEX = 64
CAN_ISOTP_LISTEN_MODE = 1
CAN_ISOTP_LL_OPTS = 5
CAN_ISOTP_OPTS = 1
CAN_ISOTP_RECV_FC = 2
CAN_ISOTP_RX_EXT_ADDR = 512
CAN_ISOTP_RX_PADDING = 8
CAN_ISOTP_RX_STMIN = 4
CAN_ISOTP_SF_BROADCAST = 2048
CAN_ISOTP_TX_PADDING = 4
CAN_ISOTP_TX_STMIN = 3
CAN_ISOTP_WAIT_TX_DONE = 1024
CAN_J1939 = 7
CAN_RAW = 1
CAN_RAW_ERR_FILTER = 2
CAN_RAW_FD_FRAMES = 5
CAN_RAW_FILTER = 1
CAN_RAW_JOIN_FILTERS = 6
CAN_RAW_LOOPBACK = 3
CAN_RAW_RECV_OWN_MSGS = 4
CAN_RTR_FLAG = 1073741824
CAN_SFF_MASK = 2047
EAI_ADDRFAMILY = -9
EAI_AGAIN = -3
EAI_BADFLAGS = -1
EAI_FAIL = -4
EAI_FAMILY = -6
EAI_MEMORY = -10
EAI_NODATA = -5
EAI_NONAME = -2
EAI_OVERFLOW = -12
EAI_SERVICE = -8
EAI_SOCKTYPE = -7
EAI_SYSTEM = -11
ETHERTYPE_ARP = 2054
ETHERTYPE_IP = 2048
ETHERTYPE_IPV6 = 34525
ETHERTYPE_VLAN = 33024
ETH_P_ALL = 3
INADDR_ALLHOSTS_GROUP = 3758096385
INADDR_ANY = 0
INADDR_BROADCAST = 4294967295
INADDR_LOOPBACK = 2130706433
INADDR_MAX_LOCAL_GROUP = 3758096639
INADDR_NONE = 4294967295
INADDR_UNSPEC_GROUP = 3758096384
IOCTL_VM_SOCKETS_GET_LOCAL_CID = 1977
IPPORT_RESERVED = 1024
IPPORT_USERRESERVED = 5000
IPPROTO_AH = 51
IPPROTO_DSTOPTS = 60
IPPROTO_EGP = 8
IPPROTO_ESP = 50
IPPROTO_FRAGMENT = 44
IPPROTO_GRE = 47
IPPROTO_HOPOPTS = 0
IPPROTO_ICMP = 1
IPPROTO_ICMPV6 = 58
IPPROTO_IDP = 22
IPPROTO_IGMP = 2
IPPROTO_IP = 0
IPPROTO_IPIP = 4
IPPROTO_IPV6 = 41
IPPROTO_NONE = 59
IPPROTO_PIM = 103
IPPROTO_PUP = 12
IPPROTO_RAW = 255
IPPROTO_ROUTING = 43
IPPROTO_RSVP = 46
IPPROTO_SCTP = 132
IPPROTO_TCP = 6
IPPROTO_TP = 29
IPPROTO_UDP = 17
IPPROTO_UDPLITE = 136
IPV6_CHECKSUM = 7
IPV6_DONTFRAG = 62
IPV6_DSTOPTS = 59
IPV6_HDRINCL = 36
IPV6_HOPLIMIT = 52
IPV6_HOPOPTS = 54
IPV6_JOIN_GROUP = 20
IPV6_LEAVE_GROUP = 21
IPV6_MULTICAST_HOPS = 18
IPV6_MULTICAST_IF = 17
IPV6_MULTICAST_LOOP = 19
IPV6_NEXTHOP = 9
IPV6_PATHMTU = 61
IPV6_PKTINFO = 50
IPV6_RECVDSTOPTS = 58
IPV6_RECVERR = 25
IPV6_RECVHOPLIMIT = 51
IPV6_RECVHOPOPTS = 53
IPV6_RECVPATHMTU = 60
IPV6_RECVPKTINFO = 49
IPV6_RECVRTHDR = 56
IPV6_RECVTCLASS = 66
IPV6_RTHDR = 57
IPV6_RTHDRDSTOPTS = 55
IPV6_RTHDR_TYPE_0 = 0
IPV6_TCLASS = 67
IPV6_UNICAST_HOPS = 16
IPV6_V6ONLY = 26
IP_ADD_MEMBERSHIP = 35
IP_ADD_SOURCE_MEMBERSHIP = 39
IP_BIND_ADDRESS_NO_PORT = 24
IP_BLOCK_SOURCE = 38
IP_DEFAULT_MULTICAST_LOOP = 1
IP_DEFAULT_MULTICAST_TTL = 1
IP_DROP_MEMBERSHIP = 36
IP_DROP_SOURCE_MEMBERSHIP = 40
IP_FREEBIND = 15
IP_HDRINCL = 3
IP_MAX_MEMBERSHIPS = 20
IP_MULTICAST_IF = 32
IP_MULTICAST_LOOP = 34
IP_MULTICAST_TTL = 33
IP_OPTIONS = 4
IP_PKTINFO = 8
IP_RECVERR = 11
IP_RECVOPTS = 6
IP_RECVORIGDSTADDR = 20
IP_RECVRETOPTS = 7
IP_RECVTOS = 13
IP_RECVTTL = 12
IP_RETOPTS = 7
IP_TOS = 1
IP_TRANSPARENT = 19
IP_TTL = 2
IP_UNBLOCK_SOURCE = 37
J1939_EE_INFO_NONE = 0
J1939_EE_INFO_TX_ABORT = 1
J1939_FILTER_MAX = 512
J1939_IDLE_ADDR = 254
J1939_MAX_UNICAST_ADDR = 253
J1939_NLA_BYTES_ACKED = 1
J1939_NLA_PAD = 0
J1939_NO_ADDR = 255
J1939_NO_NAME = 0
J1939_NO_PGN = 262144
J1939_PGN_ADDRESS_CLAIMED = 60928
J1939_PGN_ADDRESS_COMMANDED = 65240
J1939_PGN_MAX = 262143
J1939_PGN_PDU1_MAX = 261888
J1939_PGN_REQUEST = 59904
MSG_CMSG_CLOEXEC = 1073741824
MSG_CONFIRM = 2048
MSG_CTRUNC = 8
MSG_DONTROUTE = 4
MSG_DONTWAIT = 64
MSG_EOR = 128
MSG_ERRQUEUE = 8192
MSG_FASTOPEN = 536870912
MSG_MORE = 32768
MSG_NOSIGNAL = 16384
MSG_OOB = 1
MSG_PEEK = 2
MSG_TRUNC = 32
MSG_WAITALL = 256
NETLINK_CRYPTO = 21
NETLINK_DNRTMSG = 14
NETLINK_FIREWALL = 3
NETLINK_IP6_FW = 13
NETLINK_NFLOG = 5
NETLINK_ROUTE = 0
NETLINK_USERSOCK = 2
NETLINK_XFRM = 6
NI_DGRAM = 16
NI_IDN = 32
NI_MAXHOST = 1025
NI_MAXSERV = 32
NI_NAMEREQD = 8
NI_NOFQDN = 4
NI_NUMERICHOST = 1
NI_NUMERICSERV = 2
PACKET_BROADCAST = 1
PACKET_FASTROUTE = 6
PACKET_HOST = 0
PACKET_LOOPBACK = 5
PACKET_MULTICAST = 2
PACKET_OTHERHOST = 3
PACKET_OUTGOING = 4
PF_CAN = 29
PF_PACKET = 17
PF_RDS = 21
SCM_CREDENTIALS = 2
SCM_J1939_DEST_ADDR = 1
SCM_J1939_DEST_NAME = 2
SCM_J1939_ERRQUEUE = 4
SCM_J1939_PRIO = 3
SCM_RIGHTS = 1
SHUT_RD = 0
SHUT_RDWR = 2
SHUT_WR = 1
SOCK_CLOEXEC = 524288
SOCK_DGRAM = 2
SOCK_NONBLOCK = 2048
SOCK_RAW = 3
SOCK_RDM = 4
SOCK_SEQPACKET = 5
SOCK_STREAM = 1
SOL_ALG = 279
SOL_CAN_BASE = 100
SOL_CAN_ISOTP = 106
SOL_CAN_RAW = 101
SOL_IP = 0
SOL_SOCKET = 1
SOL_TCP = 6
SOL_TIPC = 271
SOL_UDP = 17
SOMAXCONN = 128
SO_ACCEPTCONN = 30
SO_BINDTODEVICE = 25
SO_BINDTOIFINDEX = 62
SO_BROADCAST = 6
SO_DEBUG = 1
SO_DOMAIN = 39
SO_DONTROUTE = 5
SO_ERROR = 4
SO_INCOMING_CPU = 49
SO_J1939_ERRQUEUE = 4
SO_J1939_FILTER = 1
SO_J1939_PROMISC = 2
SO_J1939_SEND_PRIO = 3
SO_KEEPALIVE = 9
SO_LINGER = 13
SO_MARK = 36
SO_OOBINLINE = 10
SO_ORIGINAL_DST = 80
SO_PASSCRED = 16
SO_PASSRIGHTS = 83
SO_PASSSEC = 34
SO_PEERCRED = 17
SO_PEERSEC = 31
SO_PRIORITY = 12
SO_PROTOCOL = 38
SO_RCVBUF = 8
SO_RCVLOWAT = 18
SO_RCVTIMEO = 20
SO_REUSEADDR = 2
SO_REUSEPORT = 15
SO_SNDBUF = 7
SO_SNDLOWAT = 19
SO_SNDTIMEO = 21
SO_TYPE = 3
SO_VM_SOCKETS_BUFFER_MAX_SIZE = 2
SO_VM_SOCKETS_BUFFER_MIN_SIZE = 1
SO_VM_SOCKETS_BUFFER_SIZE = 0
TCP_CONGESTION = 13
TCP_CORK = 3
TCP_DEFER_ACCEPT = 9
TCP_FASTOPEN = 23
TCP_INFO = 11
TCP_KEEPCNT = 6
TCP_KEEPIDLE = 4
TCP_KEEPINTVL = 5
TCP_LINGER2 = 8
TCP_MAXSEG = 2
TCP_MD5SIG = 14
TCP_NODELAY = 1
TCP_QUEUE_SEQ = 21
TCP_QUICKACK = 12
TCP_REPAIR = 19
TCP_REPAIR_OPTIONS = 22
TCP_REPAIR_QUEUE = 20
TCP_SYNCNT = 7
TCP_THIN_DUPACK = 17
TCP_THIN_LINEAR_TIMEOUTS = 16
TCP_TIMESTAMP = 24
TCP_USER_TIMEOUT = 18
TCP_WINDOW_CLAMP = 10
TIPC_ADDR_ID = 3
TIPC_ADDR_NAME = 2
TIPC_ADDR_NAMESEQ = 1
TIPC_CFG_SRV = 0
TIPC_CLUSTER_SCOPE = 2
TIPC_CONN_TIMEOUT = 130
TIPC_CRITICAL_IMPORTANCE = 3
TIPC_DEST_DROPPABLE = 129
TIPC_HIGH_IMPORTANCE = 2
TIPC_IMPORTANCE = 127
TIPC_LOW_IMPORTANCE = 0
TIPC_MEDIUM_IMPORTANCE = 1
TIPC_NODE_SCOPE = 3
TIPC_PUBLISHED = 1
TIPC_SRC_DROPPABLE = 128
TIPC_SUBSCR_TIMEOUT = 3
TIPC_SUB_CANCEL = 4
TIPC_SUB_PORTS = 1
TIPC_SUB_SERVICE = 2
TIPC_TOP_SRV = 1
TIPC_WAIT_FOREVER = -1
TIPC_WITHDRAWN = 2
TIPC_ZONE_SCOPE = 1
UDPLITE_RECV_CSCOV = 11
UDPLITE_SEND_CSCOV = 10
VMADDR_CID_ANY = 4294967295
VMADDR_CID_HOST = 2
VMADDR_CID_LOCAL = 1
VMADDR_PORT_ANY = 4294967295
VM_SOCKETS_INVALID_VERSION = 4294967295
has_ipv6 = 1


def socketpair(family=AF_UNIX, type=SOCK_STREAM, proto=0, /):
    """Two connected sockets whose bytes stay in memory."""
    if family not in (AF_UNIX, AF_INET, AF_INET6):
        raise OSError(_errno.EAFNOSUPPORT, "Address family not supported by protocol")
    a = socket(family, SOCK_STREAM if type & 0xF == SOCK_DGRAM else type, proto)
    b = socket(family, a.type, proto)
    _pairs[a.fileno()] = _End(b.fileno())
    _pairs[b.fileno()] = _End(a.fileno())
    if family == AF_UNIX:
        _local[a.fileno()] = _local[b.fileno()] = _peer[a.fileno()] = _peer[b.fileno()] = ""
    else:
        _autobind(a.fileno())
        _autobind(b.fileno())
        _peer[a.fileno()] = _local[b.fileno()]
        _peer[b.fileno()] = _local[a.fileno()]
    return a, b


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
