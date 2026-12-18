"""The CSV parser and writer behind `csv`, as CPython's `_csv`.

The reader runs CPython's state machine with an end-of-line event after each input line.
The writer quotes and escapes each field by the dialect's rules.
Messages and checks follow CPython 3.15. The state machine and the quoting run natively in
`nat_csv.zig`, and this module keeps the dialects, the checks and the slow paths."""

import _native

QUOTE_MINIMAL, QUOTE_ALL, QUOTE_NONNUMERIC, QUOTE_NONE, QUOTE_STRINGS, QUOTE_NOTNULL = range(6)
_dialects = {}
_field_limit = [128 * 1024]
# The reader's states, numbered as in CPython.
(_START_RECORD, _START_FIELD, _ESCAPED_CHAR, _IN_FIELD, _IN_QUOTED_FIELD,
 _ESCAPE_IN_QUOTED_FIELD, _QUOTE_IN_QUOTED_FIELD, _EAT_CRNL, _AFTER_ESCAPED_CRNL) = range(9)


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


def _dialect_key(d):
    # The dialect as `nat_csv.zig` reads it: code points or -1, then flags and quoting.
    def cp(c):
        return -1 if c is None else ord(c)
    return (cp(d.delimiter), cp(d.quotechar), cp(d.escapechar), int(d.doublequote),
            int(d.skipinitialspace), int(d.strict), d.quoting)


class Reader:
    """CSV reader

Reader objects are responsible for reading and parsing tabular data
in CSV format.
"""

    # `_st` holds [source, line_num, dialect key, fields, field, state, unquoted,
    # _field_limit, Error, the source's fast state], which `nat_csv.zig` reads and writes
    # from the first slot cell.
    __slots__ = ("_st", "dialect")

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_csv.reader' instances")

    def __iter__(self):
        return self

    __next__ = _native.csv_reader_next

    line_num = property(lambda self: self._st[1])

    def _next_slow(self):
        # The native `__next__` calls this for a source it cannot read itself.
        st = self._st
        st[3] = []
        st[4] = ""
        st[5] = _START_RECORD
        st[6] = False
        while True:
            try:
                line = next(st[0])
            except StopIteration:
                if st[4] or st[5] == _IN_QUOTED_FIELD:
                    if self.dialect.strict:
                        raise Error("unexpected end of data")
                    _native.csv_parse_line(st, None)
                    break
                raise
            if not isinstance(line, str):
                raise Error("iterator should return strings, not %s "
                            "(the file should be opened in text mode)" % type(line).__name__)
            if st[3] is None:
                raise Error("iterator has already advanced the reader")
            st[1] += 1
            if _native.csv_parse_line(st, line):
                break
        fields, st[3] = st[3], None
        return fields


class Writer:
    """CSV writer

Writer objects are responsible for generating tabular data
in CSV format from sequence input.
"""

    __slots__ = ("dialect", "_write", "_st")

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_csv.writer' instances")

    def writerow(self, row, /):
        line = _native.csv_join(self._st, row, None)
        if line is NotImplemented:
            line = self._join_slow(row)
        return self._write(line)

    def _join_slow(self, row):
        # Each field's text and quoting, for a row that is not a list or tuple of strings,
        # None, ints and floats.
        try:
            fields = iter(row)
        except TypeError:
            raise Error("iterable expected, not %s" % type(row).__name__) from None
        q = self.dialect.quoting
        texts = []
        quoted = []
        for field in fields:
            if q == QUOTE_NONNUMERIC:
                quoted.append(not _is_number(field))
            elif q == QUOTE_ALL:
                quoted.append(True)
            elif q == QUOTE_STRINGS:
                quoted.append(isinstance(field, str))
            elif q == QUOTE_NOTNULL:
                quoted.append(field is not None)
            else:
                quoted.append(False)
            texts.append(field if field is None or isinstance(field, str) else str(field))
        return _native.csv_join(self._st, texts, quoted)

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
    source = iter(iterable)
    self.dialect = _make_dialect(dialect, kwargs)
    self._st = [source, 0, _dialect_key(self.dialect), None, "", _START_RECORD, False,
                _field_limit, Error, None]
    return self


def writer(fileobj, dialect=None, /, **kwargs):
    """Return a writer object that writes CSV records to `fileobj`."""
    self = object.__new__(Writer)
    write = getattr(fileobj, "write", None)
    if write is None or not callable(write):
        raise TypeError('argument 1 must have a "write" method')
    self._write = write
    self.dialect = _make_dialect(dialect, kwargs)
    self._st = [_dialect_key(self.dialect), self.dialect.lineterminator, Error]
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
