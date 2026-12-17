"""The `_posixsubprocess` module for a sandbox that starts no host processes.

`fork_exec` raises PermissionError, as a denied grant does, so `subprocess.Popen` fails
before any effect."""

import errno as _errno


def fork_exec(*args):
    raise PermissionError(_errno.EACCES, "the sandbox starts no host processes")
