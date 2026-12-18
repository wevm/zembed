#
# Secret Labs' Regular Expression Engine
#
# re-compatible interface for the sre matching engine
#
# Copyright (c) 1998-2001 by Secret Labs AB.  All rights reserved.
#
# This version of the SRE library can be redistributed under CNRI's
# Python 1.6 license.  For any other use, please contact Secret Labs
# AB (info@pythonware.com).
#
# Portions of this engine have been developed in cooperation with
# CNRI.  Hewlett-Packard provided funding for 1.6 integration and
# other compatibility work.
#
"""Regular expression operations, as CPython's `re` package.

Ported from CPython's `Lib/re/__init__.py` in `vendor/rustpython/Lib` (PSF License) and
checked against CPython 3.14.7. The port drops comments and docstrings to keep the machine
small. `RegexFlag` is an `int` subclass with `IntFlag`'s names, reprs and operators, since
the machine ships no `enum`. A bounded dict caches replacement templates in place of
`functools.lru_cache`. Patterns register no `copyreg` reducer, and deprecations warn through
`_warnings`.
"""
from . import _compiler, _parser
import _sre
import _warnings
__all__ = [
    "prefixmatch", "match", "fullmatch", "search", "sub", "subn", "split",
    "findall", "finditer", "compile", "purge", "escape",
    "error", "Pattern", "Match", "A", "I", "L", "M", "S", "X", "U",
    "ASCII", "IGNORECASE", "LOCALE", "MULTILINE", "DOTALL", "VERBOSE",
    "UNICODE", "NOFLAG", "RegexFlag", "PatternError"
]
_FLAGS = (
    ("ASCII", _compiler.SRE_FLAG_ASCII), ("IGNORECASE", _compiler.SRE_FLAG_IGNORECASE),
    ("LOCALE", _compiler.SRE_FLAG_LOCALE), ("UNICODE", _compiler.SRE_FLAG_UNICODE),
    ("MULTILINE", _compiler.SRE_FLAG_MULTILINE), ("DOTALL", _compiler.SRE_FLAG_DOTALL),
    ("VERBOSE", _compiler.SRE_FLAG_VERBOSE), ("DEBUG", _compiler.SRE_FLAG_DEBUG),
)
_ALL_BITS = 511
_MEMBER_BITS = 510
_MEMBERS = {}
class RegexFlag(int):
    __slots__ = ()
    def __new__(cls, value=0):
        value = int(value)
        member = _MEMBERS.get(value)
        return member if member is not None else int.__new__(cls, value)
    @property
    def value(self):
        return int(self)
    @property
    def name(self):
        value = int(self)
        if value == 0:
            return "NOFLAG"
        names = [n for n, bit in _FLAGS if value & bit]
        rest = value & ~_MEMBER_BITS
        if rest:
            names.append(hex(rest))
        return "|".join(names)
    def __repr__(self):
        return "|".join(n if n[0].isdigit() else "re." + n for n in self.name.split("|"))
    __str__ = __repr__
    def __format__(self, spec):
        return str(self) if not spec else int.__format__(int(self), spec)
    def __iter__(self):
        return iter([_MEMBERS[bit] for n, bit in _FLAGS if int(self) & bit])
    def __reduce__(self):
        return RegexFlag, (int(self),)
    def __or__(self, other):
        return RegexFlag(int(self) | int(other)) if isinstance(other, int) else NotImplemented
    def __and__(self, other):
        return RegexFlag(int(self) & int(other)) if isinstance(other, int) else NotImplemented
    def __xor__(self, other):
        return RegexFlag(int(self) ^ int(other)) if isinstance(other, int) else NotImplemented
    __ror__ = __or__
    __rand__ = __and__
    __rxor__ = __xor__
    def __invert__(self):
        return RegexFlag(_ALL_BITS & ~int(self))
for _name, _bit in (("NOFLAG", 0),) + _FLAGS:
    _MEMBERS[_bit] = int.__new__(RegexFlag, _bit)
    setattr(RegexFlag, _name, _MEMBERS[_bit])
    globals()[_name] = _MEMBERS[_bit]
A, I, L, U, M, S, X = ASCII, IGNORECASE, LOCALE, UNICODE, MULTILINE, DOTALL, VERBOSE
del _name, _bit
PatternError = error = _compiler.PatternError
def prefixmatch(pattern, string, flags=0):
    return _compile(pattern, flags).prefixmatch(string)
match = prefixmatch
def fullmatch(pattern, string, flags=0):
    return _compile(pattern, flags).fullmatch(string)
def search(pattern, string, flags=0):
    return _compile(pattern, flags).search(string)
class _ZeroSentinel(int):
    pass
_zero_sentinel = _ZeroSentinel()
def sub(pattern, repl, string, *args, count=_zero_sentinel, flags=_zero_sentinel):
    if args:
        if count is not _zero_sentinel:
            raise TypeError("sub() got multiple values for argument 'count'")
        count, *args = args
        if args:
            if flags is not _zero_sentinel:
                raise TypeError("sub() got multiple values for argument 'flags'")
            flags, *args = args
            if args:
                raise TypeError("sub() takes from 3 to 5 positional arguments "
                                "but %d were given" % (5 + len(args)))
        _warnings.warn(
            "'count' is passed as positional argument",
            DeprecationWarning, stacklevel=2
        )
    return _compile(pattern, flags).sub(repl, string, count)
sub.__text_signature__ = '(pattern, repl, string, count=0, flags=0)'
def subn(pattern, repl, string, *args, count=_zero_sentinel, flags=_zero_sentinel):
    if args:
        if count is not _zero_sentinel:
            raise TypeError("subn() got multiple values for argument 'count'")
        count, *args = args
        if args:
            if flags is not _zero_sentinel:
                raise TypeError("subn() got multiple values for argument 'flags'")
            flags, *args = args
            if args:
                raise TypeError("subn() takes from 3 to 5 positional arguments "
                                "but %d were given" % (5 + len(args)))
        _warnings.warn(
            "'count' is passed as positional argument",
            DeprecationWarning, stacklevel=2
        )
    return _compile(pattern, flags).subn(repl, string, count)
subn.__text_signature__ = '(pattern, repl, string, count=0, flags=0)'
def split(pattern, string, *args, maxsplit=_zero_sentinel, flags=_zero_sentinel):
    if args:
        if maxsplit is not _zero_sentinel:
            raise TypeError("split() got multiple values for argument 'maxsplit'")
        maxsplit, *args = args
        if args:
            if flags is not _zero_sentinel:
                raise TypeError("split() got multiple values for argument 'flags'")
            flags, *args = args
            if args:
                raise TypeError("split() takes from 2 to 4 positional arguments "
                                "but %d were given" % (4 + len(args)))
        _warnings.warn(
            "'maxsplit' is passed as positional argument",
            DeprecationWarning, stacklevel=2
        )
    return _compile(pattern, flags).split(string, maxsplit)
split.__text_signature__ = '(pattern, string, maxsplit=0, flags=0)'
def findall(pattern, string, flags=0):
    return _compile(pattern, flags).findall(string)
def finditer(pattern, string, flags=0):
    return _compile(pattern, flags).finditer(string)
def compile(pattern, flags=0):
    return _compile(pattern, flags)
def purge():
    _cache.clear()
    _cache2.clear()
    _compile_template.cache_clear()
_special_chars_map = {i: '\\' + chr(i) for i in b'()[]{}?*+-|^$\\.&~# \t\n\r\v\f'}
def escape(pattern):
    if isinstance(pattern, str):
        return pattern.translate(_special_chars_map)
    else:
        pattern = str(pattern, 'latin1')
        return pattern.translate(_special_chars_map).encode('latin1')
Pattern = type(_compiler.compile('', 0))
Match = type(_compiler.compile('', 0).prefixmatch(''))
_cache = {}
_cache2 = {}
_MAXCACHE = 512
_MAXCACHE2 = 256
assert _MAXCACHE2 < _MAXCACHE
def _compile(pattern, flags):
    if isinstance(flags, RegexFlag):
        flags = flags.value
    try:
        return _cache2[type(pattern), pattern, flags]
    except KeyError:
        pass
    key = (type(pattern), pattern, flags)
    p = _cache.pop(key, None)
    if p is None:
        if isinstance(pattern, Pattern):
            if flags:
                raise ValueError(
                    "cannot process flags argument with a compiled pattern")
            return pattern
        if not _compiler.isstring(pattern):
            raise TypeError("first argument must be string or compiled pattern")
        p = _compiler.compile(pattern, flags)
        if flags & DEBUG:
            return p
        if len(_cache) >= _MAXCACHE:
            try:
                del _cache[next(iter(_cache))]
            except (StopIteration, RuntimeError, KeyError):
                pass
    _cache[key] = p
    if len(_cache2) >= _MAXCACHE2:
        try:
            del _cache2[next(iter(_cache2))]
        except (StopIteration, RuntimeError, KeyError):
            pass
    _cache2[key] = p
    return p
_template_cache = {}
def _compile_template(pattern, repl):
    key = (pattern, type(repl), repl)
    template = _template_cache.pop(key, None)
    if template is None:
        template = _sre.template(pattern, _parser.parse_template(repl, pattern))
        if len(_template_cache) >= _MAXCACHE:
            del _template_cache[next(iter(_template_cache))]
    _template_cache[key] = template
    return template
_compile_template.cache_clear = _template_cache.clear
class Scanner:
    def __init__(self, lexicon, flags=0):
        from ._constants import BRANCH, SUBPATTERN
        if isinstance(flags, RegexFlag):
            flags = flags.value
        self.lexicon = lexicon
        p = []
        s = _parser.State()
        s.flags = flags
        for phrase, action in lexicon:
            sub_pattern = _parser.parse(phrase, flags)
            if sub_pattern.state.groups != 1:
                raise ValueError("Cannot use capturing groups in re.Scanner")
            gid = s.opengroup()
            p.append(_parser.SubPattern(s, [
                (SUBPATTERN, (gid, 0, 0, sub_pattern)),
                ]))
            s.closegroup(gid, p[-1])
        p = _parser.SubPattern(s, [(BRANCH, (None, p))])
        self.scanner = _compiler.compile(p)
    def scan(self, string):
        result = []
        append = result.append
        _match = self.scanner.scanner(string).prefixmatch
        i = 0
        while True:
            m = _match()
            if not m:
                break
            j = m.end()
            if i == j:
                break
            action = self.lexicon[m.lastindex-1][1]
            if callable(action):
                self.match = m
                action = action(self, m.group())
            if action is not None:
                append(action)
            i = j
        return result, string[i:]
def __getattr__(name):
    if name == "__version__":
        _warnings.warn("'__version__' is deprecated and slated for removal in Python 3.20",
                       DeprecationWarning, stacklevel=2)
        return "2.2.1"
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")
