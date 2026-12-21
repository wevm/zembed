"""CPython's `mmap` over the machine's files, with no shared memory.

A shared map of a file reads and writes the file at each access through a duplicated
descriptor, so the file and the map agree as a kernel's page cache keeps them. A private
map and an anonymous map keep their bytes in a bytearray, made at the first access. A
memoryview of a shared file map holds a copy, so writes through the view stay in it.
"""
import posix as _os
import sys as _sys

error = OSError

PAGESIZE = 4096
ALLOCATIONGRANULARITY = 4096

ACCESS_DEFAULT, ACCESS_READ, ACCESS_WRITE, ACCESS_COPY = 0, 1, 2, 3
_access_names = ("ACCESS_DEFAULT", "ACCESS_READ", "ACCESS_WRITE", "ACCESS_COPY")

MAP_SHARED, MAP_PRIVATE = 1, 2
MAP_32BIT = 64
MAP_ANON = MAP_ANONYMOUS = 32
MAP_DENYWRITE, MAP_EXECUTABLE, MAP_NORESERVE = 2048, 4096, 16384
MAP_POPULATE, MAP_STACK = 32768, 131072
PROT_READ, PROT_WRITE, PROT_EXEC = 1, 2, 4
MS_ASYNC, MS_INVALIDATE, MS_SYNC = 1, 2, 4
MADV_NORMAL, MADV_RANDOM, MADV_SEQUENTIAL, MADV_WILLNEED, MADV_DONTNEED = 0, 1, 2, 3, 4
MADV_REMOVE, MADV_DONTFORK, MADV_DOFORK, MADV_MERGEABLE, MADV_UNMERGEABLE = 9, 10, 11, 12, 13
MADV_HUGEPAGE, MADV_NOHUGEPAGE, MADV_DONTDUMP, MADV_DODUMP = 14, 15, 16, 17
MADV_HWPOISON = 100

_max_size = _sys.maxsize


def _index(value):
    if not hasattr(type(value), "__index__"):
        raise TypeError("'%s' object cannot be interpreted as an integer"
                        % type(value).__name__)
    return value.__index__()


def _optional(value):
    if value is None:
        return -1
    if not hasattr(type(value), "__index__"):
        raise TypeError("argument should be integer or None, not '%s'" % type(value).__name__)
    return value.__index__()


def _bytes(value):
    if isinstance(value, (bytes, bytearray)):
        return bytes(value)
    if isinstance(value, str):
        raise TypeError("a bytes-like object is required, not 'str'")
    try:
        return bytes(memoryview(value))
    except TypeError:
        raise TypeError("a bytes-like object is required, not '%s'"
                        % type(value).__name__) from None


class mmap:
    """Windows: mmap(fileno, length[, tagname[, access[, offset[, trackfd]]]])

Maps length bytes from the file specified by the file handle fileno,
and returns a mmap object.  If length is larger than the current size
of the file, the file is extended to contain length bytes.  If length
is 0, the maximum length of the map is the current size of the file,
except that if the file is empty Windows raises an exception (you cannot
create an empty mapping on Windows).

Unix: mmap(fileno, length[, flags[, prot[, access[, offset[, trackfd]]]]])

Maps length bytes from the file specified by the file descriptor fileno,
and returns a mmap object.  If length is 0, the maximum length of the map
will be the current size of the file when mmap is called.
flags specifies the nature of the mapping. MAP_PRIVATE creates a
private copy-on-write mapping, so changes to the contents of the mmap
object will be private to this process, and MAP_SHARED creates a mapping
that's shared with all other processes mapping the same areas of the file.
The default value is MAP_SHARED.

To map anonymous memory, pass -1 as the fileno (both versions)."""

    def __new__(cls, fileno, length, flags=MAP_SHARED, prot=PROT_WRITE | PROT_READ,
                access=ACCESS_DEFAULT, offset=0, *, trackfd=True):
        fileno, length = _index(fileno), _index(length)
        flags, prot = _index(flags), _index(prot)
        access, offset = _index(access), _index(offset)
        if length < 0:
            raise OverflowError("memory mapped length must be positive")
        if offset < 0:
            raise OverflowError("memory mapped offset must be positive")
        if access != ACCESS_DEFAULT and (flags != MAP_SHARED
                                         or prot != PROT_WRITE | PROT_READ):
            raise ValueError("mmap can't specify both access and flags, prot.")
        if access == ACCESS_READ:
            flags, prot = MAP_SHARED, PROT_READ
        elif access == ACCESS_WRITE:
            flags, prot = MAP_SHARED, PROT_READ | PROT_WRITE
        elif access == ACCESS_COPY:
            flags, prot = MAP_PRIVATE, PROT_READ | PROT_WRITE
        elif access == ACCESS_DEFAULT:
            if not (prot & PROT_READ and prot & PROT_WRITE):
                access = ACCESS_WRITE if prot & PROT_WRITE else ACCESS_READ
        else:
            raise ValueError("mmap invalid access parameter.")
        _sys.audit("mmap.__new__", fileno, length, access, offset)
        if offset % ALLOCATIONGRANULARITY:
            raise OSError(22, "Invalid argument")
        fd = -1
        if fileno != -1:
            size = _os.fstat(fileno).st_size
            if length == 0:
                if size == 0:
                    raise ValueError("cannot mmap an empty file")
                if offset >= size:
                    raise ValueError("mmap offset is greater than file size")
                length = size - offset
            elif offset > size or size - offset < length:
                raise ValueError("mmap length is greater than file size")
            fd = _os.dup(fileno)
        elif length == 0:
            raise OSError(22, "Invalid argument")
        self = object.__new__(cls)
        self._fd = fd
        self._size, self._pos, self._offset = length, 0, offset
        self._access, self._prot = access, prot
        self._private = flags & MAP_PRIVATE != 0
        self._trackfd = trackfd
        self._buf = None
        self._closed = False
        return self

    def __del__(self):
        if not self._closed:
            self._closed = True
            if self._fd >= 0:
                _os.close(self._fd)

    def _check(self):
        if self._closed:
            raise ValueError("mmap closed or invalid")

    def _shared_file(self):
        return self._fd >= 0 and not self._private

    def _writable(self):
        if self._access == ACCESS_READ or not self._prot & PROT_WRITE:
            raise TypeError("mmap can't modify a readonly memory map.")

    def _data(self):
        """Returns the bytearray of a private or anonymous map, made at the first access."""
        if self._buf is None:
            if self._fd >= 0:
                self._buf = bytearray(_os.pread(self._fd, self._size, self._offset))
                self._buf.extend(bytes(self._size - len(self._buf)))
            else:
                self._buf = bytearray(self._size)
        return self._buf

    def _read(self, start, stop):
        if stop <= start:
            return b""
        if self._shared_file():
            return _os.pread(self._fd, stop - start, self._offset + start)
        if self._buf is None and self._fd < 0:
            return bytes(stop - start)
        return bytes(self._data()[start:stop])

    def _write(self, start, data):
        if not data:
            return
        if self._shared_file():
            _os.pwrite(self._fd, data, self._offset + start)
        else:
            self._data()[start:start + len(data)] = data

    def close(self):
        """Close the map."""
        if not self._closed:
            self._closed = True
            self._buf = None
            if self._fd >= 0:
                fd, self._fd = self._fd, -1
                _os.close(fd)

    @property
    def closed(self):
        return self._closed

    def __enter__(self):
        self._check()
        return self

    def __exit__(self, *args):
        self.close()

    def __repr__(self):
        if self._closed:
            return "<mmap.mmap closed=True>"
        return "<mmap.mmap closed=False, access=%s, length=%d, pos=%d, offset=%d>" % (
            _access_names[self._access], self._size, self._pos, self._offset)

    def __len__(self):
        self._check()
        return self._size

    def size(self):
        """Return the size of the file, or of the map when it has none."""
        self._check()
        if not self._trackfd:
            raise ValueError("mmap can't get size with trackfd=False")
        if self._fd >= 0:
            return _os.fstat(self._fd).st_size
        return self._size

    def tell(self):
        """Return the position."""
        self._check()
        return self._pos

    def seekable(self):
        """Return True: a map supports seek()."""
        return True

    def seek(self, pos, whence=0):
        """Change the position, relative to the start, the position or the end."""
        pos, whence = _index(pos), _index(whence)
        self._check()
        if whence == 0:
            where = pos
        elif whence == 1:
            where = self._pos + pos
        elif whence == 2:
            where = self._size + pos
        else:
            raise ValueError("unknown seek type")
        if where < 0 or where > self._size:
            raise ValueError("seek out of range")
        self._pos = where
        return where

    def read(self, n=None, /):
        """Read up to n bytes from the position, or the rest when n is negative or None."""
        n = _optional(n)
        self._check()
        remaining = max(self._size - self._pos, 0)
        if n < 0 or n > remaining:
            n = remaining
        data = self._read(self._pos, self._pos + n)
        self._pos += n
        return data

    def read_byte(self):
        """Read the byte at the position."""
        self._check()
        if self._pos >= self._size:
            raise ValueError("read byte out of range")
        value = self._read(self._pos, self._pos + 1)[0]
        self._pos += 1
        return value

    def readline(self):
        """Read up to and including the next newline."""
        self._check()
        start = min(self._pos, self._size)
        rest = self._read(start, self._size)
        end = rest.find(b"\n")
        line = rest if end < 0 else rest[:end + 1]
        self._pos = start + len(line)
        return line

    def write(self, data, /):
        """Write data at the position and return the number of bytes written."""
        data = _bytes(data)
        self._check()
        self._writable()
        if self._pos > self._size or self._size - self._pos < len(data):
            raise ValueError("data out of range")
        self._write(self._pos, data)
        self._pos += len(data)
        return len(data)

    def write_byte(self, byte, /):
        """Write one byte at the position."""
        byte = _index(byte)
        if byte < 0:
            raise OverflowError("unsigned byte integer is less than minimum")
        if byte > 255:
            raise OverflowError("unsigned byte integer is greater than maximum")
        self._check()
        self._writable()
        if self._pos >= self._size:
            raise ValueError("write byte out of range")
        self._write(self._pos, bytes((byte,)))
        self._pos += 1

    def _find(self, sub, args, reverse):
        sub = _bytes(sub)
        if len(args) > 2:
            raise TypeError("%s expected at most 3 arguments, got %d"
                            % ("rfind" if reverse else "find", len(args) + 1))
        bounds = [None if a is None else _index(a) for a in args]
        self._check()
        size = self._size
        start = self._pos if not bounds or bounds[0] is None else bounds[0]
        end = size if len(bounds) < 2 or bounds[1] is None else bounds[1]
        # The bounds follow bytes.find, and only the bytes between them are read.
        start = max(start + size, 0) if start < 0 else start
        end = max(end + size, 0) if end < 0 else min(end, size)
        if start > size or end < start:
            return -1
        data = self._read(start, end)
        at = data.rfind(sub) if reverse else data.find(sub)
        return at + start if at >= 0 else -1

    def find(self, sub, *args):
        """Return the lowest index of sub in [start, end), or -1."""
        return self._find(sub, args, False)

    def rfind(self, sub, *args):
        """Return the highest index of sub in [start, end), or -1."""
        return self._find(sub, args, True)

    def move(self, dest, src, count, /):
        """Copy count bytes from src to dest."""
        dest, src, count = _index(dest), _index(src), _index(count)
        self._check()
        self._writable()
        if (dest < 0 or src < 0 or count < 0 or self._size - dest < count
                or self._size - src < count):
            raise ValueError("source, destination, or count out of range")
        self._write(dest, self._read(src, src + count))

    def flush(self, offset=0, size=None, /, *, flags=MS_SYNC):
        """Write changes to the file, which a shared map has already written."""
        offset, flags = _index(offset), _index(flags)
        size = self._size - offset if size is None else _index(size)
        self._check()
        if offset < 0 or size < 0 or self._size - offset < size:
            raise ValueError("flush values out of range")
        if self._access in (ACCESS_READ, ACCESS_COPY):
            return None
        if offset % PAGESIZE:
            raise OSError(22, "Invalid argument")

    def madvise(self, option, start=0, length=None, /):
        """Advise the kernel about the use of a range, which the machine ignores."""
        option, start = _index(option), _index(start)
        length = self._size if length is None else _index(length)
        self._check()
        if start < 0 or start >= self._size:
            raise ValueError("madvise start out of bounds")
        if length < 0:
            raise ValueError("madvise length invalid")
        if _max_size - start < length:
            raise OverflowError("madvise length too large")

    def set_name(self, name, /):
        """Name an anonymous map for the kernel, which the machine ignores."""
        if not isinstance(name, str):
            raise TypeError("set_name() argument must be str, not %s" % type(name).__name__)
        self._check()
        if self._fd >= 0:
            raise ValueError("mmap: set_name only works for anonymous mappings")
        if len(name.encode()) > 66:
            raise ValueError("name is too long")

    def resize(self, newsize, /):
        """Resize the map and, for a file, the file."""
        newsize = _index(newsize)
        self._check()
        if self._access in (ACCESS_READ, ACCESS_COPY):
            raise TypeError("mmap can't resize a readonly or copy-on-write memory map.")
        if not self._trackfd:
            raise ValueError("mmap: can't resize with trackfd=False.")
        if newsize < 0 or _max_size - newsize < self._offset:
            raise ValueError("new size out of range")
        if self._fd < 0 and not self._private and newsize > self._size:
            raise ValueError("mmap: can't expand a shared anonymous mapping")
        if self._fd >= 0:
            _os.ftruncate(self._fd, self._offset + newsize)
        if self._buf is not None:
            if newsize < self._size:
                del self._buf[newsize:]
            else:
                self._buf.extend(bytes(newsize - self._size))
        self._size = newsize

    def _slice(self, key):
        start, stop, step = key.indices(self._size)
        return range(start, stop, step)

    def __getitem__(self, key):
        if isinstance(key, slice):
            key = slice(*(None if v is None else _index(v)
                          for v in (key.start, key.stop, key.step)))
            self._check()
            r = self._slice(key)
            if r.step == 1:
                return self._read(r.start, r.stop) if r else b""
            if not r:
                return b""
            low, high = min(r[0], r[-1]), max(r[0], r[-1]) + 1
            data = self._read(low, high)
            return bytes(data[i - low] for i in r)
        if not hasattr(type(key), "__index__"):
            raise TypeError("mmap indices must be integers")
        i = key.__index__()
        self._check()
        if i < 0:
            i += self._size
        if i < 0 or i >= self._size:
            raise IndexError("mmap index out of range")
        return self._read(i, i + 1)[0]

    def __setitem__(self, key, value):
        if isinstance(key, slice):
            key = slice(*(None if v is None else _index(v)
                          for v in (key.start, key.stop, key.step)))
            self._check()
            self._writable()
            data = _bytes(value)
            self._check()
            r = self._slice(key)
            if len(r) != len(data):
                raise IndexError("mmap slice assignment is wrong size")
            if r.step == 1:
                self._write(r.start, data)
            else:
                for i, b in zip(r, data):
                    self._write(i, bytes((b,)))
            return
        if not hasattr(type(key), "__index__"):
            raise TypeError("mmap indices must be integer")
        i = key.__index__()
        self._check()
        self._writable()
        if not hasattr(type(value), "__index__"):
            raise TypeError("mmap item value must be an int")
        value = value.__index__()
        self._check()
        if not 0 <= value <= 255:
            raise ValueError("mmap item value must be in range(0, 256)")
        if i < 0:
            i += self._size
        if i < 0 or i >= self._size:
            raise IndexError("mmap index out of range")
        self._write(i, bytes((value,)))

    def __delitem__(self, key):
        raise TypeError("mmap doesn't support item deletion")

    def __iter__(self):
        self._check()
        for i in range(self._size):
            yield self[i:i + 1]

    def __buffer__(self, flags, /):
        self._check()
        if self._shared_file():
            data = bytearray(self._read(0, self._size))
        else:
            data = self._data()
        view = memoryview(data)
        return view.toreadonly() if self._access == ACCESS_READ else view

    def __release_buffer__(self, buffer, /):
        pass
