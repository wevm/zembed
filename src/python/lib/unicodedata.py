"""The Unicode character database, as CPython's `unicodedata`, from `nat_ucd.zig`."""
import _native

unidata_version = "17.0.0"


class UCD:
    """The database of one Unicode version: `unidata_version` names it."""

    def __init__(self, *args, **kwargs):
        raise TypeError("cannot create 'unicodedata.UCD' instances")

    def lookup(self, name, /):
        if isinstance(name, (bytes, bytearray)):
            name = bytes(name).decode("latin-1")
        elif not isinstance(name, str):
            raise TypeError("a bytes-like object is required, not '%s'" % type(name).__name__)
        if len(name) > 256:
            raise KeyError("name too long")
        r = _native.ucd_lookup(name, True) if name.isascii() else None
        if r is None:
            shown = name.split("\0")[0]
            raise KeyError("undefined character name '%s'" % shown)
        return r


# The module's functions are natives, and so are the methods of `ucd_3_2_0`, which the
# instance holds under each function's name, so a call runs no Python frame. The class keeps
# methods that dispatch to the same natives.
_FUNCTIONS = ("name", "category", "bidirectional", "combining", "east_asian_width", "mirrored",
              "decomposition", "decimal", "digit", "numeric", "normalize", "is_normalized")


def _method(fname):
    def method(self, *args):
        return getattr(_native, ("ucd_3_2_0." if self._old else "") + fname)(*args)
    method.__name__ = method.__qualname__ = fname
    return method


for _f in _FUNCTIONS:
    setattr(UCD, _f, _method(_f))

UCD.__module__ = "unicodedata"


def _make(version, old):
    u = object.__new__(UCD)
    u.unidata_version = version
    u._old = old
    return u


ucd_3_2_0 = _make("3.2.0", True)
lookup = _make(unidata_version, False).lookup
for _f in _FUNCTIONS:
    setattr(ucd_3_2_0, _f, getattr(_native, "ucd_3_2_0." + _f))
    globals()[_f] = getattr(_native, _f)
# CPython offers the identifier properties only for the current version, not on `UCD`.
isxidstart = _native.isxidstart
isxidcontinue = _native.isxidcontinue
del _f
