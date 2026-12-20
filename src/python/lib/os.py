"""The operating system interface over the sandbox volume, as CPython's `os` module."""

import _native
import posixpath as path
import sys as _sys
_sys.modules["os.path"] = path
_fs = _native.fs
_abspath = _native.abspath
_fspath = _native.fspath
_cwd = _native.cwd

name = "posix"
sep = "/"
altsep = None
extsep = "."
pathsep = ":"
curdir = "."
pardir = ".."
devnull = "/dev/null"
linesep = "\n"
error = OSError
environ = {k.decode("utf-8", "surrogateescape"): v.decode("utf-8", "surrogateescape") for k, v in _native.spawn_env().items()}
SEEK_SET = 0
SEEK_CUR = 1
SEEK_END = 2


class stat_result:
    def __init__(self, t, full=""):
        self.st_mode = (0o040000 if t[0] else 0o100000) | t[3]
        self.st_size = t[1] if not t[0] else 0
        self.st_mtime_ns = t[2]
        self.st_mtime = t[2] / 1e9
        self.st_atime = self.st_mtime
        self.st_ctime = self.st_mtime
        # The volume has no inode numbers, so a file's is a hash of its full path.
        self.st_ino = hash(full) & 0x7FFF_FFFF_FFFF_FFFF or 1
        self.st_dev = 0
        self.st_nlink = 1
        self.st_uid = 0
        self.st_gid = 0

    def __repr__(self):
        return ("os.stat_result(st_mode=%d, st_ino=%d, st_dev=0, st_nlink=1, st_uid=0, st_gid=0, "
                "st_size=%d, st_atime=%d, st_mtime=%d, st_ctime=%d)"
                % (self.st_mode, self.st_ino, self.st_size, int(self.st_mtime), int(self.st_mtime), int(self.st_mtime)))


def fspath(p):
    if isinstance(p, (str, bytes)):
        return p
    return _fspath(p)


def getenv(key, default=None):
    return environ.get(key, default)


def getcwd():
    return _cwd[0]


def chdir(p):
    full = _abspath(p)
    t = _fs(_native.file_stat(full), p)
    if not t[0]:
        raise NotADirectoryError(20, "Not a directory", p)
    _cwd[0] = full


def stat(p):
    full = _abspath(p)
    return stat_result(_fs(_native.file_stat(full), p), full)


lstat = stat


def listdir(p="."):
    return _fs(_native.file_list(_abspath(p)), p)


class DirEntry:
    def __init__(self, parent, name):
        self.name = name
        self.path = parent + "/" + name if parent != "/" else "/" + name
        if parent == ".":
            self.path = "./" + name
        self._stat = None

    def stat(self):
        if self._stat is None:
            self._stat = stat(self.path)
        return self._stat

    def is_dir(self):
        return bool(self.stat().st_mode & 0o040000)

    def is_file(self):
        return not self.is_dir()

    def is_symlink(self):
        return False

    def __fspath__(self):
        return self.path

    def __repr__(self):
        return "<DirEntry %r>" % self.name


class _Scan:
    def __init__(self, p):
        self._it = iter([DirEntry(p, n) for n in listdir(p)])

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


def scandir(p="."):
    return _Scan(_fspath(p))


def mkdir(p, mode=0o777):
    full = _abspath(p)
    if type(_native.file_stat(full)) is not int:
        raise FileExistsError(17, "File exists", p)
    _fs(_native.file_mkdir(full), p)


def makedirs(p, mode=0o777, exist_ok=False):
    full = _abspath(p)
    t = _native.file_stat(full)
    if type(t) is not int:
        if exist_ok and t[0]:
            return
        raise FileExistsError(17, "File exists", p)
    _fs(_native.file_mkdir(full), p)


def remove(p):
    _fs(_native.file_remove(_abspath(p), False), p)


unlink = remove


def rmdir(p):
    _fs(_native.file_remove(_abspath(p), True), p)


def removedirs(p):
    rmdir(p)


def rename(src, dst):
    _fs(_native.file_rename(_abspath(src), _abspath(dst)), src, dst)


def replace(src, dst):
    full = _abspath(dst)
    t = _native.file_stat(full)
    if type(t) is not int and not t[0]:
        _native.file_remove(full, False)
    rename(src, dst)


def walk(top, topdown=True, onerror=None, followlinks=False):
    top = _fspath(top)
    stack = [top]
    out = []
    while stack:
        d = stack.pop()
        try:
            names = listdir(d)
        except OSError as e:
            if onerror is not None:
                onerror(e)
            continue
        dirs = []
        files = []
        for n in names:
            if path.isdir(path.join(d, n)):
                dirs.append(n)
            else:
                files.append(n)
        if topdown:
            yield d, dirs, files
            for n in reversed(dirs):
                stack.append(path.join(d, n))
        else:
            out.append((d, dirs, files))
            for n in reversed(dirs):
                stack.append(path.join(d, n))
    if not topdown:
        for item in reversed(out):
            yield item


def getpid():
    return 1


def uname():
    """Return an object identifying the current operating system."""
    # The sandbox's fixed identity lives in `posix`, which only this call loads.
    import posix
    return posix.uname()


def cpu_count():
    return 1


def urandom(size, /):
    """Return a bytes object containing random bytes suitable for cryptographic use."""
    # The host supplies the entropy, so the machine reads none of its own.
    data = _native.urandom(size)
    if data is None:
        raise NotImplementedError("os.urandom needs entropy, which this host does not supply")
    return data


def system(command):
    raise NotImplementedError("os.system is not available in the sandbox: call tools.sh.exec")
