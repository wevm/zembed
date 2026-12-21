"""Path operations on POSIX paths, as CPython's `posixpath` (`os.path`)."""

import _native
_fspath = _native.fspath
_abspath = _native.abspath

sep = "/"
curdir = "."
pardir = ".."
extsep = "."
altsep = None
pathsep = ":"
defpath = "/bin:/usr/bin"
devnull = "/dev/null"
supports_unicode_filenames = False


def normcase(s, /):
    return _fspath(s)


def splitdrive(p, /):
    p = _fspath(p)
    return p[:0], p


def splitroot(p, /):
    p = _fspath(p)
    sep = "/" if isinstance(p, str) else b"/"
    empty = p[:0]
    if p[:1] != sep:
        return empty, empty, p
    if p[1:2] != sep or p[2:3] == sep:
        return empty, sep, p[1:]
    # POSIX leaves exactly two leading slashes to the implementation, so they stay.
    return empty, p[:2], p[2:]


def join(a, *p):
    a = _fspath(a)
    out = a
    for b in p:
        b = _fspath(b)
        if b.startswith("/"):
            out = b
        elif not out or out.endswith("/"):
            out += b
        else:
            out += "/" + b
    return out


def split(p):
    p = _fspath(p)
    i = p.rfind("/") + 1
    head, tail = p[:i], p[i:]
    if head and head != "/" * len(head):
        head = head.rstrip("/")
    return head, tail


def basename(p):
    return split(p)[1]


def dirname(p):
    return split(p)[0]


def splitext(p):
    p = _fspath(p)
    s = p.rfind("/")
    d = p.rfind(".")
    if d > s:
        f = s + 1
        while f < d:
            if p[f] != ".":
                return p[:d], p[d:]
            f += 1
    return p, ""


def isabs(p):
    return _fspath(p).startswith("/")


def normpath(p):
    p = _fspath(p)
    if p == "":
        return "."
    initial = 1 if p.startswith("/") else 0
    if initial and p.startswith("//") and not p.startswith("///"):
        initial = 2
    out = []
    for part in p.split("/"):
        if part in ("", "."):
            continue
        if part != ".." or (not initial and not out) or (out and out[-1] == ".."):
            out.append(part)
        elif out:
            out.pop()
    p = "/".join(out)
    if initial:
        p = "/" * initial + p
    return p or "."


def abspath(p):
    # Lexical, as CPython's: the machine's own `_abspath` resolves ".." after a missing entry
    # or a link through the host.
    p = _fspath(p)
    if not p.startswith("/"):
        p = join(_native.cwd[0], p)
    return normpath(p)


def realpath(filename, /, *, strict=False):
    return abspath(filename)


def relpath(p, start=None):
    if not p:
        raise ValueError("no path specified")
    a = abspath(p).split("/")
    b = abspath(start if start is not None else ".").split("/")
    a = [x for x in a if x]
    b = [x for x in b if x]
    i = 0
    while i < len(a) and i < len(b) and a[i] == b[i]:
        i += 1
    rel = [".."] * (len(b) - i) + a[i:]
    return "/".join(rel) if rel else "."


def _stat(p):
    t = _native.file_stat(_abspath(p))
    return None if type(t) is int else t


def exists(p):
    return _stat(p) is not None


lexists = exists


def isdir(p):
    t = _stat(p)
    return t is not None and t[0]


def isfile(p):
    t = _stat(p)
    return t is not None and not t[0]


def islink(p):
    return False


def getsize(p):
    import os
    return os.stat(p).st_size


def getmtime(p):
    import os
    return os.stat(p).st_mtime


def getatime(p):
    import os
    return os.stat(p).st_atime


def getctime(p):
    import os
    return os.stat(p).st_ctime


def ismount(p):
    return abspath(p) == "/"


def isjunction(p):
    _fspath(p)
    return False


def isdevdrive(p):
    _fspath(p)
    return False


def samestat(s1, s2, /):
    return s1.st_ino == s2.st_ino and s1.st_dev == s2.st_dev


def samefile(f1, f2, /):
    import os
    return samestat(os.stat(f1), os.stat(f2))


def expandvars(path):
    path = _fspath(path)
    if "$" not in path:
        return path
    import os
    import re

    def repl(m):
        name = m[1]
        if name.startswith("{"):
            if not name.endswith("}"):
                return m[0]
            name = name[1:-1]
        return os.environ.get(name, m[0])

    return re.sub(r"\$(\w+|\{[^}]*\}?)", repl, path, flags=re.ASCII)


def commonpath(paths):
    paths = tuple(map(_fspath, paths))
    if not paths:
        raise ValueError("commonpath() arg is an empty iterable")
    try:
        absolute, = set(p[:1] == "/" for p in paths)
    except ValueError:
        raise ValueError("Can't mix absolute and relative paths") from None
    split_paths = [[c for c in p.split("/") if c and c != "."] for p in paths]
    s1 = min(split_paths)
    s2 = max(split_paths)
    common = s1
    for i, c in enumerate(s1):
        if c != s2[i]:
            common = s1[:i]
            break
    return ("/" if absolute else "") + "/".join(common)


def expanduser(p):
    return p


def commonprefix(m):
    if not m:
        return ""
    s1 = min(m)
    s2 = max(m)
    for i, c in enumerate(s1):
        if c != s2[i]:
            return s1[:i]
    return s1
