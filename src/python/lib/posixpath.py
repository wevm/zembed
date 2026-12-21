"""Path operations on POSIX paths, as CPython's `posixpath` (`os.path`)."""

import _native
_fspath = _native.fspath
_abspath = _native.abspath

sep = "/"
curdir = "."
pardir = ".."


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


realpath = abspath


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
