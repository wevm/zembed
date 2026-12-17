"""The CSV parser and writer behind `csv`, as CPython's `_csv`.

The reader runs CPython's state machine one character at a time, with an end-of-line event
after each input line. The writer quotes and escapes each field by the dialect's rules.
Messages and checks follow CPython 3.15."""

QUOTE_MINIMAL, QUOTE_ALL, QUOTE_NONNUMERIC, QUOTE_NONE, QUOTE_STRINGS, QUOTE_NOTNULL = range(6)
_dialects = {}
_field_limit = [128 * 1024]
# The reader's states, numbered as in CPython.
(_START_RECORD, _START_FIELD, _ESCAPED_CHAR, _IN_FIELD, _IN_QUOTED_FIELD,
 _ESCAPE_IN_QUOTED_FIELD, _QUOTE_IN_QUOTED_FIELD, _EAT_CRNL, _AFTER_ESCAPED_CRNL) = range(9)
# The end-of-line event, which no character equals.
_EOL = object()


class Error(Exception):
    __module__ = "_csv"


def _tname(o):
    t = type(o)
    if t.__module__ in ("builtins", "__main__"):
        return t.__qualname__
    return "%s.%s" % (t.__module__, t.__qualname__)


def _char(name, src, default, allow_none):
    if src is _MISSING:
        return default
    if src is None and allow_none:
        return None
    kind = "a unicode character or None" if allow_none else "a unicode character"
    if not isinstance(src, str):
        raise TypeError('"%s" must be %s, not %s' % (name, kind, _tname(src)))
    if len(src) != 1:
        raise TypeError('"%s" must be %s, not a string of length %d' % (name, kind, len(src)))
    return src


def _check_char(name, c, lineterminator, allow_space):
    if c is None:
        return
    if c in "\r\n" or (c == " " and not allow_space):
        raise ValueError("bad %s value" % name)
    if c in lineterminator:
        raise ValueError("bad %s or lineterminator value" % name)


def _check_pair(name1, name2, c1, c2):
    if c1 is not None and c1 == c2:
        raise ValueError("bad %s or %s value" % (name1, name2))


_MISSING = object()
_FIELDS = ("delimiter", "doublequote", "escapechar", "lineterminator", "quotechar", "quoting",
           "skipinitialspace", "strict")


class Dialect:
    """CSV dialect

The Dialect type records CSV parsing and generation options.
"""

    __module__ = "_csv"
    __slots__ = ("_delimiter", "_doublequote", "_escapechar", "_lineterminator", "_quotechar",
                 "_quoting", "_skipinitialspace", "_strict")

    def __new__(cls, dialect=None, delimiter=_MISSING, doublequote=_MISSING,
                escapechar=_MISSING, lineterminator=_MISSING, quotechar=_MISSING,
                quoting=_MISSING, skipinitialspace=_MISSING, strict=_MISSING):
        given = [delimiter, doublequote, escapechar, lineterminator, quotechar, quoting,
                 skipinitialspace, strict]
        if dialect is not None:
            if isinstance(dialect, str):
                dialect = get_dialect(dialect)
            if isinstance(dialect, Dialect) and all(v is _MISSING for v in given):
                return dialect
            for i, name in enumerate(_FIELDS):
                if given[i] is _MISSING:
                    given[i] = getattr(dialect, name, _MISSING)
        self = object.__new__(cls)
        self._init(*given)
        return self

    def _init(self, delimiter, doublequote, escapechar, lineterminator, quotechar, quoting,
              skipinitialspace, strict):
        self._delimiter = _char("delimiter", delimiter, ",", False)
        self._doublequote = True if doublequote is _MISSING else bool(doublequote)
        self._escapechar = _char("escapechar", escapechar, None, True)
        if lineterminator is _MISSING:
            lineterminator = "\r\n"
        elif not isinstance(lineterminator, str):
            raise TypeError('"lineterminator" must be a string, not %s' % _tname(lineterminator))
        self._lineterminator = lineterminator
        self._quotechar = _char("quotechar", quotechar, '"', True)
        if quoting is _MISSING:
            self._quoting = QUOTE_MINIMAL
        elif type(quoting) is not int:
            raise TypeError('"quoting" must be an integer, not %s' % _tname(quoting))
        else:
            self._quoting = quoting
        self._skipinitialspace = False if skipinitialspace is _MISSING else bool(skipinitialspace)
        self._strict = False if strict is _MISSING else bool(strict)
        self._validate(quotechar, quoting)

    def _validate(self, quotechar, quoting):
        if self._quoting not in range(6):
            raise TypeError('bad "quoting" value')
        if quotechar is None and quoting is _MISSING:
            self._quoting = QUOTE_NONE
        if self._quoting != QUOTE_NONE and self._quotechar is None:
            raise TypeError("quotechar must be set if quoting enabled")
        lt = self._lineterminator
        _check_char("delimiter", self._delimiter, lt, True)
        _check_char("escapechar", self._escapechar, lt, not self._skipinitialspace)
        _check_char("quotechar", self._quotechar, lt, not self._skipinitialspace)
        _check_pair("delimiter", "escapechar", self._delimiter, self._escapechar)
        _check_pair("delimiter", "quotechar", self._delimiter, self._quotechar)
        _check_pair("escapechar", "quotechar", self._escapechar, self._quotechar)

    delimiter = property(lambda self: self._delimiter)
    doublequote = property(lambda self: self._doublequote)
    escapechar = property(lambda self: self._escapechar)
    lineterminator = property(lambda self: self._lineterminator)
    quotechar = property(lambda self: self._quotechar)
    quoting = property(lambda self: self._quoting)
    skipinitialspace = property(lambda self: self._skipinitialspace)
    strict = property(lambda self: self._strict)

    def __reduce__(self, *args):
        raise TypeError("cannot pickle '%s' instances" % type(self).__name__)

    __reduce_ex__ = __reduce__


def _make_dialect(dialect, kwargs):
    if dialect is None:
        return Dialect(**kwargs)
    return Dialect(dialect, **kwargs)


class Reader:
    """CSV reader

Reader objects are responsible for reading and parsing tabular data
in CSV format.
"""

    __slots__ = ("dialect", "line_num", "_iter", "_fields", "_field", "_state", "_unquoted")

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_csv.reader' instances")

    def __iter__(self):
        return self

    def __next__(self):
        self._reset()
        while True:
            try:
                line = next(self._iter)
            except StopIteration:
                if self._field or self._state == _IN_QUOTED_FIELD:
                    if self.dialect.strict:
                        raise Error("unexpected end of data")
                    self._save()
                    break
                raise
            if not isinstance(line, str):
                raise Error("iterator should return strings, not %s "
                            "(the file should be opened in text mode)" % type(line).__name__)
            if self._fields is None:
                raise Error("iterator has already advanced the reader")
            self.line_num += 1
            for c in line:
                self._process(c)
            self._process(_EOL)
            if self._state == _START_RECORD:
                break
        fields, self._fields = self._fields, None
        return fields

    def _reset(self):
        self._fields = []
        self._field = []
        self._state = _START_RECORD
        self._unquoted = False

    def _save(self):
        q = self.dialect.quoting
        if self._unquoted and not self._field and q in (QUOTE_NOTNULL, QUOTE_STRINGS):
            field = None
        else:
            field = "".join(self._field)
            if self._unquoted and self._field and q in (QUOTE_NONNUMERIC, QUOTE_STRINGS):
                field = float(field)
            self._field = []
        self._fields.append(field)

    def _add(self, c):
        limit = _field_limit[0]
        if len(self._field) >= limit:
            raise Error("field larger than field limit (%d)" % limit)
        self._field.append(c)

    def _end_line(self, c):
        self._save()
        self._state = _START_RECORD if c is _EOL else _EAT_CRNL

    def _process(self, c):
        state = self._state
        if state == _START_RECORD:
            if c is _EOL:
                return
            if c == "\n" or c == "\r":
                self._state = _EAT_CRNL
                return
            self._state = state = _START_FIELD
        if state == _START_FIELD:
            return self._start_field(c)
        if state == _ESCAPED_CHAR:
            if c == "\n" or c == "\r":
                self._add(c)
                self._state = _AFTER_ESCAPED_CRNL
                return
            self._add("\n" if c is _EOL else c)
            self._state = _IN_FIELD
            return
        if state == _AFTER_ESCAPED_CRNL:
            if c is _EOL:
                return
            state = _IN_FIELD
        if state == _IN_FIELD:
            return self._in_field(c)
        if state == _IN_QUOTED_FIELD:
            return self._in_quoted(c)
        if state == _ESCAPE_IN_QUOTED_FIELD:
            self._add("\n" if c is _EOL else c)
            self._state = _IN_QUOTED_FIELD
            return
        if state == _QUOTE_IN_QUOTED_FIELD:
            return self._quote_in_quoted(c)
        if c is _EOL:
            self._state = _START_RECORD
        elif c != "\n" and c != "\r":
            raise Error("new-line character seen in unquoted field - "
                        "do you need to open the file with newline=''?")

    def _start_field(self, c):
        d = self.dialect
        self._unquoted = True
        if c is _EOL or c == "\n" or c == "\r":
            self._end_line(c)
        elif c == d.quotechar and d.quoting != QUOTE_NONE:
            self._unquoted = False
            self._state = _IN_QUOTED_FIELD
        elif c == d.escapechar:
            self._state = _ESCAPED_CHAR
        elif c == " " and d.skipinitialspace:
            pass
        elif c == d.delimiter:
            self._save()
        else:
            self._add(c)
            self._state = _IN_FIELD

    def _in_field(self, c):
        d = self.dialect
        if c is _EOL or c == "\n" or c == "\r":
            self._end_line(c)
        elif c == d.escapechar:
            self._state = _ESCAPED_CHAR
        elif c == d.delimiter:
            self._save()
            self._state = _START_FIELD
        else:
            self._add(c)
            self._state = _IN_FIELD

    def _in_quoted(self, c):
        d = self.dialect
        if c is _EOL:
            pass
        elif c == d.escapechar:
            self._state = _ESCAPE_IN_QUOTED_FIELD
        elif c == d.quotechar and d.quoting != QUOTE_NONE:
            self._state = _QUOTE_IN_QUOTED_FIELD if d.doublequote else _IN_FIELD
        else:
            self._add(c)

    def _quote_in_quoted(self, c):
        d = self.dialect
        if d.quoting != QUOTE_NONE and c == d.quotechar:
            self._add(c)
            self._state = _IN_QUOTED_FIELD
        elif c == d.delimiter:
            self._save()
            self._state = _START_FIELD
        elif c is _EOL or c == "\n" or c == "\r":
            self._end_line(c)
        elif not d.strict:
            self._add(c)
            self._state = _IN_FIELD
        else:
            raise Error("'%s' expected after '%s'" % (d.delimiter, d.quotechar))


class Writer:
    """CSV writer

Writer objects are responsible for generating tabular data
in CSV format from sequence input.
"""

    __slots__ = ("dialect", "_write")

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_csv.writer' instances")

    def _join(self, parts, field, quoted, first):
        # Append one field to `parts`, quoted or escaped as the dialect requires.
        d = self.dialect
        if not field and d.delimiter == " " and d.skipinitialspace:
            if d.quoting == QUOTE_NONE or (field is None and
                                           d.quoting in (QUOTE_STRINGS, QUOTE_NOTNULL)):
                raise Error("empty field must be quoted if delimiter is a space "
                            "and skipinitialspace is true")
            quoted = True
        out = []
        specials = (d.delimiter, d.escapechar, d.quotechar, "\n", "\r")
        for c in field or "":
            if c in specials or c in d.lineterminator:
                escape = d.quoting == QUOTE_NONE
                if not escape:
                    if c == d.quotechar:
                        if d.doublequote:
                            out.append(c)
                        else:
                            escape = True
                    elif c == d.escapechar:
                        escape = True
                    if not escape:
                        quoted = True
                if escape:
                    if d.escapechar is None:
                        raise Error("need to escape, but no escapechar set")
                    out.append(d.escapechar)
            out.append(c)
        if not first:
            parts.append(d.delimiter)
        if quoted:
            parts.append(d.quotechar + "".join(out) + d.quotechar)
        else:
            parts.append("".join(out))

    def writerow(self, row, /):
        d = self.dialect
        try:
            fields = iter(row)
        except TypeError:
            raise Error("iterable expected, not %s" % type(row).__name__) from None
        parts = []
        count = 0
        null_field = False
        for field in fields:
            q = d.quoting
            if q == QUOTE_NONNUMERIC:
                quoted = not _is_number(field)
            elif q == QUOTE_ALL:
                quoted = True
            elif q == QUOTE_STRINGS:
                quoted = isinstance(field, str)
            elif q == QUOTE_NOTNULL:
                quoted = field is not None
            else:
                quoted = False
            null_field = field is None
            text = field if isinstance(field, str) or null_field else str(field)
            self._join(parts, text, quoted, count == 0)
            count += 1
        if count > 0 and not "".join(parts):
            if d.quoting == QUOTE_NONE or (null_field and
                                           d.quoting in (QUOTE_STRINGS, QUOTE_NOTNULL)):
                raise Error("single empty field record must be quoted")
            parts = []
            self._join(parts, None, True, True)
        return self._write("".join(parts) + d.lineterminator)

    def writerows(self, rows, /):
        for row in rows:
            self.writerow(row)


def _is_number(o):
    # `PyNumber_Check`: an index, int or float, or a complex number.
    t = type(o)
    return (hasattr(t, "__index__") or hasattr(t, "__int__") or hasattr(t, "__float__")
            or isinstance(o, complex))


Reader.__name__ = Reader.__qualname__ = "reader"
Writer.__name__ = Writer.__qualname__ = "writer"
Reader.__module__ = Writer.__module__ = "_csv"


def reader(iterable, dialect=None, /, **kwargs):
    """Return a reader object that iterates over the lines of `iterable`."""
    self = object.__new__(Reader)
    self.line_num = 0
    self._fields = None
    self._iter = iter(iterable)
    self.dialect = _make_dialect(dialect, kwargs)
    self._reset()
    return self


def writer(fileobj, dialect=None, /, **kwargs):
    """Return a writer object that writes CSV records to `fileobj`."""
    self = object.__new__(Writer)
    write = getattr(fileobj, "write", None)
    if write is None or not callable(write):
        raise TypeError('argument 1 must have a "write" method')
    self._write = write
    self.dialect = _make_dialect(dialect, kwargs)
    return self


def register_dialect(name, dialect=None, /, **kwargs):
    if not isinstance(name, str):
        raise TypeError("dialect name must be a string")
    _dialects[name] = _make_dialect(dialect, kwargs)


def unregister_dialect(name):
    if _dialects.pop(name, _MISSING) is _MISSING:
        raise Error("unknown dialect")


def get_dialect(name):
    try:
        return _dialects[name]
    except (KeyError, TypeError):
        raise Error("unknown dialect") from None


def list_dialects():
    return list(_dialects)


def field_size_limit(new_limit=_MISSING):
    old = _field_limit[0]
    if new_limit is not _MISSING:
        if type(new_limit) is not int:
            raise TypeError("limit must be an integer")
        _field_limit[0] = new_limit
    return old
