"""The regular expression engine that CPython's `re` package compiles to, as `_sre`.

`compile` packs the code that `re._compiler` emits, and the natives `sre_exec` and
`sre_all` run it over a `str` or a bytes-like subject. A match result is a tuple of
`(start, end, lastindex, start1, end1, ...)`, which `Match` keeps as its spans.
"""
import _native

MAGIC = 20230612
CODESIZE = 4
MAXREPEAT = 4294967295
MAXGROUPS = 1073741823
copyright = " SRE 2.2.2 Copyright (c) 1997-2002 by Secret Labs AB "

_MAXSIZE = 9223372036854775807
_FLAG_NAMES = (
    ("re.IGNORECASE", 2), ("re.LOCALE", 4), ("re.MULTILINE", 8), ("re.DOTALL", 16),
    ("re.UNICODE", 32), ("re.VERBOSE", 64), ("re.DEBUG", 128), ("re.ASCII", 256),
)


def _int(v, what="an integer"):
    if isinstance(v, int):
        return int(v)
    f = getattr(type(v), "__index__", None)
    if f is None:
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(v).__name__)
    return f(v)


def getcodesize():
    return CODESIZE


def ascii_iscased(character):
    character = _int(character)
    return 0 <= character < 128 and chr(character).isalpha()


def ascii_tolower(character):
    character = _int(character)
    if 65 <= character <= 90:
        return character + 32
    return character


def unicode_iscased(character):
    character = _int(character)
    return 0 <= character <= 0x10FFFF and _native.sre_iscased(character)


def unicode_tolower(character):
    character = _int(character)
    if 0 <= character <= 0x10FFFF:
        return _native.sre_tolower(character)
    return character


def _readonly(self, *value):
    raise AttributeError("readonly attribute")


def _ro(get):
    return property(get, _readonly, _readonly)


def _generic_alias(cls, item):
    return type(list[int])(cls, item)


class SRE_Template:
    """A parsed replacement: a literal, then pairs of a group index and a literal."""

    def __init__(self, literal, items):
        self._literal = literal
        self._items = items


SRE_Template.__module__ = "_sre"


def _empty_literal(x):
    if isinstance(x, (str, bytes)) and len(x) == 0:
        return None
    return x


def template(pattern, template):
    if not isinstance(template, list):
        raise TypeError("template() argument 2 must be list, not %s" % type(template).__name__)
    n = len(template)
    if n % 2 == 0:
        raise TypeError("invalid template")
    items = []
    i = 1
    while i < n:
        index = template[i]
        if not isinstance(index, int):
            raise TypeError("an integer is required")
        if index < 0:
            raise TypeError("invalid template")
        items.append((int(index), _empty_literal(template[i + 1])))
        i += 2
    return SRE_Template(template[0], tuple(items))


def _expand(tmpl, match):
    if not tmpl._items:
        return tmpl._literal
    parts = []
    if tmpl._literal is not None:
        parts.append(tmpl._literal)
    for index, literal in tmpl._items:
        if index >= len(match._spans) // 2:
            raise IndexError("no such group")
        value = match._slice(index, None)
        if value is not None:
            parts.append(value)
        if literal is not None:
            parts.append(literal)
    if isinstance(tmpl._literal, str):
        return "".join(parts)
    return b"".join(parts)


def _new_match(pattern, string, data, pos, endpos, t):
    m = object.__new__(Match)
    m._pattern = pattern
    m._string = string
    m._data = data
    m._pos = pos
    m._endpos = endpos
    m._spans = (t[0], t[1]) + t[3:]
    m._lastindex = t[2]
    return m


def _bounds(n, pos, endpos):
    pos = _int(pos)
    endpos = _int(endpos)
    pos = 0 if pos < 0 else (n if pos > n else pos)
    endpos = 0 if endpos < 0 else (n if endpos > n else endpos)
    return pos, endpos


class Pattern:
    """A compiled regular expression."""

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create 're.Pattern' instances")

    def __init_subclass__(cls, **kwargs):
        raise TypeError("type 're.Pattern' is not an acceptable base type")

    def _prep(self, string):
        if isinstance(string, str):
            if self._isbytes is True:
                raise TypeError("cannot use a bytes pattern on a string-like object")
            if type(string) is str:
                return string
            return str.__getitem__(string, slice(None))
        if isinstance(string, (bytes, bytearray)):
            data = string
        else:
            try:
                data = bytes(memoryview(string))
            except TypeError:
                raise TypeError("expected string or bytes-like object, got '%s'"
                                % type(string).__name__) from None
        if self._isbytes is False:
            raise TypeError("cannot use a string pattern on a bytes-like object")
        return data

    def _exec(self, string, pos, endpos, mode):
        data = self._prep(string)
        pos, endpos = _bounds(len(data), pos, endpos)
        if pos > endpos:
            return None
        t = _native.sre_exec(self._packed, data, pos, endpos, mode, False)
        if t is None:
            return None
        return _new_match(self, string, data, pos, endpos, t)

    def match(self, string, pos=0, endpos=_MAXSIZE):
        return self._exec(string, pos, endpos, 0)

    prefixmatch = match

    def fullmatch(self, string, pos=0, endpos=_MAXSIZE):
        return self._exec(string, pos, endpos, 1)

    def search(self, string, pos=0, endpos=_MAXSIZE):
        return self._exec(string, pos, endpos, 2)

    def findall(self, string, pos=0, endpos=_MAXSIZE):
        data = _sliceable(self._prep(string))
        pos, endpos = _bounds(len(data), pos, endpos)
        empty = "" if isinstance(data, str) else b""
        out = []
        if pos > endpos:
            return out
        groups = self._groups
        for t in _native.sre_all(self._packed, data, pos, endpos, 0):
            if groups == 0:
                out.append(data[t[0]:t[1]])
            elif groups == 1:
                out.append(empty if t[3] < 0 else data[t[3]:t[4]])
            else:
                out.append(tuple(empty if t[1 + 2 * g] < 0 else data[t[1 + 2 * g]:t[2 + 2 * g]]
                                 for g in range(1, groups + 1)))
        return out

    def finditer(self, string, pos=0, endpos=_MAXSIZE):
        return iter(self.scanner(string, pos, endpos).search, None)

    def scanner(self, string, pos=0, endpos=_MAXSIZE):
        data = self._prep(string)
        pos, endpos = _bounds(len(data), pos, endpos)
        s = object.__new__(SRE_Scanner)
        s._pattern = self
        s._string = string
        s._data = data
        s._pos = pos
        s._endpos = endpos
        s._start = None if pos > endpos else pos
        s._must_advance = False
        return s

    def split(self, string, maxsplit=0):
        data = _sliceable(self._prep(string))
        maxsplit = _int(maxsplit)
        found = [] if maxsplit < 0 else _native.sre_all(self._packed, data, 0, _MAXSIZE, maxsplit)
        out = []
        last = 0
        groups = self._groups
        for t in found:
            out.append(data[last:t[0]])
            for g in range(1, groups + 1):
                s = t[1 + 2 * g]
                out.append(None if s < 0 else data[s:t[2 + 2 * g]])
            last = t[1]
        out.append(data[last:])
        return out

    def _subx(self, repl, string, count):
        tmpl = None
        if callable(repl):
            kind = 2
        else:
            if isinstance(repl, str):
                literal = "\\" not in repl
            elif isinstance(repl, (bytes, bytearray)):
                literal = b"\\" not in repl
            else:
                literal = False
            kind = 0
            if not literal:
                import re
                tmpl = re._compile_template(self, repl)
                if tmpl._items:
                    kind = 1
                else:
                    repl = tmpl._literal
        data = _sliceable(self._prep(string))
        count = _int(count)
        found = [] if count < 0 else _native.sre_all(self._packed, data, 0, _MAXSIZE, count)
        n = len(data)
        parts = []
        i = 0
        for t in found:
            if i < t[0]:
                parts.append(data[i:t[0]])
            if kind == 0:
                item = repl
            elif kind == 1:
                item = _expand(tmpl, _new_match(self, string, data, 0, n, t))
            else:
                item = repl(_new_match(self, string, data, 0, n, t))
            if item is not None:
                parts.append(item)
            i = t[1]
        if i < n:
            parts.append(data[i:])
        joiner = "" if isinstance(data, str) else b""
        if not parts:
            return joiner, len(found)
        return joiner.join(parts), len(found)

    def sub(self, repl, string, count=0):
        return self._subx(repl, string, count)[0]

    def subn(self, repl, string, count=0):
        return self._subx(repl, string, count)

    @_ro
    def pattern(self):
        return self._pattern

    @_ro
    def flags(self):
        return self._flags

    @_ro
    def groups(self):
        return self._groups

    @_ro
    def groupindex(self):
        if not self._groupindex:
            return {}
        return type(type.__dict__)(self._groupindex)

    def __eq__(self, other):
        if self is other:
            return True
        if type(other) is not Pattern:
            return NotImplemented
        return (self._flags == other._flags and self._isbytes == other._isbytes
                and self._code == other._code and self._pattern == other._pattern)

    def __ne__(self, other):
        r = self.__eq__(other)
        if r is NotImplemented:
            return r
        return not r

    def __hash__(self):
        return hash((self._pattern, self._flags, self._isbytes, self._code))

    def __copy__(self):
        return self

    def __deepcopy__(self, memo):
        return self

    def __repr__(self):
        flags = self._flags
        if self._isbytes is not True and flags & (4 | 32 | 256) == 32:
            flags &= ~32
        names = []
        for name, bit in _FLAG_NAMES:
            if flags & bit:
                names.append(name)
                flags &= ~bit
        if flags:
            names.append("0x%x" % flags)
        r = "re.compile(" + repr(self._pattern)[:200]
        if names:
            r += ", " + "|".join(names)
        return r + ")"

    __class_getitem__ = classmethod(_generic_alias)


def _sliceable(data):
    # A bytearray subject yields bytes pieces, so a loop that slices it copies it to bytes once.
    return bytes(data) if isinstance(data, bytearray) else data


def _cut(data, start, end):
    if isinstance(data, bytearray):
        return bytes(data[start:end])
    return data[start:end]


class Match:
    """The result of a successful match."""

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create 're.Match' instances")

    def __init_subclass__(cls, **kwargs):
        raise TypeError("type 're.Match' is not an acceptable base type")

    def _index(self, g):
        if type(g) is int and 0 <= g and 2 * g + 2 <= len(self._spans):
            return g
        if isinstance(g, int) or hasattr(type(g), "__index__"):
            i = _int(g)
        else:
            i = -1
            gi = self._pattern._groupindex
            if gi:
                v = gi.get(g)
                if isinstance(v, int):
                    i = v
        if i < 0 or 2 * i + 2 > len(self._spans):
            raise IndexError("no such group")
        return i

    def _slice(self, i, default):
        s = self._spans[2 * i]
        if s < 0:
            return default
        data = self._data
        if isinstance(data, bytearray):
            return bytes(data[s:self._spans[2 * i + 1]])
        return data[s:self._spans[2 * i + 1]]

    def group(self, *args):
        if not args:
            return self._slice(0, None)
        if len(args) == 1:
            return self._slice(self._index(args[0]), None)
        return tuple(self._slice(self._index(g), None) for g in args)

    def __getitem__(self, g):
        return self._slice(self._index(g), None)

    def groups(self, default=None):
        return tuple(self._slice(i, default) for i in range(1, len(self._spans) // 2))

    def groupdict(self, default=None):
        out = {}
        gi = self._pattern._groupindex
        if gi:
            for name, i in gi.items():
                out[name] = self._slice(self._index(i), default)
        return out

    def start(self, group=0):
        return self._spans[2 * self._index(group)]

    def end(self, group=0):
        return self._spans[2 * self._index(group) + 1]

    def span(self, group=0):
        i = self._index(group)
        return (self._spans[2 * i], self._spans[2 * i + 1])

    def expand(self, template):
        import re
        return _expand(re._compile_template(self._pattern, template), self)

    @_ro
    def regs(self):
        sp = self._spans
        return tuple((sp[2 * i], sp[2 * i + 1]) for i in range(len(sp) // 2))

    @_ro
    def string(self):
        return self._string

    @_ro
    def re(self):
        return self._pattern

    @_ro
    def pos(self):
        return self._pos

    @_ro
    def endpos(self):
        return self._endpos

    @_ro
    def lastindex(self):
        return None if self._lastindex < 0 else self._lastindex

    @_ro
    def lastgroup(self):
        i = self._lastindex
        ig = self._pattern._indexgroup
        if ig is not None and 0 <= i < len(ig):
            return ig[i]
        return None

    def __copy__(self):
        return self

    def __deepcopy__(self, memo):
        return self

    def __repr__(self):
        return "<re.Match object; span=(%d, %d), match=%s>" % (
            self._spans[0], self._spans[1], repr(self._slice(0, None))[:50])

    __class_getitem__ = classmethod(_generic_alias)


class SRE_Scanner:
    """Successive matches over one subject, as `Pattern.scanner` returns."""

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_sre.SRE_Scanner' instances")

    @_ro
    def pattern(self):
        return self._pattern

    def _step(self, mode):
        start = self._start
        if start is None:
            return None
        p = self._pattern
        t = _native.sre_exec(p._packed, self._data, start, self._endpos, mode, self._must_advance)
        if t is None:
            self._start = None
            return None
        self._must_advance = t[1] == t[0]
        self._start = t[1]
        return _new_match(p, self._string, self._data, self._pos, self._endpos, t)

    def match(self):
        return self._step(0)

    prefixmatch = match

    def search(self):
        return self._step(2)


def compile(pattern, flags, code, groups, groupindex, indexgroup):
    if pattern is not None and not isinstance(pattern, (str, bytes, bytearray)):
        try:
            memoryview(pattern)
        except TypeError:
            raise TypeError("expected string or bytes-like object, got '%s'"
                            % type(pattern).__name__) from None
    p = object.__new__(Pattern)
    p._pattern = pattern
    p._flags = _int(flags)
    p._code = tuple(code)
    p._groups = _int(groups)
    p._packed = _native.sre_pack(list(code), p._groups)
    p._groupindex = groupindex
    p._indexgroup = None if indexgroup is None else tuple(indexgroup)
    p._isbytes = None if pattern is None else not isinstance(pattern, str)
    return p


for _cls in (Pattern, Match):
    _cls.__module__ = "re"
SRE_Scanner.__module__ = "_sre"
del _cls
