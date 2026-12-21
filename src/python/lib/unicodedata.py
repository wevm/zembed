"""The Unicode character database, as CPython's `unicodedata`, from `nat_ucd.zig`."""
import _native

unidata_version = "17.0.0"

_MISSING = object()
_FORMS = {"NFC": 0, "NFD": 1, "NFKC": 2, "NFKD": 3}


def _cp(fname, ch, argument="argument"):
    if not isinstance(ch, str):
        raise TypeError("%s() %s must be a unicode character, not %s" % (fname, argument, type(ch).__name__))
    if len(ch) != 1:
        raise TypeError("%s(): %s must be a unicode character, not a string of length %d" % (fname, argument, len(ch)))
    return ord(ch)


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

    def name(self, chr, default=_MISSING, /):
        r = _native.ucd_name(_cp("name", chr, "argument 1"), self._old)
        if r is None:
            if default is _MISSING:
                raise ValueError("no such name")
            return default
        return r

    def category(self, chr, /):
        return _native.ucd_record(_cp("category", chr), self._old)[0]

    def bidirectional(self, chr, /):
        return _native.ucd_record(_cp("bidirectional", chr), self._old)[1]

    def combining(self, chr, /):
        return _native.ucd_record(_cp("combining", chr), self._old)[2]

    def east_asian_width(self, chr, /):
        return _native.ucd_record(_cp("east_asian_width", chr), self._old)[3]

    def mirrored(self, chr, /):
        return _native.ucd_record(_cp("mirrored", chr), self._old)[4]

    def decomposition(self, chr, /):
        return _native.ucd_decomposition(_cp("decomposition", chr), self._old)

    def _number(self, fname, index, chr, default, message):
        r = _native.ucd_numeric(_cp(fname, chr, "argument 1"), self._old)[index]
        if r is None:
            if default is _MISSING:
                raise ValueError(message)
            return default
        return r

    def decimal(self, chr, default=_MISSING, /):
        return self._number("decimal", 1, chr, default, "not a decimal")

    def digit(self, chr, default=_MISSING, /):
        return self._number("digit", 2, chr, default, "not a digit")

    def numeric(self, chr, default=_MISSING, /):
        return self._number("numeric", 0, chr, default, "not a numeric character")

    def _form(self, fname, form, unistr):
        if not isinstance(form, str):
            raise TypeError("%s() argument 1 must be str, not %s" % (fname, type(form).__name__))
        if not isinstance(unistr, str):
            raise TypeError("%s() argument 2 must be str, not %s" % (fname, type(unistr).__name__))
        f = _FORMS.get(form)
        if f is None:
            raise ValueError("invalid normalization form")
        return f

    def normalize(self, form, unistr, /):
        # Exact strings skip the argument checks, since a caller may normalize every character.
        if type(unistr) is str and type(form) is str:
            f = _FORMS.get(form)
            if f is not None:
                return _native.ucd_normalize(f, unistr, self._old)
        f = self._form("normalize", form, unistr)
        r = _native.ucd_normalize(f, unistr, self._old)
        if type(unistr) is not str and r is unistr:
            return str(unistr)
        return r

    def is_normalized(self, form, unistr, /):
        if type(unistr) is str and type(form) is str:
            f = _FORMS.get(form)
            if f is not None:
                return _native.ucd_normalize(f, unistr, self._old) == unistr
        f = self._form("is_normalized", form, unistr)
        return _native.ucd_normalize(f, unistr, self._old) == unistr


UCD.__module__ = "unicodedata"


def _make(version, old):
    u = object.__new__(UCD)
    u.unidata_version = version
    u._old = old
    return u


ucd_3_2_0 = _make("3.2.0", True)
_db = _make(unidata_version, False)
lookup = _db.lookup
name = _db.name
category = _db.category
bidirectional = _db.bidirectional
combining = _db.combining
east_asian_width = _db.east_asian_width
mirrored = _db.mirrored
decomposition = _db.decomposition
decimal = _db.decimal
digit = _db.digit
numeric = _db.numeric
normalize = _db.normalize
is_normalized = _db.is_normalized
del _db
