"""In-memory streams and the stream base classes, as CPython's `io` module."""

SEEK_SET = 0
SEEK_CUR = 1
SEEK_END = 2
DEFAULT_BUFFER_SIZE = 8192


def __getattr__(name):
    # The rest of CPython's `io` comes from `_io`, which loads on the first such name.
    if name.startswith("__") and name.endswith("__"):
        raise AttributeError("module 'io' has no attribute %r" % name)
    import _io
    try:
        value = getattr(_io, name)
    except AttributeError:
        raise AttributeError("module 'io' has no attribute %r" % name) from None
    globals()[name] = value
    return value


def text_encoding(encoding, stacklevel=2):
    # CPython 3.15 runs in UTF-8 mode, so a missing encoding means UTF-8.
    return "utf-8" if encoding is None else encoding


class UnsupportedOperation(OSError, ValueError):
    pass


UnsupportedOperation.__module__ = "io"


class IOBase:
    _closed = False

    def __enter__(self):
        self._check_closed()
        return self

    def __exit__(self, *exc):
        self.close()

    def __iter__(self):
        self._check_closed()
        return self

    def __next__(self):
        line = self.readline()
        if not line:
            raise StopIteration
        return line

    def _check_closed(self):
        if self.closed:
            raise ValueError("I/O operation on closed file.")

    @property
    def closed(self):
        return self._closed

    def close(self):
        if not self._closed:
            try:
                self.flush()
            finally:
                self._closed = True

    def flush(self):
        self._check_closed()

    def readable(self):
        return False

    def writable(self):
        return False

    def seekable(self):
        return False

    def isatty(self):
        self._check_closed()
        return False

    def fileno(self):
        raise UnsupportedOperation("fileno")

    def seek(self, pos, whence=0):
        raise UnsupportedOperation("seek")

    def tell(self):
        return self.seek(0, 1)

    def truncate(self, pos=None):
        raise UnsupportedOperation("truncate")

    def readline(self, size=-1):
        out = []
        while size < 0 or len(out) < size:
            b = self.read(1)
            if not b:
                break
            out.append(b)
            if b in (b"\n", "\n"):
                break
        if out and isinstance(out[0], str):
            return "".join(out)
        return b"".join(out)

    def readlines(self, hint=-1):
        lines = []
        total = 0
        for line in self:
            lines.append(line)
            total += len(line)
            if 0 < hint <= total:
                break
        return lines

    def writelines(self, lines):
        self._check_closed()
        for line in lines:
            self.write(line)


class RawIOBase(IOBase):
    def read(self, size=-1):
        if size is None or size < 0:
            return self.readall()
        b = bytearray(size)
        n = self.readinto(b)
        if n is None:
            return None
        return bytes(b[:n])

    def readall(self):
        out = bytearray()
        while True:
            data = self.read(DEFAULT_BUFFER_SIZE)
            if not data:
                break
            out += data
        return bytes(out)


class BufferedIOBase(IOBase):
    def readinto(self, b):
        data = self.read(len(b))
        n = len(data)
        b[:n] = data
        return n

    def detach(self):
        raise UnsupportedOperation("detach")


class TextIOBase(IOBase):
    encoding = None
    errors = None
    newlines = None

    def detach(self):
        raise UnsupportedOperation("detach")


class _Memory(BufferedIOBase):
    """The shared buffer of StringIO and BytesIO: a list of items and a position."""

    def _init(self, initial, empty):
        self._buf = initial if initial is not None else empty
        self._pos = 0

    def readable(self):
        self._check_closed()
        return True

    def writable(self):
        self._check_closed()
        return True

    def seekable(self):
        self._check_closed()
        return True

    def getvalue(self):
        self._check_closed()
        return self._buf

    def read(self, size=-1):
        self._check_closed()
        if size is None or size < 0:
            end = len(self._buf)
        else:
            end = min(self._pos + size, len(self._buf))
        start = min(self._pos, len(self._buf))
        r = self._buf[start:end]
        self._pos = max(self._pos, end)
        return r

    def readline(self, size=-1):
        self._check_closed()
        nl = self._newline()
        start = min(self._pos, len(self._buf))
        i = self._buf.find(nl, start)
        end = len(self._buf) if i < 0 else i + 1
        if size is not None and size >= 0:
            end = min(end, start + size)
        self._pos = end
        return self._buf[start:end]

    def seek(self, pos, whence=0):
        self._check_closed()
        if not isinstance(pos, int):
            raise TypeError("'%s' object cannot be interpreted as an integer" % type(pos).__name__)
        if whence == 0:
            if pos < 0:
                raise ValueError("negative seek value %d" % pos)
            self._pos = pos
        elif whence == 1:
            self._pos = max(0, self._pos + pos)
        elif whence == 2:
            self._pos = max(0, len(self._buf) + pos)
        else:
            raise ValueError("invalid whence (%d, should be 0, 1 or 2)" % whence)
        return self._pos

    def tell(self):
        self._check_closed()
        return self._pos

    def truncate(self, size=None):
        self._check_closed()
        if size is None:
            size = self._pos
        if size < 0:
            raise ValueError("negative size value %d" % size)
        self._buf = self._buf[:size]
        return size

    def _put(self, data):
        n = len(data)
        if self._pos > len(self._buf):
            self._buf = self._buf + self._pad(self._pos - len(self._buf))
        self._buf = self._buf[:self._pos] + data + self._buf[self._pos + n:]
        self._pos += n
        return n


class StringIO(_Memory, TextIOBase):
    def __init__(self, initial_value="", newline="\n"):
        if initial_value is not None and not isinstance(initial_value, str):
            raise TypeError("initial_value must be str or None, not %s" % type(initial_value).__name__)
        self._init(initial_value or "", "")

    def _newline(self):
        return "\n"

    def _pad(self, n):
        return "\0" * n

    def write(self, s):
        self._check_closed()
        if not isinstance(s, str):
            raise TypeError("string argument expected, got '%s'" % type(s).__name__)
        self._put(s)
        return len(s)

    def __repr__(self):
        return "<_io.StringIO object at 0x%x>" % id(self)


StringIO.__module__ = "_io"


class BytesIO(_Memory):
    def __init__(self, initial_bytes=b""):
        self._init(bytes(initial_bytes) if initial_bytes is not None else b"", b"")

    def _newline(self):
        return b"\n"

    def _pad(self, n):
        return bytes(n)

    def write(self, b):
        self._check_closed()
        if isinstance(b, str):
            raise TypeError("a bytes-like object is required, not 'str'")
        data = bytes(b)
        self._put(data)
        return len(data)

    def getbuffer(self):
        self._check_closed()
        return memoryview(bytearray(self._buf))

    def read1(self, size=-1):
        return self.read(size)

    def readinto(self, b):
        data = self.read(len(b))
        b[:len(data)] = data
        return len(data)

    def __repr__(self):
        return "<_io.BytesIO object at 0x%x>" % id(self)


BytesIO.__module__ = "_io"


class BufferedWriter(BufferedIOBase):
    def __init__(self, raw, buffer_size=DEFAULT_BUFFER_SIZE):
        if not raw.writable():
            raise UnsupportedOperation("File or stream is not writable.")
        if buffer_size <= 0:
            raise ValueError("buffer size must be strictly positive")
        self.raw = raw
        self.buffer_size = buffer_size
        self._pending = bytearray()

    def writable(self):
        return True

    def write(self, b):
        # As `_bufferedwriter_write` does: data that fits joins the buffer, else the buffer
        # flushes, the raw stream takes what exceeds the buffer size and the rest is kept.
        self._check_closed()
        data = bytes(b)
        if len(self._pending) + len(data) <= self.buffer_size:
            self._pending += data
            return len(data)
        self.flush()
        written = 0
        while len(data) - written > self.buffer_size:
            n = self.raw.write(data[written:])
            if n is None:
                raise BlockingIOError(11, "write could not complete without blocking", written)
            written += n
        self._pending += data[written:]
        return len(data)

    def flush(self):
        self._check_closed()
        while self._pending:
            n = self.raw.write(bytes(self._pending))
            if n is None:
                raise BlockingIOError(11, "write could not complete without blocking", 0)
            del self._pending[:n]

    def close(self):
        if not self._closed:
            self.flush()
            self._closed = True
            self.raw.close()


class TextIOWrapper(TextIOBase):
    def __init__(self, buffer, encoding=None, errors=None, newline=None, line_buffering=False, write_through=False):
        self.buffer = buffer
        self.encoding = encoding or "utf-8"
        self.errors = errors or "strict"

    def write(self, s):
        if not isinstance(s, str):
            raise TypeError("write() argument must be str, not %s" % type(s).__name__)
        self.buffer.write(s.encode(self.encoding, self.errors))
        return len(s)

    def read(self, size=-1):
        return self.buffer.read(size).decode(self.encoding, self.errors)

    def readline(self, size=-1):
        return self.buffer.readline(size).decode(self.encoding, self.errors)

    def flush(self):
        self.buffer.flush()

    def close(self):
        if not self._closed:
            self._closed = True
            self.buffer.close()
