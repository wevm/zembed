"""The `_posixsubprocess` module for a runtime that starts no host processes.

`fork_exec` starts `sys.executable`, or a `python` program found along the search path, as a
nested run of the interpreter in the same runtime, which `posix` runs when the parent waits
for it or reads its output. Any other program is absent, so it raises FileNotFoundError, as
`execve` reports a missing file."""

import errno as _errno
import posix as _posix
import sys as _sys


def _is_python(path):
    name = path.rsplit("/", 1)[-1]
    if _sys.executable and path == _sys.executable:
        return True
    return name in ("python", "python3", "python3.%d" % _sys.version_info[1])


def _text(p):
    if not isinstance(p, (str, bytes)):
        p = _posix.fspath(p)
    return p.decode("utf-8", "surrogateescape") if isinstance(p, bytes) else p


def fork_exec(args, executable_list, close_fds, pass_fds, cwd, env, p2cread, p2cwrite,
              c2pread, c2pwrite, errread, errwrite, errpipe_read, errpipe_write, *rest):
    paths = [_text(p) for p in executable_list]
    argv = [_text(a) for a in args]
    if not any(_is_python(p) for p in paths):
        shown = argv[0] if argv else (paths[0] if paths else "")
        raise FileNotFoundError(_errno.ENOENT, "No such file or directory", shown)
    if env is None:
        env = [(k + b"=" + v).decode("utf-8", "surrogateescape")
               for k, v in _posix._process_env.items()]
    else:
        env = [e.decode("utf-8", "surrogateescape") if isinstance(e, bytes) else e for e in env]
    if isinstance(cwd, bytes):
        cwd = cwd.decode("utf-8", "surrogateescape")
    if cwd is not None:
        cwd = _posix._abspath(cwd)
        _posix.stat(cwd)
    return _posix._spawn(argv, cwd, env, p2cread, c2pwrite, errwrite)
