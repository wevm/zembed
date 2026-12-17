"""The parsers behind `string.Formatter`, as CPython's `_string` module."""


def formatter_parser(format_string, /):
    if not isinstance(format_string, str):
        raise TypeError("expected str, got %s" % type(format_string).__name__)
    return iter(_parse(format_string))


def _parse(s):
    out = []
    n = len(s)
    i = 0
    while i < n:
        literal = []
        while i < n:
            c = s[i]
            if c == "{":
                if i + 1 < n and s[i + 1] == "{":
                    literal.append("{")
                    i += 2
                    out.append(("".join(literal), None, None, None))
                    literal = []
                    continue
                break
            if c == "}":
                if i + 1 < n and s[i + 1] == "}":
                    literal.append("}")
                    i += 2
                    out.append(("".join(literal), None, None, None))
                    literal = []
                    continue
                raise ValueError("Single '}' encountered in format string")
            literal.append(c)
            i += 1
        text = "".join(literal)
        if i >= n:
            if text:
                out.append((text, None, None, None))
            break
        # A replacement field: find its matching close brace.
        i += 1
        depth = 1
        start = i
        while i < n:
            c = s[i]
            if c == "[":
                while i < n and s[i] != "]":
                    i += 1
                if i >= n:
                    break
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        if depth != 0:
            raise ValueError("expected '}' before end of string")
        field = s[start:i]
        i += 1
        out.append((text,) + _split_field(field))
    return out


def _split_field(field):
    j = 0
    n = len(field)
    while j < n and field[j] not in "!:":
        if field[j] == "[":
            while j < n and field[j] != "]":
                j += 1
            if j >= n:
                raise ValueError("Missing ']' in format string")
        j += 1
    name = field[:j]
    conv = None
    spec = ""
    if j < n and field[j] == "!":
        if j + 1 >= n:
            raise ValueError("end of string while looking for conversion specifier")
        conv = field[j + 1]
        if j + 2 < n:
            if field[j + 2] != ":":
                raise ValueError("expected ':' after conversion specifier")
            spec = field[j + 3:]
    elif j < n:
        spec = field[j + 1:]
    return (name, spec, conv)


class _FieldNameIterator:
    def __init__(self, rest):
        self._rest = rest
        self._i = 0

    def __iter__(self):
        return self

    def __next__(self):
        s = self._rest
        i = self._i
        n = len(s)
        if i >= n:
            raise StopIteration
        c = s[i]
        if c == ".":
            j = i + 1
            while j < n and s[j] not in ".[":
                j += 1
            name = s[i + 1:j]
            if not name:
                raise ValueError("Empty attribute in format string")
            self._i = j
            return (True, name)
        if c == "[":
            j = s.find("]", i)
            if j < 0:
                raise ValueError("Missing ']' in format string")
            key = s[i + 1:j]
            if not key:
                raise ValueError("Empty attribute in format string")
            self._i = j + 1
            if self._i < n and s[self._i] not in ".[":
                raise ValueError("Only '.' or '[' may follow ']' in format field specifier")
            return (False, int(key) if key.isdigit() else key)
        raise ValueError("Only '.' or '[' may follow ']' in format field specifier")


def formatter_field_name_split(field_name, /):
    if not isinstance(field_name, str):
        raise TypeError("expected str, got %s" % type(field_name).__name__)
    i = 0
    n = len(field_name)
    while i < n and field_name[i] not in ".[":
        i += 1
    first = field_name[:i]
    if first.isdigit() and first:
        first = int(first)
    return first, _FieldNameIterator(field_name[i:])
