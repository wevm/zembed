"""Fault reports, as CPython's `faulthandler` module.

A runtime has no fatal signals to catch, so enabling only records the state. Dumping a
traceback writes the current Python stack.
"""
import sys

_enabled = False


def enable(file=None, all_threads=True, c_stack=True):
    global _enabled
    _enabled = True


def disable():
    global _enabled
    was = _enabled
    _enabled = False
    return was


def is_enabled():
    return _enabled


def _write_stack(file, frame):
    if file is None:
        file = sys.stderr
    lines = ["Stack (most recent call first):\n"]
    while frame is not None:
        code = frame.f_code
        lines.append('  File "%s", line %d in %s\n' % (code.co_filename, frame.f_lineno, code.co_name))
        frame = frame.f_back
    if isinstance(file, int):
        import os
        os.write(file, "".join(lines).encode())
    else:
        file.write("".join(lines))


def dump_traceback(file=None, all_threads=True):
    _write_stack(file, sys._getframe(1))


def dump_c_stack(file=None):
    return None


def dump_traceback_later(timeout, repeat=False, file=None, exit=False):
    if timeout <= 0:
        raise ValueError("timeout must be greater than 0")


def cancel_dump_traceback_later():
    return None


def register(signum, file=None, all_threads=True, chain=False):
    return None


def unregister(signum):
    return False
