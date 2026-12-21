"""The `posix` module over the sandbox volume, as CPython's C module, which `os` wraps.

File descriptors index a table of open volume files. A read takes the file's bytes from the
volume, and a write at the end appends, so another tool sees each write at once. Descriptors
0, 1 and 2 are the run's stdin, stdout and stderr. The sandbox offers no processes, users or
signals, so those functions are absent and `os` treats them as missing."""

import _native
import sys as _sys

_fs = _native.fs
_abspath = _native.abspath
_cwd = _native.cwd

error = OSError
environ = _native.spawn_env()
# The process's environment, as C's `environ`. `putenv` and `unsetenv` change it and leave
# `environ`, the snapshot taken at startup, to `os.environ`, which updates both.
_process_env = dict(environ)
F_OK = 0
R_OK = 4
W_OK = 2
X_OK = 1
O_RDONLY = 0
O_WRONLY = 1
O_RDWR = 2
O_ACCMODE = 3
O_CREAT = 0o100
O_EXCL = 0o200
O_NOCTTY = 0o400
O_TRUNC = 0o1000
O_APPEND = 0o2000
O_NONBLOCK = 0o4000
O_CLOEXEC = 0o2000000
O_DIRECTORY = 0o200000
O_NOFOLLOW = 0o400000
SEEK_SET = 0
SEEK_CUR = 1
SEEK_END = 2
EX_OK = 0
# The descriptor forms that `os` advertises in `supports_dir_fd`, `supports_fd` and
# `supports_follow_symlinks`. Setting the times of a link itself needs a host call, so
# `HAVE_UTIMENSAT` and `HAVE_LUTIMES` stay out.
_have_functions = ["HAVE_FACCESSAT", "HAVE_FCHDIR", "HAVE_FCHMOD", "HAVE_FCHMODAT", "HAVE_FCHOWN",
                   "HAVE_FCHOWNAT", "HAVE_FDOPENDIR", "HAVE_FSTATAT", "HAVE_FTRUNCATE",
                   "HAVE_FUTIMENS", "HAVE_FUTIMESAT", "HAVE_LCHOWN", "HAVE_LINKAT", "HAVE_LSTAT",
                   "HAVE_MKDIRAT", "HAVE_OPENAT", "HAVE_READLINKAT", "HAVE_RENAMEAT",
                   "HAVE_SYMLINKAT", "HAVE_UNLINKAT"]
_stdin = []


class stat_result(tuple):
    n_sequence_fields = 10
    n_fields = 16
    n_unnamed_fields = 3
    _names = ("st_mode", "st_ino", "st_dev", "st_nlink", "st_uid", "st_gid", "st_size",
              "st_atime", "st_mtime", "st_ctime")

    def __new__(cls, seq, dict=None):
        seq = tuple(seq)
        if len(seq) < 10:
            raise TypeError("os.stat_result() takes an at least 10-sequence (%d-sequence given)" % len(seq))
        self = tuple.__new__(cls, seq[:10])
        extra = list(seq[10:]) + [None] * (6 - len(seq[10:]))
        if dict:
            for k, v in dict.items():
                if k in cls._extra_names:
                    extra[cls._extra_names.index(k)] = v
        object.__setattr__(self, "_extra", extra)
        return self

    _extra_names = ("st_atime", "st_mtime", "st_ctime", "st_atime_ns", "st_mtime_ns",
                    "st_ctime_ns")

    def __setattr__(self, name, value):
        raise AttributeError("readonly attribute")

    st_mode = property(lambda self: self[0])
    st_ino = property(lambda self: self[1])
    st_dev = property(lambda self: self[2])
    st_nlink = property(lambda self: self[3])
    st_uid = property(lambda self: self[4])
    st_gid = property(lambda self: self[5])
    st_size = property(lambda self: self[6])

    @property
    def st_atime(self):
        return self._extra[0] if self._extra[0] is not None else float(self[7])

    @property
    def st_mtime(self):
        return self._extra[1] if self._extra[1] is not None else float(self[8])

    @property
    def st_ctime(self):
        return self._extra[2] if self._extra[2] is not None else float(self[9])

    @property
    def st_atime_ns(self):
        return self._extra[3] if self._extra[3] is not None else int(self.st_atime * 1e9)

    @property
    def st_mtime_ns(self):
        return self._extra[4] if self._extra[4] is not None else int(self.st_mtime * 1e9)

    @property
    def st_ctime_ns(self):
        return self._extra[5] if self._extra[5] is not None else int(self.st_ctime * 1e9)

    st_blksize = 4096

    @property
    def st_blocks(self):
        return (self[6] + 511) // 512

    def __reduce__(self):
        return (stat_result, (tuple(self) + tuple(self._extra),))

    def __repr__(self):
        return "os.stat_result(" + ", ".join("%s=%r" % (n, self[i]) for i, n in enumerate(self._names)) + ")"


class terminal_size(tuple):
    def __new__(cls, seq):
        return tuple.__new__(cls, seq)

    columns = property(lambda self: self[0])
    lines = property(lambda self: self[1])


# Both report themselves as `os` types, as CPython's do, so pickles name `os.stat_result`.
stat_result.__module__ = terminal_size.__module__ = "os"


def _ino(full):
    # The volume has no inode numbers, so a file's is a hash of its full path: two files
    # differ, and `samefile` holds only for one path.
    return hash(full) & 0x7FFF_FFFF_FFFF_FFFF or 1


def _stat(t, full):
    """The stat_result of a `file_stat` tuple: (is_dir, size, mtime_ns, mode, is_link, atime_ns,
    ctime_ns, nlink, uid, gid, ino)."""
    kind = 0o120000 if t[4] else 0o040000 if t[0] else 0o100000
    size = t[1] if not t[0] else 0
    m, a, c = t[2], t[5], t[6]
    return stat_result((kind | (t[3] & 0o7777), t[10] or _ino(full), 0, t[7], t[8], t[9], size,
                        a // 1_000_000_000, m // 1_000_000_000, c // 1_000_000_000,
                        a / 1e9, m / 1e9, c / 1e9, a, m, c))


def fspath(path):
    if isinstance(path, (str, bytes)):
        return path
    f = getattr(type(path), "__fspath__", None)
    if f is None:
        raise TypeError("expected str, bytes or os.PathLike object, not " + type(path).__name__)
    r = f(path)
    if not isinstance(r, (str, bytes)):
        raise TypeError("expected %s.__fspath__() to return str or bytes, not %s"
                        % (type(path).__name__, type(r).__name__))
    return r


def _path_t(p, name, fd_ok):
    # The message of CPython's `path_t` converter, which names the function.
    if isinstance(p, (str, bytes)) or fd_ok and isinstance(p, int):
        return
    if getattr(type(p), "__fspath__", None) is None:
        kinds = "string, bytes, os.PathLike or integer" if fd_ok else "string, bytes or os.PathLike"
        raise TypeError("%s: path should be %s, not %s" % (name, kinds, type(p).__name__))


def _path(p):
    p = fspath(p)
    if isinstance(p, bytes):
        p = p.decode("utf-8", "surrogateescape")
    if "\0" in p:
        raise ValueError("embedded null byte")
    return p


def _full(p):
    return _abspath(_path(p))


def _at(p, dir_fd):
    """The full path of `p`, relative to the directory open as `dir_fd` when it is relative.
    The descriptor names its directory by the path it opened, which a rename does not move."""
    if dir_fd is None:
        return _full(p)
    if not isinstance(dir_fd, int):
        raise TypeError("argument should be integer or None, not %s" % type(dir_fd).__name__)
    if isinstance(dir_fd, bool):
        import warnings
        warnings.warn("bool is used as a file descriptor", RuntimeWarning, stacklevel=3)
    if not -0x8000_0000 <= dir_fd <= 0x7FFF_FFFF:
        raise OverflowError("Python int too large to convert to C int")
    path = _path(p)
    f = _fd(dir_fd)
    if path.startswith("/"):
        return _abspath(path)
    if not f[3]:
        raise NotADirectoryError(20, "Not a directory", p)
    return _abspath(f[0] + "/" + path)


# The interpreter's own program, which `_posixsubprocess` runs as a nested interpreter. It
# reads as an empty, read-only executable file, as a static binary with no libc symbols does.
_EXECUTABLE = "/usr/local/bin/python3.%d" % _sys.version_info[1]


def getcwd():
    return _cwd[0]


def getcwdb():
    return _cwd[0].encode()


def chdir(path):
    if isinstance(path, int):
        f = _fd(path)
        if not f[3]:
            raise NotADirectoryError(20, "Not a directory")
        _cwd[0] = f[0]
        return
    full = _full(path)
    t = _fs(_native.file_stat(full), path)
    if not t[0]:
        raise NotADirectoryError(20, "Not a directory", path)
    _cwd[0] = full


def stat(path, *, dir_fd=None, follow_symlinks=True):
    _path_t(path, "stat", True)
    if isinstance(path, int):
        return fstat(path)
    full = _at(path, dir_fd)
    if full == _EXECUTABLE:
        return stat_result((0o100755, 0, 0, 1, 0, 0, 0, 0, 0, 0))
    if full == "/dev/null":
        # The device `open` serves on every host.
        return stat_result((0o020666, 0, 0, 1, 0, 0, 0, 0, 0, 0))
    describe = _native.file_stat if follow_symlinks else _native.file_lstat
    return _stat(_fs(describe(full), path), full)


def lstat(path, *, dir_fd=None):
    _path_t(path, "lstat", False)
    return stat(path, dir_fd=dir_fd, follow_symlinks=False)


def access(path, mode, *, dir_fd=None, effective_ids=False, follow_symlinks=True):
    """Whether `path` exists. A directory is searchable, but no file is executable, since the
    sandbox runs no programs but nested interpreters, which `_posixsubprocess` starts."""
    full = _at(path, dir_fd)
    if full == _EXECUTABLE:
        return not (mode & W_OK)
    t = (_native.file_stat if follow_symlinks else _native.file_lstat)(full)
    if type(t) is int:
        return False
    return not (mode & X_OK) or bool(t[0])


def listdir(p="."):
    if isinstance(p, int):
        p = _fd(p)[0]
    if p in ("", b""):
        raise FileNotFoundError(2, "No such file or directory", p)
    names = _fs(_native.file_list(_full(p)), p)
    if isinstance(p, bytes):
        return [n.encode() for n in names]
    return names


class DirEntry:
    def __init__(self, parent, name, raw, dir_fd=None):
        self.name = name
        # An entry of a descriptor's scan names itself, and its stat goes through the descriptor.
        self._dir_fd = dir_fd
        if dir_fd is not None:
            self.path = name
        elif parent in (".", b"."):
            self.path = ("./" if isinstance(parent, str) else b"./") + name
        else:
            sep = "/" if isinstance(parent, str) else b"/"
            self.path = parent + name if parent.endswith(sep) else parent + sep + name
        self._stat = None
        self._lstat = None

    def stat(self, *, follow_symlinks=True):
        if not follow_symlinks:
            if self._lstat is None:
                self._lstat = lstat(self.path, dir_fd=self._dir_fd)
            return self._lstat
        if self._stat is None:
            self._stat = stat(self.path, dir_fd=self._dir_fd)
        return self._stat

    def inode(self):
        # A directory entry's inode is the entry's own, never the one a link names.
        return self.stat(follow_symlinks=False).st_ino

    def is_dir(self, *, follow_symlinks=True):
        try:
            return self.stat(follow_symlinks=follow_symlinks).st_mode & 0o170000 == 0o040000
        except FileNotFoundError:
            return False

    def is_file(self, *, follow_symlinks=True):
        try:
            return self.stat(follow_symlinks=follow_symlinks).st_mode & 0o170000 == 0o100000
        except FileNotFoundError:
            return False

    def is_symlink(self):
        try:
            return self.stat(follow_symlinks=False).st_mode & 0o170000 == 0o120000
        except FileNotFoundError:
            return False

    def is_junction(self):
        return False

    def __fspath__(self):
        return self.path

    def __reduce__(self):
        raise TypeError("cannot pickle 'posix.DirEntry' object")

    def __repr__(self):
        return "<DirEntry %r>" % self.name

    @classmethod
    def __class_getitem__(cls, item):
        import types
        return types.GenericAlias(cls, item)


class _Scan:
    def __init__(self, p):
        fd = p if isinstance(p, int) else None
        self._it = iter([DirEntry(p, n, None, fd) for n in listdir(p)])

    def __iter__(self):
        return self

    def __next__(self):
        return next(self._it)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        pass

    def close(self):
        pass


def scandir(path="."):
    return _Scan(path if isinstance(path, int) else fspath(path))


def mkdir(path, mode=0o777, *, dir_fd=None):
    full = _at(path, dir_fd)
    if type(_native.file_stat(full)) is not int:
        raise FileExistsError(17, "File exists", path)
    _fs(_native.file_mkdir(full), path)
    _create_mode(full, mode)


def remove(path, *, dir_fd=None):
    full = _at(path, dir_fd)
    # A descriptor open on the file keeps its bytes, as an unlinked inode lives while a
    # descriptor refers to it. The descriptors' entries take the bytes before the volume
    # drops them.
    opened = [f for f in _fds.values() if f[0] == full and not f[3]]
    data = _native.file_read(full) if opened else None
    _fs(_native.file_remove(full, False), path)
    _native.wrote(full)
    if type(data) is not int and opened:
        mem = bytearray(data)
        for f in opened:
            f[0] = "<unlinked>"
            f.append(mem)


unlink = remove


def rmdir(path, *, dir_fd=None):
    _fs(_native.file_remove(_at(path, dir_fd), True), path)


def rename(src, dst, *, src_dir_fd=None, dst_dir_fd=None):
    old, new = _at(src, src_dir_fd), _at(dst, dst_dir_fd)
    _fs(_native.file_rename(old, new), src, dst)
    _native.wrote(old)
    _native.wrote(new)


def replace(src, dst, *, src_dir_fd=None, dst_dir_fd=None):
    full = _at(dst, dst_dir_fd)
    t = _native.file_stat(full)
    if type(t) is not int and not t[0]:
        _native.file_remove(full, False)
    rename(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)


def chmod(path, mode, *, dir_fd=None, follow_symlinks=True):
    if not isinstance(mode, int):
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(mode).__name__)
    if isinstance(path, int):
        return fchmod(path, mode)
    full = _at(path, dir_fd)
    if not follow_symlinks and _fs(_native.file_lstat(full), path)[4]:
        # Linux keeps no mode on a symbolic link.
        raise OSError(95, "Operation not supported", path)
    _fs(_native.file_chmod(full, mode), path)


def fchmod(fd, mode):
    f = _fd(fd)
    if len(f) > 4 or f[0].startswith("<"):
        return
    _fs(_native.file_chmod(f[0], mode), f[0])


def chown(path, uid, gid, *, dir_fd=None, follow_symlinks=True):
    """Set the owner and group, where -1 keeps one. A host without owners keeps the ones it
    reports and refuses any other with EPERM."""
    if isinstance(path, int):
        return fchown(path, uid, gid)
    for v in (uid, gid):
        if not isinstance(v, int):
            raise TypeError("'%s' object cannot be interpreted as an integer" % type(v).__name__)
    full = _at(path, dir_fd)
    describe = _native.file_stat if follow_symlinks else _native.file_lstat
    st = _stat(_fs(describe(full), path), full)
    uid = st.st_uid if uid == -1 else uid
    gid = st.st_gid if gid == -1 else gid
    if (uid, gid) == (st.st_uid, st.st_gid):
        return
    _fs(_native.file_chown(full, uid, gid), path)


def lchown(path, uid, gid):
    chown(path, uid, gid, follow_symlinks=False)


def fchown(fd, uid, gid):
    f = _fd(fd)
    if len(f) > 4 or f[0].startswith("<"):
        return
    chown(f[0], uid, gid)


def utime(path, times=None, *, ns=None, dir_fd=None, follow_symlinks=True):
    if times is not None and ns is not None:
        raise ValueError("utime: you may specify either 'times' or 'ns' but not both")
    if ns is not None:
        if type(ns) is not tuple or len(ns) != 2 or not all(isinstance(v, int) for v in ns):
            raise TypeError("utime: 'ns' must be a tuple of two ints")
        atime, mtime = ns
    elif times is not None:
        if type(times) is not tuple or len(times) != 2:
            raise TypeError("utime: 'times' must be either a tuple of two numbers or None")
        for t in times:
            real = hasattr(type(t), "__float__") or hasattr(type(t), "__index__")
            if isinstance(t, (str, bytes)) or not real:
                raise TypeError("must be real number, not %s" % type(t).__name__)
        atime, mtime = (int(t * 1_000_000_000) for t in times)
    else:
        atime = mtime = __import__("time").time_ns()
    if isinstance(path, int):
        full = _fd(path)[0]
        if full.startswith("<"):
            return
    else:
        full = _at(path, dir_fd)
    if not follow_symlinks:
        # The host sets the times of the file a link names, never of the link.
        raise NotImplementedError("utime: follow_symlinks unavailable on this platform")
    _fs(_native.file_stat(full), path)
    _fs(_native.file_utime(full, atime, mtime), path)


def readlink(path, *, dir_fd=None):
    target = _fs(_native.file_readlink(_at(path, dir_fd)), path)
    if isinstance(fspath(path), bytes):
        return target.encode("utf-8", "surrogateescape")
    return target


def symlink(src, dst, target_is_directory=False, *, dir_fd=None):
    _fs(_native.file_symlink(_path(src), _at(dst, dir_fd)), src, dst)


def link(src, dst, *, src_dir_fd=None, dst_dir_fd=None, follow_symlinks=True):
    old = _at(src, src_dir_fd)
    if follow_symlinks:
        old = _resolve(old)
    _fs(_native.file_link(old, _at(dst, dst_dir_fd)), src, dst)


def _resolve(full):
    # Follow links as the kernel does, up to its 40 before ELOOP.
    for _ in range(40):
        t = _native.file_lstat(full)
        if type(t) is int or not t[4]:
            return full
        target = _native.file_readlink(full)
        if type(target) is int:
            return full
        if not target.startswith("/"):
            target = full.rsplit("/", 1)[0] + "/" + target
        full = _abspath(target)
    raise OSError(40, "Too many levels of symbolic links", full)


# File descriptors: [full path, position, flags] by number.
_fds = {}
_next_fd = [3]


def _fd(fd):
    _fd_arg(fd)
    f = _fds.get(fd)
    if f is None:
        raise OSError(9, "Bad file descriptor")
    return f


def _fd_arg(fd):
    # A descriptor is an int, and a bool works but warns, as CPython's converter does.
    if not isinstance(fd, int):
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(fd).__name__)
    if isinstance(fd, bool):
        import warnings
        warnings.warn("bool is used as a file descriptor", RuntimeWarning, stacklevel=3)


# Descriptors that a child inherits, and those set not to block, by number.
_inheritable = {0, 1, 2}
_nonblocking = set()


def _new_fd(entry):
    fd = _next_fd[0]
    while fd in _fds:
        fd += 1
    _next_fd[0] = fd + 1
    _fds[fd] = entry
    return fd


class _Pipe:
    """The bytes written to a pipe and not yet read, with the count of open ends of each kind."""

    __slots__ = ("data", "readers", "writers")

    def __init__(self):
        self.data = bytearray()
        self.readers = 1
        self.writers = 1


# Pipe ends by descriptor: [pipe, is the write end, blocking].
_pipes = {}
# The bytes a pipe holds before a non-blocking write stops short, as on Linux. A blocking
# write never stops, since no reader runs while the writer waits.
_PIPE_SIZE = 65536


def pipe():
    """A pipe within the run. A read of an empty pipe whose writer is open raises
    BlockingIOError, since no other thread or process runs to write to it."""
    p = _Pipe()
    r = _new_fd(["<pipe>", 0, O_RDONLY, False])
    w = _new_fd(["<pipe>", 0, O_WRONLY, False])
    _pipes[r] = [p, False, True]
    _pipes[w] = [p, True, True]
    return r, w


def pipe2(flags, /):
    r, w = pipe()
    if flags & O_NONBLOCK:
        _pipes[r][2] = False
        _pipes[w][2] = False
    return r, w


def _pipe_read(end, n):
    p = end[0]
    if end[1]:
        raise OSError(9, "Bad file descriptor")
    if not p.data and p.writers:
        _run_readers_of(p)
    if not p.data:
        if p.writers == 0:
            return b""
        raise BlockingIOError(11, "Resource temporarily unavailable")
    if n < 0:
        n = len(p.data)
    out = bytes(p.data[:n])
    del p.data[:n]
    return out


def _pipe_write(end, b):
    p = end[0]
    if not end[1]:
        raise OSError(9, "Bad file descriptor")
    if p.readers == 0:
        raise BrokenPipeError(32, "Broken pipe")
    if not end[2]:
        room = _PIPE_SIZE - len(p.data)
        if room <= 0 and len(b):
            raise BlockingIOError(11, "Resource temporarily unavailable")
        b = b[:room]
    p.data += b
    return len(b)


def open(path, flags, mode=0o777, *, dir_fd=None):
    p = path
    full = _at(p, dir_fd)
    if full == "/dev/null":
        return _new_fd(["<null>", 0, flags, False])
    if full == "/dev/tty":
        # A run has no controlling terminal, as a process that a daemon starts.
        raise OSError(6, "No such device or address", p)
    if full == _EXECUTABLE:
        if flags & O_ACCMODE != O_RDONLY:
            raise PermissionError(13, "Permission denied", p)
        return _new_fd(["<null>", 0, flags, False])
    t = _native.file_stat(full)
    exists = type(t) is not int
    if exists and flags & O_CREAT and flags & O_EXCL:
        raise FileExistsError(17, "File exists", p)
    if exists and t[0]:
        if flags & O_ACCMODE != O_RDONLY:
            raise IsADirectoryError(21, "Is a directory", p)
        # Opening a directory needs the right to read it, which the host checks by listing it.
        _fs(_native.file_list(full), p)
    elif not exists:
        if not flags & O_CREAT:
            raise FileNotFoundError(2, "No such file or directory", p)
        _fs(_native.file_write(full, b"", False), p)
        _native.wrote(full)
        _create_mode(full, mode)
    elif flags & O_TRUNC and flags & O_ACCMODE != O_RDONLY:
        _fs(_native.file_write(full, b"", False), p)
        _native.wrote(full)
    fd = _new_fd([full, 0, flags, exists and t[0]])
    if flags & O_NONBLOCK:
        _nonblocking.add(fd)
    return fd


def close(fd):
    if fd in (0, 1, 2) and fd not in _fds:
        return
    _fd(fd)
    end = _pipes.pop(fd, None)
    if end is not None:
        if end[1]:
            end[0].writers -= 1
        else:
            end[0].readers -= 1
    del _fds[fd]
    _inheritable.discard(fd)
    _nonblocking.discard(fd)
    if 2 < fd < _next_fd[0]:
        _next_fd[0] = fd


def closerange(lo, hi):
    for fd in list(_fds):
        if lo <= fd < hi:
            close(fd)


def _data(f):
    if f[3]:
        raise IsADirectoryError(21, "Is a directory")
    if len(f) > 4:
        return bytes(f[4])
    return _fs(_native.file_read(f[0]), f[0])


def _store(f, data, append):
    """Write `data` to the entry's file, at its end when `append`, else in its place."""
    if len(f) > 4:
        if not append:
            del f[4][:]
        f[4] += data
        return
    _fs(_native.file_write(f[0], data, append), f[0])
    _native.wrote(f[0])


def read(fd, n):
    if fd == 0 and 0 not in _fds or _fds.get(fd, (None,))[0] == "<stdin>":
        if not _stdin:
            _stdin.append(_native.read_stdin(False, -1, True))
        out = _stdin[0][:n] if n >= 0 else _stdin[0]
        _stdin[0] = _stdin[0][len(out):]
        return out
    f = _fd(fd)
    if f[0] == "<null>":
        return b""
    if fd in _pipes:
        return _pipe_read(_pipes[fd], n)
    if f[2] & O_ACCMODE == O_WRONLY:
        raise OSError(9, "Bad file descriptor")
    if f[3]:
        raise IsADirectoryError(21, "Is a directory")
    if len(f) > 4:
        # An unlinked descriptor reads the bytes its entry keeps.
        data = f[4]
        out = bytes(data[f[1]:f[1] + n] if n >= 0 else data[f[1]:])
    else:
        # The host reads only the range, so many small reads of a large file stay linear.
        out = _fs(_native.file_read(f[0], f[1], n if n >= 0 else -1), f[0])
    f[1] += len(out)
    return out


def readinto(fd, buffer):
    m = memoryview(buffer).cast("B")
    data = read(fd, len(m))
    m[:len(data)] = data
    return len(data)


def write(fd, b):
    b = bytes(b)
    std = _STD.index(_fds[fd][0]) if fd in _fds and _fds[fd][0] in _STD else fd if fd in (1, 2) and fd not in _fds else 0
    if std in (1, 2):
        _native.write(std, b.decode("utf-8", "surrogateescape"))
        return len(b)
    f = _fd(fd)
    if f[0] == "<null>":
        return len(b)
    if fd in _pipes:
        return _pipe_write(_pipes[fd], b)
    if f[2] & O_ACCMODE == O_RDONLY:
        raise OSError(9, "Bad file descriptor")
    # A write at the end appends after a stat, without reading the file. An unlinked
    # descriptor keeps its bytes in its entry.
    size = len(f[4]) if len(f) > 4 else _fs(_native.file_stat(f[0]), f[0])[1]
    if f[2] & O_APPEND or f[1] == size:
        _store(f, b, True)
        f[1] = size + len(b)
    elif len(f) <= 4 and _fs(_native.file_write_at(f[0], f[1], b), f[0]) is None:
        _native.wrote(f[0])
        f[1] += len(b)
    else:
        data = _data(f)
        if f[1] > len(data):
            data = data + b"\0" * (f[1] - len(data))
        _store(f, data[:f[1]] + b + data[f[1] + len(b):], False)
        f[1] += len(b)
    return len(b)


def lseek(fd, pos, how):
    f = _fd(fd)
    if f[0] == "<null>":
        return 0
    if fd in _pipes:
        raise OSError(29, "Illegal seek")
    if how == SEEK_SET:
        new = pos
    elif how == SEEK_CUR:
        new = f[1] + pos
    elif how == SEEK_END:
        new = (len(f[4]) if len(f) > 4 else _fs(_native.file_stat(f[0]), f[0])[1]) + pos
    else:
        raise OSError(22, "Invalid argument")
    if new < 0:
        raise OSError(22, "Invalid argument")
    f[1] = new
    return new


def pread(fd, n, offset, /):
    """Read at `offset` and leave the descriptor's position where it was."""
    return _at_offset(fd, offset, read, n)


def pwrite(fd, data, offset, /):
    """Write at `offset` and leave the descriptor's position where it was."""
    return _at_offset(fd, offset, write, data)


def _at_offset(fd, offset, op, arg):
    f = _fd(fd)
    if fd in _pipes:
        raise OSError(29, "Illegal seek")
    if offset < 0:
        raise OSError(22, "Invalid argument")
    pos = f[1]
    f[1] = offset
    try:
        return op(fd, arg)
    finally:
        f[1] = pos


def sync():
    """Return at once: the host stores each write when it happens, so none waits."""


def ftruncate(fd, length):
    f = _fd(fd)
    if fd in _pipes:
        raise OSError(22, "Invalid argument")
    data = _data(f)
    _store(f, data[:length] + b"\0" * max(0, length - len(data)), False)


def truncate(path, length):
    if isinstance(path, int):
        return ftruncate(path, length)
    fd = open(path, O_WRONLY)
    try:
        ftruncate(fd, length)
    finally:
        close(fd)


def fstat(fd):
    if fd in (0, 1, 2) and fd not in _fds or _fds.get(fd, (None,))[0] in ("<null>",) + _STD:
        return stat_result((0o020620, 0, 0, 1, 0, 0, 0, 0, 0, 0))
    if fd in _pipes:
        _fd(fd)
        return stat_result((0o010600, 0, 0, 1, 0, 0, len(_pipes[fd][0].data), 0, 0, 0))
    f = _fd(fd)
    if len(f) > 4:
        return stat_result((0o100600, 0, 0, 0, 0, 0, len(f[4]), 0, 0, 0))
    return _stat(_fs(_native.file_stat(f[0]), f[0]), f[0])


def isatty(fd):
    return False


def fsync(fd):
    _fd(fd)


# The entries that stand for the run's own stdin, stdout and stderr when another descriptor
# refers to them.
_STD = ("<stdin>", "<stdout>", "<stderr>")


def _entry(fd):
    if fd in (0, 1, 2) and fd not in _fds:
        return [_STD[fd], 0, O_RDWR, False]
    return list(_fd(fd))


def dup(fd):
    f = _entry(fd)
    new = _next_fd[0]
    while new in _fds:
        new += 1
    _next_fd[0] = new + 1
    _fds[new] = f
    end = _pipes.get(fd)
    if end is not None:
        _pipes[new] = list(end)
        if end[1]:
            end[0].writers += 1
        else:
            end[0].readers += 1
    return new


def dup2(fd, fd2, inheritable=True):
    """Make `fd2` refer to what `fd` refers to, closing it first. Pointing 0, 1 or 2 back at
    the run's own stream restores it."""
    _fd_arg(fd2)
    if fd < 0 or fd2 < 0:
        raise OSError(9, "Bad file descriptor")
    f = _entry(fd)
    if inheritable:
        _inheritable.add(fd2)
    else:
        _inheritable.discard(fd2)
    if fd == fd2:
        return fd2
    if fd2 in _fds or fd2 > 2:
        try:
            close(fd2)
        except OSError:
            pass
    if f[0] == _STD[fd2] if fd2 < 3 else False:
        return fd2
    _fds[fd2] = f
    end = _pipes.get(fd)
    if end is not None:
        _pipes[fd2] = list(end)
        if end[1]:
            end[0].writers += 1
        else:
            end[0].readers += 1
    return fd2


def _known(fd):
    if fd not in (0, 1, 2) or fd in _fds:
        # A socket's descriptor lives in `_socket`'s table, not in the files' table.
        _fd_arg(fd)
        sock = _sys.modules.get("_socket")
        if sock is not None and fd in sock._meta:
            return
        _fd(fd)


def get_inheritable(fd):
    _known(fd)
    return fd in _inheritable


def set_inheritable(fd, inheritable):
    _known(fd)
    if inheritable:
        _inheritable.add(fd)
    else:
        _inheritable.discard(fd)


def get_blocking(fd):
    _known(fd)
    end = _pipes.get(fd)
    return fd not in _nonblocking if end is None else end[2]


def set_blocking(fd, blocking):
    _known(fd)
    end = _pipes.get(fd)
    if end is not None:
        end[2] = bool(blocking)
    elif blocking:
        _nonblocking.discard(fd)
    else:
        _nonblocking.add(fd)


def device_encoding(fd):
    return None


def get_terminal_size(fd=1):
    raise OSError(25, "Inappropriate ioctl for device")


def strerror(code):
    import errno
    return errno._messages.get(code, "Unknown error %d" % code)


def getpid():
    return 1


def getppid():
    return 0


def getuid():
    return 0


geteuid = getgid = getegid = getuid


def getlogin():
    return "zembed"


def umask(mask):
    old = _native.umask[0]
    _native.umask[0] = mask & 0o777
    return old


def _create_mode(full, mode):
    """Give a new entry `mode` less the umask, as creation does. A host without modes keeps
    its own."""
    want = mode & ~_native.umask[0] & 0o7777
    t = _native.file_stat(full)
    if type(t) is not int and t[3] & 0o7777 != want:
        _native.file_chmod(full, want)


def cpu_count():
    return 1


def process_cpu_count():
    return 1


def urandom(n):
    return bytes(_native.urandom(n)) if hasattr(_native, "urandom") else bytes(n)


def _structseq(name, fields):
    """A struct sequence type of `posix`, as CPython's `PyStructSequence` builds them."""
    n = len(fields)

    def __new__(cls, seq, dict=None):
        seq = tuple(seq)
        if len(seq) != n:
            raise TypeError("os.%s() takes a %d-sequence (%d-sequence given)" % (name, n, len(seq)))
        return tuple.__new__(cls, seq)

    def __repr__(self):
        return "posix.%s(%s)" % (name, ", ".join("%s=%r" % (f, v) for f, v in zip(fields, self)))

    def __reduce__(self):
        return (type(self), (tuple(self),))

    ns = {"__new__": __new__, "__repr__": __repr__, "__reduce__": __reduce__, "__slots__": (),
          "__module__": "posix", "n_sequence_fields": n, "n_fields": n, "n_unnamed_fields": 0,
          "__match_args__": fields}
    for i, f in enumerate(fields):
        ns[f] = property(lambda self, i=i: self[i])
    return type(name, (tuple,), ns)


uname_result = _structseq("uname_result", ("sysname", "nodename", "release", "version", "machine"))
times_result = _structseq("times_result", ("user", "system", "children_user", "children_system",
                                           "elapsed"))


def uname():
    return uname_result(("Linux", "zembed", "6.0.0", "#1", "x86_64"))


def times():
    return times_result((0.0, 0.0, 0.0, 0.0, 0.0))


def _exit(status):
    raise SystemExit(status)


def fsencode(p):
    return p.encode("utf-8", "surrogateescape") if isinstance(p, str) else p


def register_at_fork(*, before=None, after_in_child=None, after_in_parent=None):
    pass


def waitstatus_to_exitcode(status):
    return status >> 8


def system(command):
    raise PermissionError(1, "Operation not permitted: the sandbox runs commands through tools.sh.exec")


def _env_name(key):
    key = fsencode(key)
    if not key or b"=" in key:
        raise ValueError("illegal environment variable name")
    if b"\0" in key:
        raise ValueError("embedded null byte")
    return key


def putenv(key, value):
    value = fsencode(value)
    if b"\0" in value:
        raise ValueError("embedded null byte")
    _process_env[_env_name(key)] = value


def unsetenv(key):
    _process_env.pop(_env_name(key), None)


def _create_environ():
    """The process environment as it stands, which `os.reload_environ` reads."""
    return dict(_process_env)

# Constants generated from CPython 3.15's `posix` on x86_64 Linux.
AT_NO_AUTOMOUNT = 2048
CLD_CONTINUED = 6
CLD_DUMPED = 3
CLD_EXITED = 1
CLD_KILLED = 2
CLD_STOPPED = 5
CLD_TRAPPED = 4
CLONE_FILES = 1024
CLONE_FS = 512
CLONE_NEWCGROUP = 33554432
CLONE_NEWIPC = 134217728
CLONE_NEWNET = 1073741824
CLONE_NEWNS = 131072
CLONE_NEWPID = 536870912
CLONE_NEWTIME = 128
CLONE_NEWUSER = 268435456
CLONE_NEWUTS = 67108864
CLONE_SIGHAND = 2048
CLONE_SYSVSEM = 262144
CLONE_THREAD = 65536
CLONE_VM = 256
EFD_CLOEXEC = 524288
EFD_NONBLOCK = 2048
EFD_SEMAPHORE = 1
EX_CANTCREAT = 73
EX_CONFIG = 78
EX_DATAERR = 65
EX_IOERR = 74
EX_NOHOST = 68
EX_NOINPUT = 66
EX_NOPERM = 77
EX_NOUSER = 67
EX_OSERR = 71
EX_OSFILE = 72
EX_PROTOCOL = 76
EX_SOFTWARE = 70
EX_TEMPFAIL = 75
EX_UNAVAILABLE = 69
EX_USAGE = 64
F_LOCK = 1
F_TEST = 3
F_TLOCK = 2
F_ULOCK = 0
GRND_NONBLOCK = 1
GRND_RANDOM = 2
MFD_ALLOW_SEALING = 2
MFD_CLOEXEC = 1
MFD_HUGETLB = 4
MFD_HUGE_16GB = 2281701376
MFD_HUGE_16MB = 1610612736
MFD_HUGE_1GB = 2013265920
MFD_HUGE_1MB = 1342177280
MFD_HUGE_256MB = 1879048192
MFD_HUGE_2GB = 2080374784
MFD_HUGE_2MB = 1409286144
MFD_HUGE_32MB = 1677721600
MFD_HUGE_512KB = 1275068416
MFD_HUGE_512MB = 1946157056
MFD_HUGE_64KB = 1073741824
MFD_HUGE_8MB = 1543503872
MFD_HUGE_MASK = 63
MFD_HUGE_SHIFT = 26
NGROUPS_MAX = 65536
NODEV = -1
O_ASYNC = 8192
O_DIRECT = 16384
O_DSYNC = 4096
O_FSYNC = 1052672
O_LARGEFILE = 0
O_NDELAY = 2048
O_NOATIME = 262144
O_PATH = 2097152
O_RSYNC = 1052672
O_SYNC = 1052672
O_TMPFILE = 4259840
POSIX_FADV_DONTNEED = 4
POSIX_FADV_NOREUSE = 5
POSIX_FADV_NORMAL = 0
POSIX_FADV_RANDOM = 1
POSIX_FADV_SEQUENTIAL = 2
POSIX_FADV_WILLNEED = 3
POSIX_SPAWN_CLOSE = 1
POSIX_SPAWN_DUP2 = 2
POSIX_SPAWN_OPEN = 0
PRIO_PGRP = 1
PRIO_PROCESS = 0
PRIO_USER = 2
P_ALL = 0
P_PGID = 2
P_PID = 1
P_PIDFD = 3
RTLD_DEEPBIND = 8
RTLD_GLOBAL = 256
RTLD_LAZY = 1
RTLD_LOCAL = 0
RTLD_NODELETE = 4096
RTLD_NOLOAD = 4
RTLD_NOW = 2
SCHED_BATCH = 3
SCHED_DEADLINE = 6
SCHED_FIFO = 1
SCHED_IDLE = 5
SCHED_NORMAL = 0
SCHED_OTHER = 0
SCHED_RESET_ON_FORK = 1073741824
SCHED_RR = 2
SEEK_DATA = 3
SEEK_HOLE = 4
SPLICE_F_MORE = 4
SPLICE_F_MOVE = 1
SPLICE_F_NONBLOCK = 2
ST_APPEND = 256
ST_MANDLOCK = 64
ST_NOATIME = 1024
ST_NODEV = 4
ST_NODIRATIME = 2048
ST_NOEXEC = 8
ST_NOSUID = 2
ST_RDONLY = 1
ST_RELATIME = 4096
ST_SYNCHRONOUS = 16
ST_WRITE = 128
TFD_CLOEXEC = 524288
TFD_NONBLOCK = 2048
TFD_TIMER_ABSTIME = 1
TMP_MAX = 238328
WCONTINUED = 8
WEXITED = 4
WNOHANG = 1
WNOWAIT = 16777216
WSTOPPED = 2
WUNTRACED = 2
XATTR_CREATE = 1
XATTR_REPLACE = 2
XATTR_SIZE_MAX = 65536
confstr_names = {'CS_GNU_LIBC_VERSION': 2, 'CS_GNU_LIBPTHREAD_VERSION': 3, 'CS_LFS64_CFLAGS': 1004, 'CS_LFS64_LDFLAGS': 1005, 'CS_LFS64_LIBS': 1006, 'CS_LFS64_LINTFLAGS': 1007, 'CS_LFS_CFLAGS': 1000, 'CS_LFS_LDFLAGS': 1001, 'CS_LFS_LIBS': 1002, 'CS_LFS_LINTFLAGS': 1003, 'CS_PATH': 0, 'CS_XBS5_ILP32_OFF32_CFLAGS': 1100, 'CS_XBS5_ILP32_OFF32_LDFLAGS': 1101, 'CS_XBS5_ILP32_OFF32_LIBS': 1102, 'CS_XBS5_ILP32_OFF32_LINTFLAGS': 1103, 'CS_XBS5_ILP32_OFFBIG_CFLAGS': 1104, 'CS_XBS5_ILP32_OFFBIG_LDFLAGS': 1105, 'CS_XBS5_ILP32_OFFBIG_LIBS': 1106, 'CS_XBS5_ILP32_OFFBIG_LINTFLAGS': 1107, 'CS_XBS5_LP64_OFF64_CFLAGS': 1108, 'CS_XBS5_LP64_OFF64_LDFLAGS': 1109, 'CS_XBS5_LP64_OFF64_LIBS': 1110, 'CS_XBS5_LP64_OFF64_LINTFLAGS': 1111, 'CS_XBS5_LPBIG_OFFBIG_CFLAGS': 1112, 'CS_XBS5_LPBIG_OFFBIG_LDFLAGS': 1113, 'CS_XBS5_LPBIG_OFFBIG_LIBS': 1114, 'CS_XBS5_LPBIG_OFFBIG_LINTFLAGS': 1115}
pathconf_names = {'PC_ASYNC_IO': 10, 'PC_CHOWN_RESTRICTED': 6, 'PC_FILESIZEBITS': 13, 'PC_LINK_MAX': 0, 'PC_MAX_CANON': 1, 'PC_MAX_INPUT': 2, 'PC_NAME_MAX': 3, 'PC_NO_TRUNC': 7, 'PC_PATH_MAX': 4, 'PC_PIPE_BUF': 5, 'PC_PRIO_IO': 11, 'PC_SOCK_MAXBUF': 12, 'PC_SYNC_IO': 9, 'PC_VDISABLE': 8, 'PC_ALLOC_SIZE_MIN': 18, 'PC_REC_INCR_XFER_SIZE': 14, 'PC_REC_MAX_XFER_SIZE': 15, 'PC_REC_MIN_XFER_SIZE': 16, 'PC_REC_XFER_ALIGN': 17, 'PC_SYMLINK_MAX': 19}
sysconf_names = {'SC_2_CHAR_TERM': 95, 'SC_2_C_BIND': 47, 'SC_2_C_DEV': 48, 'SC_2_C_VERSION': 96, 'SC_2_FORT_DEV': 49, 'SC_2_FORT_RUN': 50, 'SC_2_LOCALEDEF': 52, 'SC_2_SW_DEV': 51, 'SC_2_UPE': 97, 'SC_2_VERSION': 46, 'SC_AIO_LISTIO_MAX': 23, 'SC_AIO_MAX': 24, 'SC_AIO_PRIO_DELTA_MAX': 25, 'SC_ARG_MAX': 0, 'SC_ASYNCHRONOUS_IO': 12, 'SC_ATEXIT_MAX': 87, 'SC_AVPHYS_PAGES': 86, 'SC_BC_BASE_MAX': 36, 'SC_BC_DIM_MAX': 37, 'SC_BC_SCALE_MAX': 38, 'SC_BC_STRING_MAX': 39, 'SC_CHARCLASS_NAME_MAX': 45, 'SC_CHAR_BIT': 101, 'SC_CHAR_MAX': 102, 'SC_CHAR_MIN': 103, 'SC_CHILD_MAX': 1, 'SC_CLK_TCK': 2, 'SC_COLL_WEIGHTS_MAX': 40, 'SC_DELAYTIMER_MAX': 26, 'SC_EQUIV_CLASS_MAX': 41, 'SC_EXPR_NEST_MAX': 42, 'SC_FSYNC': 15, 'SC_GETGR_R_SIZE_MAX': 69, 'SC_GETPW_R_SIZE_MAX': 70, 'SC_INT_MAX': 104, 'SC_INT_MIN': 105, 'SC_IOV_MAX': 60, 'SC_JOB_CONTROL': 7, 'SC_LINE_MAX': 43, 'SC_LOGIN_NAME_MAX': 71, 'SC_LONG_BIT': 106, 'SC_MAPPED_FILES': 16, 'SC_MB_LEN_MAX': 108, 'SC_MEMLOCK': 17, 'SC_MEMLOCK_RANGE': 18, 'SC_MEMORY_PROTECTION': 19, 'SC_MESSAGE_PASSING': 20, 'SC_MQ_OPEN_MAX': 27, 'SC_MQ_PRIO_MAX': 28, 'SC_NGROUPS_MAX': 3, 'SC_NL_ARGMAX': 119, 'SC_NL_LANGMAX': 120, 'SC_NL_MSGMAX': 121, 'SC_NL_NMAX': 122, 'SC_NL_SETMAX': 123, 'SC_NL_TEXTMAX': 124, 'SC_NPROCESSORS_CONF': 83, 'SC_NPROCESSORS_ONLN': 84, 'SC_NZERO': 109, 'SC_OPEN_MAX': 4, 'SC_PAGESIZE': 30, 'SC_PAGE_SIZE': 30, 'SC_PASS_MAX': 88, 'SC_PHYS_PAGES': 85, 'SC_PII': 53, 'SC_PII_INTERNET': 56, 'SC_PII_INTERNET_DGRAM': 62, 'SC_PII_INTERNET_STREAM': 61, 'SC_PII_OSI': 57, 'SC_PII_OSI_CLTS': 64, 'SC_PII_OSI_COTS': 63, 'SC_PII_OSI_M': 65, 'SC_PII_SOCKET': 55, 'SC_PII_XTI': 54, 'SC_POLL': 58, 'SC_PRIORITIZED_IO': 13, 'SC_PRIORITY_SCHEDULING': 10, 'SC_REALTIME_SIGNALS': 9, 'SC_RE_DUP_MAX': 44, 'SC_RTSIG_MAX': 31, 'SC_SAVED_IDS': 8, 'SC_SCHAR_MAX': 111, 'SC_SCHAR_MIN': 112, 'SC_SELECT': 59, 'SC_SEMAPHORES': 21, 'SC_SEM_NSEMS_MAX': 32, 'SC_SEM_VALUE_MAX': 33, 'SC_SHARED_MEMORY_OBJECTS': 22, 'SC_SHRT_MAX': 113, 'SC_SHRT_MIN': 114, 'SC_SIGQUEUE_MAX': 34, 'SC_SSIZE_MAX': 110, 'SC_STREAM_MAX': 5, 'SC_SYNCHRONIZED_IO': 14, 'SC_THREADS': 67, 'SC_THREAD_ATTR_STACKADDR': 77, 'SC_THREAD_ATTR_STACKSIZE': 78, 'SC_THREAD_DESTRUCTOR_ITERATIONS': 73, 'SC_THREAD_KEYS_MAX': 74, 'SC_THREAD_PRIORITY_SCHEDULING': 79, 'SC_THREAD_PRIO_INHERIT': 80, 'SC_THREAD_PRIO_PROTECT': 81, 'SC_THREAD_PROCESS_SHARED': 82, 'SC_THREAD_SAFE_FUNCTIONS': 68, 'SC_THREAD_STACK_MIN': 75, 'SC_THREAD_THREADS_MAX': 76, 'SC_TIMERS': 11, 'SC_TIMER_MAX': 35, 'SC_TTY_NAME_MAX': 72, 'SC_TZNAME_MAX': 6, 'SC_T_IOV_MAX': 66, 'SC_UCHAR_MAX': 115, 'SC_UINT_MAX': 116, 'SC_UIO_MAXIOV': 60, 'SC_ULONG_MAX': 117, 'SC_USHRT_MAX': 118, 'SC_VERSION': 29, 'SC_WORD_BIT': 107, 'SC_XBS5_ILP32_OFF32': 125, 'SC_XBS5_ILP32_OFFBIG': 126, 'SC_XBS5_LP64_OFF64': 127, 'SC_XBS5_LPBIG_OFFBIG': 128, 'SC_XOPEN_CRYPT': 92, 'SC_XOPEN_ENH_I18N': 93, 'SC_XOPEN_LEGACY': 129, 'SC_XOPEN_REALTIME': 130, 'SC_XOPEN_REALTIME_THREADS': 131, 'SC_XOPEN_SHM': 94, 'SC_XOPEN_UNIX': 91, 'SC_XOPEN_VERSION': 89, 'SC_XOPEN_XCU_VERSION': 90, 'SC_XOPEN_XPG2': 98, 'SC_XOPEN_XPG3': 99, 'SC_XOPEN_XPG4': 100}


# Wait status decoding follows glibc's `<bits/waitstatus.h>` bit layout.
def WCOREDUMP(status):
    return bool(status & 0x80)


def WIFCONTINUED(status):
    return status == 0xFFFF


def WIFSTOPPED(status):
    return (status & 0xFF) == 0x7F


def WIFSIGNALED(status):
    signal = status & 0x7F
    return signal != 0 and signal != 0x7F


def WIFEXITED(status):
    return (status & 0x7F) == 0


def WEXITSTATUS(status):
    return (status >> 8) & 0xFF


def WTERMSIG(status):
    return status & 0x7F


def WSTOPSIG(status):
    return (status >> 8) & 0xFF


def waitstatus_to_exitcode(status):
    if WIFEXITED(status):
        return WEXITSTATUS(status)
    if WIFSIGNALED(status):
        return -WTERMSIG(status)
    raise ValueError("invalid wait status: %d" % status)


# Child processes: nested runs of the interpreter that `_posixsubprocess.fork_exec` starts.
# A child runs when its parent first waits for it, reads one of its empty pipes, or selects
# on them, with the bytes written to its stdin by then, and delivers its output at once.
_procs = {}
_next_pid = [100]


class _Proc:
    __slots__ = ("argv", "cwd", "env", "fds", "status", "running")

    def __init__(self, argv, cwd, env, fds):
        self.argv = argv
        self.cwd = cwd
        self.env = env
        self.fds = fds
        self.status = None
        # Another thread preempted this child's run, which ends before it is waited for.
        self.running = False


def _spawn(argv, cwd, env, stdin, stdout, stderr):
    """Record a child that reads `stdin` and writes `stdout` and `stderr`, each a descriptor or
    -1 for the parent's own. The child holds its ends open until it runs."""
    fds = [dup(fd) if fd > 2 else fd for fd in (stdin, stdout, stderr)]
    if stderr == stdout and stdout > 2:
        close(fds[2])
        fds[2] = fds[1]
    pid = _next_pid[0]
    _next_pid[0] += 1
    _procs[pid] = _Proc(argv, cwd, env, fds)
    return pid


def _child_input(fd):
    if fd < 0 or fd == 0:
        return b""
    end = _pipes.get(fd)
    if end is not None:
        data = bytes(end[0].data)
        end[0].data.clear()
        return data
    out = bytearray()
    while True:
        chunk = read(fd, 1 << 16)
        if not chunk:
            return bytes(out)
        out += chunk


def _deliver(fd, data, own):
    if not data:
        return
    if fd < 0:
        write(own, data)
    elif fd in (1, 2):
        write(fd, data)
    else:
        end = _pipes.get(fd)
        if end is not None and end[0].readers == 0:
            return
        write(fd, data)


def _run(proc):
    if proc.status is not None:
        return
    if proc.running:
        import _thread
        _thread._wait(lambda: proc.status is not None)
        return
    proc.running = True
    stdin, stdout, stderr = proc.fds
    merge = stderr == stdout and stdout > 2
    path = [p for p in __import__("sys").path if isinstance(p, str)]
    code, out, err = _native.run_python(proc.argv, proc.cwd, proc.env, _child_input(stdin), merge, path)
    if proc.status is not None:
        # A kill during the run closed the child's descriptors and dropped its output.
        return
    _deliver(stdout, out, 1)
    if not merge:
        _deliver(stderr, err, 2)
    for fd in set(proc.fds):
        if fd > 2:
            close(fd)
    proc.status = -code if code < 0 else (code & 0xFF) << 8


def _run_consumers_of(pipe):
    """Run the pending children that read `pipe` as their stdin."""
    for proc in list(_procs.values()):
        if proc.status is None and _pipes.get(proc.fds[0], (None,))[0] is pipe:
            _run(proc)


def _run_readers_of(pipe):
    """Run the pending children that write to `pipe`."""
    for proc in list(_procs.values()):
        if proc.status is None and any(_pipes.get(f, (None,))[0] is pipe for f in proc.fds[1:] if f > 2):
            _run(proc)


def waitpid(pid, options):
    if pid == -1:
        pending = [p for p in _procs if _procs[p].status is not None] or list(_procs)
        if not pending:
            raise ChildProcessError(10, "No child processes")
        pid = pending[0]
    proc = _procs.get(pid)
    if proc is None:
        raise ChildProcessError(10, "No child processes")
    _run(proc)
    del _procs[pid]
    return pid, proc.status


def wait():
    return waitpid(-1, 0)


def wait3(options):
    pid, status = waitpid(-1, options)
    return pid, status, None


def wait4(pid, options):
    pid, status = waitpid(pid, options)
    return pid, status, None


class waitid_result(tuple):
    n_sequence_fields = n_fields = 5
    n_unnamed_fields = 0
    __match_args__ = ("si_pid", "si_uid", "si_signo", "si_status", "si_code")

    def __new__(cls, seq):
        seq = tuple(seq)
        if len(seq) != 5:
            raise TypeError("posix.waitid_result() takes a 5-sequence (%d-sequence given)"
                            % len(seq))
        return tuple.__new__(cls, seq)

    def __repr__(self):
        shown = ", ".join("%s=%r" % (f, v) for f, v in zip(self.__match_args__, self))
        return "posix.waitid_result(%s)" % shown

    si_pid = property(lambda self: self[0])
    si_uid = property(lambda self: self[1])
    si_signo = property(lambda self: self[2])
    si_status = property(lambda self: self[3])
    si_code = property(lambda self: self[4])


def waitid(idtype, id, options, /):
    """Wait for a child to exit. The other threads run first while they can, so a parent
    thread writes and closes the child's stdin pipe, or reads its output, before the child
    runs. When none can continue, the child runs with the bytes written so far."""
    if idtype == P_ALL:
        pending = list(_procs)
        if not pending:
            raise ChildProcessError(10, "No child processes")
        id = pending[0]
    elif idtype != P_PID or id not in _procs:
        raise ChildProcessError(10, "No child processes")
    proc = _procs[id]
    if proc.status is None:
        if options & WNOHANG:
            return None
        end = _pipes.get(proc.fds[0])
        import _thread
        while proc.status is None and end is not None and end[0].writers and _thread._pass():
            pass
        _run(proc)
    if not options & WNOWAIT:
        del _procs[id]
    status = proc.status
    if status & 0x7F:
        return waitid_result((id, getuid(), 17, status & 0x7F, CLD_KILLED))
    return waitid_result((id, getuid(), 17, status >> 8, CLD_EXITED))


def kill(pid, sig):
    if pid == getpid() and sig == 0:
        return None
    if pid == getpid():
        # A signal to the run itself runs its handler at once, as `raise_signal` does.
        import _signal
        return _signal.raise_signal(sig)
    proc = _procs.get(pid)
    if proc is None:
        raise ProcessLookupError(3, "No such process")
    if sig != 0 and proc.status is None:
        proc.status = sig & 0x7F
        for fd in set(proc.fds):
            if fd > 2:
                close(fd)


def killpg(pgid, sig):
    raise ProcessLookupError(3, "No such process")


def major(device):
    return ((device >> 8) & 0xFFF) | ((device >> 32) & ~0xFFF)


def minor(device):
    return (device & 0xFF) | ((device >> 12) & ~0xFF)


def makedev(major, minor):
    return ((major & 0xFFF) << 8) | ((major & ~0xFFF) << 32) | (minor & 0xFF) | ((minor & ~0xFF) << 12)


def _named(table, name):
    if isinstance(name, int):
        return name
    if name not in table:
        raise ValueError("unrecognized configuration name")
    return table[name]


# Values a single-CPU Linux host with 4 KiB pages reports.
_sysconf_values = {
    "SC_ARG_MAX": 2097152, "SC_CHILD_MAX": 63405, "SC_CLK_TCK": 100, "SC_NGROUPS_MAX": 65536,
    "SC_OPEN_MAX": 1024, "SC_PAGESIZE": 4096, "SC_PAGE_SIZE": 4096, "SC_NPROCESSORS_CONF": 1,
    "SC_NPROCESSORS_ONLN": 1, "SC_LINE_MAX": 2048, "SC_IOV_MAX": 1024, "SC_HOST_NAME_MAX": 64,
    "SC_LOGIN_NAME_MAX": 256, "SC_PHYS_PAGES": 262144, "SC_MINSIGSTKSZ": 2048,
}


def sysconf(name):
    code = _named(sysconf_names, name)
    for key, value in _sysconf_values.items():
        if sysconf_names.get(key) == code:
            return value
    return -1


def fpathconf(fd, name):
    if isinstance(fd, int):
        _known(fd)
    code = _named(pathconf_names, name)
    if code == pathconf_names["PC_NAME_MAX"]:
        return 255
    if code == pathconf_names["PC_PATH_MAX"]:
        return 4096
    if code == pathconf_names["PC_PIPE_BUF"]:
        return 4096
    return -1


pathconf = fpathconf


def confstr(name):
    code = _named(confstr_names, name)
    if code == confstr_names.get("CS_PATH"):
        return "/bin:/usr/bin"
    return None


def getgroups():
    return [getgid()]


def getgrouplist(user, group):
    return [group]


def getpgrp():
    return getpid()


def getpgid(pid):
    return getpid()


def getsid(pid):
    return getpid()


def getresuid():
    return (0, 0, 0)


getresgid = getresuid


def _refuse(*args, **kwargs):
    raise PermissionError(1, "Operation not permitted")


setuid = seteuid = setgid = setegid = setreuid = setregid = setresuid = setresgid = _refuse
setgroups = initgroups = setpgid = setsid = setpgrp = nice = setpriority = _refuse


def getpriority(which, who):
    return 0


def sched_yield():
    return None


def sched_getaffinity(pid):
    return {0}


def sched_get_priority_min(policy):
    return 0


def sched_get_priority_max(policy):
    return 99 if policy in (1, 2) else 0


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
