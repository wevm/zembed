"""The accelerator `datetime` prefers, served by `_pydatetime`'s classes.

`datetime_CAPI` is a capsule in CPython. This interpreter has no C API, so it holds an
instance of the placeholder capsule type from `_types`."""

from _pydatetime import *
from _pydatetime import __all__, __doc__
from _types import CapsuleType as _CapsuleType

datetime_CAPI = object.__new__(_CapsuleType)
