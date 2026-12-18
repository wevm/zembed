"""The accelerator behind `json`, as CPython's `_json`: `scanstring`, `make_scanner`,
`make_encoder` and the two string encoders.

The encoder walks containers with an explicit stack of frames instead of recursion. When an
error leaves a value, each open container adds the note CPython's encoder adds, innermost
first. The scanner parses objects and arrays with the decoder's own parsers."""

import re as _re

_STRINGCHUNK = _re.compile(r'(.*?)(["\\\x00-\x1f])', _re.VERBOSE | _re.MULTILINE | _re.DOTALL)
_HEXDIGITS = _re.compile(r'[0-9A-Fa-f]{4}')
_NUMBER = _re.compile(r'(-?(?:0|[1-9][0-9]*))(\.[0-9]+)?([eE][-+]?[0-9]+)?')
_BACKSLASH = {
    '"': '"', '\\': '\\', '/': '/',
    'b': '\b', 'f': '\f', 'n': '\n', 'r': '\r', 't': '\t',
}
_ESCAPE = {'\\': '\\\\', '"': '\\"', '\b': '\\b', '\f': '\\f', '\n': '\\n', '\r': '\\r', '\t': '\\t'}
for _i in range(0x20):
    _ESCAPE.setdefault(chr(_i), '\\u%04x' % _i)
del _i
_ESCAPE_RE = _re.compile(r'[\x00-\x1f\\"\b\f\n\r\t]')
_ESCAPE_ASCII_RE = _re.compile(r'([\\"]|[^\ -~])')
_INFINITY = float('inf')


def _error(msg, doc, pos):
    from json.decoder import JSONDecodeError
    return JSONDecodeError(msg, doc, pos)


def _decode_uxxxx(s, pos):
    esc = _HEXDIGITS.match(s, pos + 1)
    if esc is None:
        raise _error("Invalid \\uXXXX escape", s, pos)
    return int(esc.group(), 16)


def scanstring(string, end, strict=True, /):
    """Decode the JSON string that starts after the quote at `end - 1`, and return it with the
    index after its closing quote."""
    if type(string) is not str and not isinstance(string, str):
        raise TypeError("first argument must be a string, not %s" % type(string).__name__)
    if end < 0 or end > len(string):
        raise ValueError("end is out of bounds")
    chunks = []
    begin = end - 1
    while True:
        chunk = _STRINGCHUNK.match(string, end)
        if chunk is None:
            raise _error("Unterminated string starting at", string, begin)
        end = chunk.end()
        content, terminator = chunk.groups()
        if content:
            chunks.append(content)
        if terminator == '"':
            break
        if terminator != '\\':
            if strict:
                raise _error("Invalid control character %r at" % terminator, string, end - 1)
            chunks.append(terminator)
            continue
        if end >= len(string):
            raise _error("Unterminated string starting at", string, begin)
        esc = string[end]
        if esc != 'u':
            char = _BACKSLASH.get(esc)
            if char is None:
                raise _error("Invalid \\escape: %r" % esc, string, end)
            end += 1
        else:
            uni = _decode_uxxxx(string, end)
            end += 5
            if 0xd800 <= uni <= 0xdbff and string[end:end + 2] == '\\u':
                uni2 = _decode_uxxxx(string, end + 1)
                if 0xdc00 <= uni2 <= 0xdfff:
                    uni = 0x10000 + (((uni - 0xd800) << 10) | (uni2 - 0xdc00))
                    end += 6
            char = chr(uni)
        chunks.append(char)
    return ''.join(chunks), end


class make_scanner:
    """A JSON value scanner over a decoder's settings: `scanner(string, idx)` returns the value
    at `idx` and the index after it, or raises StopIteration(idx)."""

    __slots__ = ("strict", "object_hook", "object_pairs_hook", "array_hook", "parse_float",
                 "parse_int", "parse_constant", "memo", "_parse_object", "_parse_array")

    def __init__(self, context):
        self.strict = bool(context.strict)
        self.object_hook = context.object_hook
        self.object_pairs_hook = context.object_pairs_hook
        self.array_hook = getattr(context, "array_hook", None)
        self.parse_float = context.parse_float
        self.parse_int = context.parse_int
        self.parse_constant = context.parse_constant
        self.memo = {}
        self._parse_object = context.parse_object
        self._parse_array = context.parse_array

    def __call__(self, string, idx):
        if idx < 0:
            raise ValueError("idx cannot be negative")
        try:
            return self._scan(string, idx)
        finally:
            self.memo.clear()

    def _scan(self, string, idx):
        if idx >= len(string):
            raise StopIteration(idx)
        nextchar = string[idx]
        if nextchar == '"':
            return scanstring(string, idx + 1, self.strict)
        if nextchar == '{':
            return self._parse_object((string, idx + 1), self.strict, self._scan,
                                      self.object_hook, self.object_pairs_hook, self.memo)
        if nextchar == '[':
            return self._parse_array((string, idx + 1), self._scan, self.array_hook)
        if nextchar == 'n' and string.startswith('null', idx):
            return None, idx + 4
        if nextchar == 't' and string.startswith('true', idx):
            return True, idx + 4
        if nextchar == 'f' and string.startswith('false', idx):
            return False, idx + 5
        m = _NUMBER.match(string, idx)
        if m is not None:
            integer, frac, exp = m.groups()
            if frac or exp:
                return self.parse_float(integer + (frac or '') + (exp or '')), m.end()
            return self.parse_int(integer), m.end()
        for name in ('NaN', 'Infinity', '-Infinity'):
            if string.startswith(name, idx):
                return self.parse_constant(name), idx + len(name)
        raise StopIteration(idx)


def encode_basestring(s, /):
    """Return a JSON representation of a Python string."""
    if not isinstance(s, str):
        raise TypeError("first argument must be a string, not %s" % type(s).__name__)
    return '"' + _ESCAPE_RE.sub(lambda m: _ESCAPE[m.group(0)], s) + '"'


def _escape_ascii(m):
    s = m.group(0)
    found = _ESCAPE.get(s)
    if found is not None:
        return found
    n = ord(s)
    if n < 0x10000:
        return '\\u%04x' % n
    n -= 0x10000
    return '\\u%04x\\u%04x' % (0xd800 | ((n >> 10) & 0x3ff), 0xdc00 | (n & 0x3ff))


def encode_basestring_ascii(s, /):
    """Return an ASCII-only JSON representation of a Python string."""
    if not isinstance(s, str):
        raise TypeError("first argument must be a string, not %s" % type(s).__name__)
    return '"' + _ESCAPE_ASCII_RE.sub(_escape_ascii, s) + '"'


class make_encoder:
    """A one-shot JSON encoder: `encoder(obj, current_indent_level)` returns a 1-tuple holding
    the whole document."""

    __slots__ = ("markers", "default", "encoder", "indent", "key_separator", "item_separator",
                 "sort_keys", "skipkeys", "allow_nan")

    def __init__(self, markers, default, encoder, indent, key_separator, item_separator,
                 sort_keys, skipkeys, allow_nan):
        if markers is not None and type(markers) is not dict:
            raise TypeError("make_encoder() argument 1 must be dict or None, not %s"
                            % type(markers).__name__)
        if indent is not None and not isinstance(indent, str):
            raise TypeError("make_encoder() argument 4 must be str or None, not %s"
                            % type(indent).__name__)
        if not isinstance(key_separator, str):
            raise TypeError("make_encoder() argument 5 must be str, not %s"
                            % type(key_separator).__name__)
        if not isinstance(item_separator, str):
            raise TypeError("make_encoder() argument 6 must be str, not %s"
                            % type(item_separator).__name__)
        self.markers = markers
        self.default = default
        self.encoder = encoder
        self.indent = indent
        self.key_separator = key_separator
        self.item_separator = item_separator
        self.sort_keys = bool(sort_keys)
        self.skipkeys = bool(skipkeys)
        self.allow_nan = bool(allow_nan)

    def _float(self, o):
        if o != o:
            text = 'NaN'
        elif o == _INFINITY:
            text = 'Infinity'
        elif o == -_INFINITY:
            text = '-Infinity'
        else:
            return float.__repr__(o)
        if not self.allow_nan:
            raise ValueError("Out of range float values are not JSON compliant: " + repr(o))
        return text

    def _str(self, s):
        out = self.encoder(s)
        if not isinstance(out, str):
            raise TypeError("encoder() must return a string, not %s" % type(out).__name__)
        return out

    def _scalar(self, o):
        if o is None:
            return 'null'
        if o is True:
            return 'true'
        if o is False:
            return 'false'
        if isinstance(o, str):
            return self._str(o)
        if isinstance(o, int):
            return int.__repr__(o)
        if isinstance(o, float):
            return self._float(o)
        return None

    def _mark(self, o):
        if self.markers is None:
            return None
        marker = id(o)
        if marker in self.markers:
            raise ValueError("Circular reference detected")
        self.markers[marker] = o
        return marker

    def _unmark(self, marker):
        if marker is not None:
            del self.markers[marker]

    def _key(self, key):
        # The text of a dict key, or None for a key that `skipkeys` drops.
        if isinstance(key, str):
            return key
        if isinstance(key, float):
            return self._float(key)
        if key is True:
            return 'true'
        if key is False:
            return 'false'
        if key is None:
            return 'null'
        if isinstance(key, int):
            return int.__repr__(key)
        if self.skipkeys:
            return None
        raise TypeError("keys must be str, int, float, bool or None, not %s"
                        % key.__class__.__name__)

    def __call__(self, obj, current_indent_level):
        # A range converts the level through `__index__` and raises CPython's TypeError.
        level = range(current_indent_level).stop
        chunks = []
        # Each frame is [kind, object, items, index, level, marker, in_value, key].
        frames = []
        pending = (obj, max(level, 0))
        try:
            while pending is not None or frames:
                if pending is not None:
                    value, depth = pending
                    pending = self._value(value, depth, chunks, frames)
                    continue
                pending = self._advance(frames[-1], chunks, frames)
        except BaseException as exc:
            for frame in reversed(frames):
                if not frame[6]:
                    continue
                name = type(frame[1]).__name__
                if frame[0] == 'list':
                    exc.add_note('when serializing %s item %d' % (name, frame[3] - 1))
                elif frame[0] == 'dict':
                    exc.add_note('when serializing %s item %r' % (name, frame[7]))
                else:
                    exc.add_note('when serializing %s object' % name)
            raise
        return (''.join(chunks),)

    def _value(self, o, depth, chunks, frames):
        text = self._scalar(o)
        if text is not None:
            chunks.append(text)
            return None
        if isinstance(o, (list, tuple)):
            if not o:
                chunks.append('[]')
                return None
            frames.append(['list', o, list(o), 0, depth, self._mark(o), False, None])
            return None
        if isinstance(o, dict):
            if not o:
                chunks.append('{}')
                return None
            items = list(o.items())
            marker = self._mark(o)
            frames.append(['dict', o, items, 0, depth, marker, False, None])
            if self.sort_keys:
                items.sort()
            return None
        marker = self._mark(o)
        frames.append(['object', o, None, 0, depth, marker, True, None])
        return (self.default(o), depth)

    def _advance(self, frame, chunks, frames):
        kind, _, items, index, depth, marker = frame[:6]
        frame[6] = False
        if kind == 'object':
            self._unmark(marker)
            frames.pop()
            return None
        inner = depth + 1
        newline = None if self.indent is None else '\n' + self.indent * inner
        if kind == 'dict':
            while index < len(items) and self._key(items[index][0]) is None:
                index += 1
        if index >= len(items):
            if frame[3] == 0 and kind == 'dict':
                chunks.append('{}')
            elif newline is not None:
                chunks.append('\n' + self.indent * depth + (']' if kind == 'list' else '}'))
            else:
                chunks.append(']' if kind == 'list' else '}')
            self._unmark(marker)
            frames.pop()
            return None
        opening = frame[3] == 0
        if opening:
            chunks.append('[' if kind == 'list' else '{')
            if newline is not None:
                chunks.append(newline)
        elif newline is not None:
            chunks.append(self.item_separator + newline)
        else:
            chunks.append(self.item_separator)
        if kind == 'list':
            frame[3] = index + 1
            frame[6] = True
            return (items[index], inner)
        key, value = items[index]
        chunks.append(self._str(self._key(key)))
        chunks.append(self.key_separator)
        frame[3] = index + 1
        frame[6] = True
        frame[7] = key
        return (value, inner)
