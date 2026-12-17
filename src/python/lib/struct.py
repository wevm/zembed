"""Conversion between Python values and C structs packed in bytes, as CPython's `struct`.

The module re-exports `_struct`, as CPython's `Lib/struct.py` does.
"""
__all__ = [
    # Functions
    'calcsize', 'pack', 'pack_into', 'unpack', 'unpack_from',
    'iter_unpack',

    # Classes
    'Struct',

    # Exceptions
    'error'
    ]

from _struct import *
from _struct import _clearcache
