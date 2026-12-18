"""The tokenizer behind `tokenize`.

`TokenizerIter` lexes Python source from a readline callable and yields the
5-tuples of CPython's C tokenizer iterator: the token type, its text, its
start and end positions, and its physical line. It follows the lexer in
CPython's `Parser/lexer/lexer.c` and the iterator in `Python/Python-tokenize.c`,
including their positions, their quirks and their error messages.
"""

# The token numbers come from the `token` module.
_ENDMARKER = 0
_NAME = 1
_NUMBER = 2
_STRING = 3
_NEWLINE = 4
_INDENT = 5
_DEDENT = 6
_COLON = 11
_OP = 55
_FSTRING_START = 59
_FSTRING_MIDDLE = 60
_FSTRING_END = 61
_TSTRING_START = 62
_TSTRING_MIDDLE = 63
_TSTRING_END = 64
_COMMENT = 65
_NL = 66

_ONE_CHAR = {
    '!': 54, '%': 24, '&': 19, '(': 7, ')': 8, '*': 16, '+': 14, ',': 12,
    '-': 15, '.': 23, '/': 17, ':': 11, ';': 13, '<': 20, '=': 22, '>': 21,
    '@': 49, '[': 9, ']': 10, '^': 32, '{': 25, '|': 18, '}': 26, '~': 31,
}
_TWO_CHARS = {
    '!=': 28, '%=': 40, '&=': 41, '**': 35, '*=': 38, '+=': 36, '-=': 37,
    '->': 51, '//': 47, '/=': 39, ':=': 53, '<<': 33, '<=': 29, '<>': 28,
    '==': 27, '>=': 30, '>>': 34, '@=': 50, '^=': 43, '|=': 42,
}
_THREE_CHARS = {'**=': 46, '...': 52, '//=': 48, '<<=': 44, '>>=': 45}

# The states of `done`, named after the C error codes.
_E_OK = 0
_E_EOF = 1
_E_ERROR = 2

# These mark a line that the fast path read and left to the slow path.
_NOTHING = object()
_STOPPED = object()

_REGULAR = 0
_FSTRING = 1

_TABSIZE = 8
_MAXINDENT = 100
_MAXLEVEL = 200
_MAXFSTRINGLEVEL = 150
_MAX_EXPR_NESTING = 3

_IDENT_ASCII = frozenset(
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_')
_IDENT_START_ASCII = frozenset(
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_')
_XDIGITS = frozenset('0123456789abcdefABCDEF')
_SPACES = frozenset(' \t\x0c')
_PREFIX_B = frozenset('bB')
_PREFIX_U = frozenset('uU')
_PREFIX_R = frozenset('rR')
_PREFIX_F = frozenset('fF')
_PREFIX_T = frozenset('tT')
_FSTRING_PUNCT = frozenset(':}!{')
_OPENERS = frozenset('([{')
_CLOSERS = frozenset(')]}')
_MIDDLE_STOPS = frozenset('{}\\\n')
_DIGITS = frozenset('0123456789')
# These characters lex as operators on their own or in pairs and triples.
_SIMPLE_OPS = frozenset('!%&()*+,-/:;<=>@[]^{|}~$?`')
_PAIRS = {')': '(', ']': '[', '}': '{'}
_PLAIN_PREFIXES = frozenset(
    ['r', 'R', 'b', 'B', 'u', 'U', 'br', 'bR', 'Br', 'BR', 'rb', 'rB', 'Rb', 'RB'])


def _is_ident_char(c):
    return c in _IDENT_ASCII or c >= '\x80'


def _blen(text):
    # The C tokenizer measures columns in UTF-8 bytes.
    if text.isascii():
        return len(text)
    return len(text.encode('utf-8', 'surrogatepass'))


def _char_count(line, start, end):
    # This mirrors `_PyPegen_byte_offset_to_character_offset_line`: it counts
    # the characters in the UTF-8 bytes of `line` between two byte offsets.
    if line.isascii():
        return end - start if end > start else 0
    data = line.encode('utf-8', 'surrogatepass')
    size = len(data)
    count = 0
    while start < end:
        ch = data[start] if 0 <= start < size else 0
        if ch < 0x80:
            start += 1
        elif ch & 0xe0 == 0xc0:
            start += 2
        elif ch & 0xf0 == 0xe0:
            start += 3
        elif ch & 0xf8 == 0xf0:
            start += 4
        else:
            start += 1
        count += 1
    return count


class _Mode:
    # One entry of the mode stack: the regular mode at the bottom, then one
    # entry for each open f-string or t-string.
    __slots__ = ('kind', 'curly_bracket_depth', 'curly_bracket_expr_start_depth',
                 'quote', 'quote_size', 'raw', 'start', 'multi_line_start',
                 'first_line', 'in_format_spec', 'tstring')

    def __init__(self):
        self.kind = _REGULAR
        self.curly_bracket_depth = 0
        self.curly_bracket_expr_start_depth = 0
        self.quote = ''
        self.quote_size = 0
        self.raw = False
        self.start = 0
        self.multi_line_start = 0
        self.first_line = 0
        self.in_format_spec = False
        self.tstring = False


class TokenizerIter:
    """Iterates over the tokens of the source that `readline` returns.

    `readline` returns one line per call as a `str`, or as `bytes` that
    `encoding` decodes when `encoding` is given. An empty line or
    `StopIteration` ends the source. With `extra_tokens`, the iterator also
    yields COMMENT and NL tokens and reports every operator as OP, as the
    `tokenize` module expects.
    """

    def __init__(self, readline, /, *, extra_tokens=False, encoding=None):
        if encoding is not None and not isinstance(encoding, str):
            raise TypeError(
                "TokenizerIter() argument 'encoding' must be str, not "
                + type(encoding).__name__)
        self._readline = readline
        self._extra = bool(extra_tokens)
        self._encoding = encoding
        # The buffer holds the lines of the current token. It restarts when
        # a line begins outside any token and outside any f-string.
        self._buf = ''
        self._buf_ascii = True
        self._cur = 0
        self._inp = 0
        self._start = None
        self._line_start = 0
        self._multi_line_start = 0
        self._lineno = 0
        self._first_lineno = 0
        self._done = _E_OK
        self._implicit_newline = False
        self._atbol = True
        self._pendin = 0
        self._indstack = [0]
        self._altindstack = [0]
        self._level = 0
        self._parenstack = []
        self._parenlinenostack = []
        self._comment_newline = False
        self._modes = [_Mode()]
        self._last_line = None
        self._last_lineno = 0
        self._byte_col_offset_diff = 0
        self._pending = _NOTHING
        self._gen = self._generate()

    def __iter__(self):
        return self._gen

    def __next__(self):
        return next(self._gen)

    def _generate(self):
        # The interpreter makes attribute and global lookups costly, so the
        # common lines and tokens of plain ASCII code take a fast path that
        # keeps the lexer state in locals. Every other token goes through the
        # port of the C lexer, which keeps its state on `self`, and the
        # locals are written back before and read again after it runs.
        extra = self._extra
        modes = self._modes
        readline = self._readline
        encoding = self._encoding
        indstack = self._indstack
        altindstack = self._altindstack
        parenstack = self._parenstack
        parenlinenostack = self._parenlinenostack
        str_type = str
        bytes_type = bytes
        stopped = _STOPPED
        type_of = type
        ident = _IDENT_ASCII
        ident_start = _IDENT_START_ASCII
        simple_ops = _SIMPLE_OPS
        digits = _DIGITS
        one_char = _ONE_CHAR
        two_chars = _TWO_CHARS
        three_chars = _THREE_CHARS
        openers = _OPENERS
        closers = _CLOSERS
        pairs = _PAIRS
        plain_prefixes = _PLAIN_PREFIXES
        buf = ''
        inp = 0
        cur = 0
        line_start = 0
        lineno = 0
        level = 0
        implicit = False
        buf_ascii = True
        atbol = True
        fast = True
        last_line = None
        last_lineno = 0
        while True:
            if fast:
                kind = -1
                filled = False
                ready = False
                blankline = False
                changes = 0
                if atbol:
                    if cur == inp:
                        try:
                            raw = readline()
                        except StopIteration:
                            raw = stopped
                        line = ''
                        if encoding is None:
                            if type_of(raw) is str_type:
                                line = raw
                        elif type_of(raw) is bytes_type:
                            line = raw.decode(encoding, 'replace')
                        if not line or line.find('\0') >= 0 or not line.isascii():
                            # The slow path reads this line again, and it reports
                            # the end of the source and every error.
                            self._pending = raw
                        else:
                            filled = True
                            buf = line
                            inp = len(line)
                            implicit = line[-1] != '\n'
                            if implicit:
                                buf = line + '\n'
                                inp += 1
                            buf_ascii = True
                            cur = line_start = 0
                            lineno += 1
                            pos = 0
                            while buf[pos] == ' ':
                                pos += 1
                            c = buf[pos]
                            if c != '\t' and c != '\x0c' and c != '\\':
                                blankline = c == '#' or c == '\n' or c == '\r'
                                if (blankline or level != 0
                                        or (pos == indstack[-1] and pos == altindstack[-1])):
                                    cur = pos
                                    atbol = False
                                    ready = True
                                elif pos > indstack[-1]:
                                    if pos > altindstack[-1] and len(indstack) < _MAXINDENT:
                                        indstack.append(pos)
                                        altindstack.append(pos)
                                        cur = pos
                                        atbol = False
                                        changes = 1
                                else:
                                    depth = len(indstack) - 1
                                    while depth > 0 and pos < indstack[depth]:
                                        depth -= 1
                                    if pos == indstack[depth] and pos == altindstack[depth]:
                                        changes = depth + 1 - len(indstack)
                                        del indstack[depth + 1:]
                                        del altindstack[depth + 1:]
                                        cur = pos
                                        atbol = False
                                if changes:
                                    last_line = buf[:inp - 1] if implicit else buf
                                    last_lineno = lineno
                                    self._byte_col_offset_diff = 0
                                    if changes > 0:
                                        if extra:
                                            yield (5, buf[:pos], (lineno, 0), (lineno, pos),
                                                   last_line)
                                        else:
                                            yield (5, '', (lineno, -1), (lineno, -1), last_line)
                                    else:
                                        if extra:
                                            token = (6, '', (lineno, pos), (lineno, pos),
                                                     last_line)
                                        else:
                                            token = (6, '', (lineno, -1), (lineno, -1),
                                                     last_line)
                                        while changes:
                                            changes += 1
                                            yield token
                                    continue
                elif cur < inp:
                    c = buf[cur]
                    while c == ' ' or c == '\t' or c == '\x0c':
                        cur += 1
                        c = buf[cur]
                    ready = True
                if ready and buf_ascii:
                    start = cur
                    if c in ident_start:
                        end = cur + 1
                        while buf[end] in ident:
                            end += 1
                        nxt = buf[end]
                        if nxt == '"' or nxt == "'":
                            if buf[start:end] in plain_prefixes:
                                kind = -2
                                quote_at = end
                        elif nxt < '\x80':
                            kind = 1
                    elif c == '"' or c == "'":
                        kind = -2
                        quote_at = cur
                    elif c == '\n':
                        end = cur + 1
                        if blankline or level > 0:
                            if extra:
                                self._comment_newline = False
                                kind = 66
                            else:
                                cur = end
                                atbol = True
                                continue
                        elif extra and self._comment_newline:
                            self._comment_newline = False
                            kind = 66
                        else:
                            kind = 4
                            end = cur
                        atbol = True
                    elif c == '#':
                        if extra:
                            end = buf.find('\n', cur)
                            carriage = buf.find('\r', cur, end)
                            if carriage >= 0:
                                end = carriage
                            self._comment_newline = blankline
                            kind = 65
                    elif c in simple_ops:
                        kind = two_chars.get(buf[cur:cur + 2])
                        if kind is not None:
                            end = cur + 3
                            kind3 = three_chars.get(buf[cur:end])
                            if kind3 is None:
                                end -= 1
                            else:
                                kind = kind3
                        else:
                            end = cur + 1
                            kind = one_char.get(c, 55)
                            if c in openers:
                                if level < _MAXLEVEL:
                                    parenstack.append(c)
                                    parenlinenostack.append(lineno)
                                    level += 1
                                else:
                                    kind = -1
                            elif c in closers:
                                if level > 0 and (extra or parenstack[-1] == pairs[c]):
                                    parenstack.pop()
                                    parenlinenostack.pop()
                                    level -= 1
                                elif not extra or level > 0:
                                    kind = -1
                    elif c == '.':
                        nxt = buf[cur + 1]
                        if nxt not in digits:
                            if nxt == '.' and buf[cur + 2] == '.':
                                end = cur + 3
                                kind = 52
                            else:
                                end = cur + 1
                                kind = 23
                    elif c in digits and c != '0':
                        end = cur + 1
                        while buf[end] in digits:
                            end += 1
                        nxt = buf[end]
                        if nxt not in ident and nxt != '.':
                            kind = 2
                    if kind == -2:
                        # This lexes a string literal that ends on its line.
                        kind = -1
                        quote = buf[quote_at]
                        pos = quote_at + 1
                        triple = buf[pos] == quote and buf[pos + 1] == quote
                        if triple:
                            pos += 2
                        while True:
                            end = buf.find(quote, pos)
                            newline = buf.find('\n', pos)
                            if end < 0 or end > newline:
                                break
                            slash = buf.find('\\', pos, end)
                            if slash >= 0:
                                nxt = buf[slash + 1]
                                if nxt == '\n' or nxt == '\r':
                                    break
                                pos = slash + 2
                            elif not triple:
                                end += 1
                                kind = 3
                                break
                            elif buf[end + 1] == quote and buf[end + 2] == quote:
                                end += 3
                                kind = 3
                                break
                            else:
                                pos = end + 1
                if kind >= 0:
                    if lineno != last_lineno:
                        last_line = buf[line_start:inp - 1] if implicit else buf[line_start:inp]
                        last_lineno = lineno
                        self._byte_col_offset_diff = 0
                    text = buf[start:end]
                    col = start - line_start
                    end_col = end - line_start
                    if kind == 4:
                        if extra:
                            text = '' if implicit else '\n'
                            end_col += 1
                        end = start + 1
                    elif extra:
                        if kind == 66:
                            if implicit:
                                text = ''
                        elif 6 < kind < 55:
                            kind = 55
                    cur = end
                    yield (kind, text, (lineno, col), (lineno, end_col), last_line)
                    continue
                if filled:
                    # The slow path reads the indentation again, since it
                    # decides whether the line is blank.
                    cur = line_start
                    atbol = True
            self._buf = buf
            self._inp = inp
            self._cur = cur
            self._line_start = line_start
            self._lineno = lineno
            self._level = level
            self._implicit_newline = implicit
            self._buf_ascii = buf_ascii
            self._atbol = atbol
            self._last_line = last_line
            self._last_lineno = last_lineno
            mode = modes[-1]
            if mode.kind == _REGULAR:
                kind, p_start, p_end = self._normal(mode)
            else:
                kind, p_start, p_end = self._fstring(mode)
            token = self._make(kind, p_start, p_end)
            buf = self._buf
            inp = self._inp
            cur = self._cur
            line_start = self._line_start
            lineno = self._lineno
            level = self._level
            implicit = self._implicit_newline
            buf_ascii = self._buf_ascii
            atbol = self._atbol
            last_line = self._last_line
            last_lineno = self._last_lineno
            fast = len(modes) == 1 and self._pendin == 0 and self._done == _E_OK
            if token is None:
                return
            yield token
            if kind == _ENDMARKER:
                return

    def _make(self, kind, p_start, p_end):
        buf = self._buf
        extra = self._extra
        if p_start is None:
            text = ''
        else:
            text = buf[p_start:p_end]
        trailing = kind == _ENDMARKER or (kind == _DEDENT and self._done == _E_EOF)
        string_lit = kind == _STRING or kind == _FSTRING_MIDDLE or kind == _TSTRING_MIDDLE
        line_start = self._multi_line_start if string_lit else self._line_start
        line_changed = True
        if extra and trailing:
            line = ''
        elif self._lineno != self._last_lineno:
            size = self._inp - line_start
            if size >= 1 and self._implicit_newline:
                size -= 1
            line = buf[line_start:line_start + size] if size > 0 else ''
            self._last_line = line
            self._byte_col_offset_diff = 0
        else:
            line = self._last_line
            line_changed = False
        if line is None:
            # The C iterator ends without an exception when it has no line.
            return None
        lineno = self._first_lineno if string_lit else self._lineno
        end_lineno = self._lineno
        col = -1
        end_col = -1
        byte_offset = -1
        ascii_buf = self._buf_ascii
        if p_start is not None and p_start >= line_start:
            if ascii_buf:
                byte_offset = p_start - line_start
            else:
                byte_offset = _blen(buf[line_start:p_start])
            if line_changed:
                col = p_start - line_start
                self._byte_col_offset_diff = byte_offset - col
            else:
                col = byte_offset - self._byte_col_offset_diff
        tok_line_start = self._line_start
        if p_end is not None and p_end >= tok_line_start:
            if ascii_buf:
                end_byte = p_end - tok_line_start
            else:
                end_byte = _blen(buf[tok_line_start:p_end])
            if lineno == end_lineno:
                count = _char_count(line, byte_offset, end_byte)
                end_col = col + count
                if ascii_buf:
                    size = p_end - p_start
                else:
                    size = _blen(buf[p_start:p_end])
                self._byte_col_offset_diff += size - count
            else:
                end_col = p_end - tok_line_start
                self._byte_col_offset_diff += end_byte - end_col
        self._last_lineno = lineno
        if extra:
            if trailing:
                lineno = end_lineno = lineno + 1
                col = end_col = 0
            if _DEDENT < kind < _OP:
                kind = _OP
            elif kind == _NEWLINE:
                if not self._implicit_newline:
                    if buf[self._start] == '\r':
                        text = '\r\n'
                    else:
                        text = '\n'
                end_col += 1
            elif kind == _NL:
                if self._implicit_newline:
                    text = ''
        return (kind, text, (lineno, col), (end_lineno, end_col), line)

    def _read(self):
        # This returns the next line, or an empty string at the end.
        raw = self._pending
        if raw is _NOTHING:
            try:
                raw = self._readline()
            except StopIteration:
                return ''
        else:
            self._pending = _NOTHING
            if raw is _STOPPED:
                return ''
        encoding = self._encoding
        if encoding is not None:
            if not isinstance(raw, bytes):
                raise TypeError('readline() returned a non-bytes object')
            return raw.decode(encoding, 'replace')
        if not isinstance(raw, str):
            raise TypeError('readline() returned a non-string object')
        return raw

    def _underflow(self):
        if self._start is None and len(self._modes) == 1:
            self._buf = ''
            self._buf_ascii = True
            self._cur = self._inp = 0
        line = self._read()
        if not line:
            self._done = _E_EOF
            return False
        if not line.isascii():
            # A lone surrogate has no UTF-8 form, so the C reader rejects it.
            line.encode('utf-8')
            self._buf_ascii = False
        self._implicit_newline = False
        if line[-1] != '\n':
            line += '\n'
            self._implicit_newline = True
        self._buf += line
        self._inp = len(self._buf)
        self._lineno += 1
        return True

    def _nextc(self):
        cur = self._cur
        if cur < self._inp:
            self._cur = cur + 1
            return self._buf[cur]
        if self._done != _E_OK:
            return ''
        if not self._underflow():
            self._cur = self._inp
            return ''
        cur = self._cur
        self._line_start = cur
        if self._buf.find('\0', cur) >= 0:
            self._syntaxerror('source code cannot contain null bytes')
        self._cur = cur + 1
        return self._buf[cur]

    def _backup(self, c):
        if c:
            self._cur -= 1

    def _syntaxerror(self, msg, col_offset=-1, end_col_offset=-1):
        buf = self._buf
        line_start = self._line_start
        if col_offset == -1:
            col_offset = len(buf[line_start:self._cur])
        if end_col_offset == -1:
            end_col_offset = col_offset
        end = len(buf)
        for stop in ('\n', '\0'):
            found = buf.find(stop, line_start, end)
            if found >= 0:
                end = found
        text = buf[line_start:end]
        self._done = _E_ERROR
        raise SyntaxError(msg, ('<string>', self._lineno, col_offset, text,
                                self._lineno, end_col_offset))

    def _known_range_error(self, msg, end):
        buf = self._buf
        line_start = self._line_start
        self._syntaxerror(msg, _blen(buf[line_start:self._start]) + 1,
                          _blen(buf[line_start:end]))

    def _tokerror(self, cls, msg):
        # This mirrors `_tokenizer_error`, which reports the whole buffer.
        error_line = self._buf[:self._inp - 1]
        self._done = _E_ERROR
        raise cls(msg, ('<string>', self._lineno, len(error_line) + 1,
                        error_line, None, None))

    def _eof_error(self):
        error = SyntaxError('unexpected EOF in multi-line statement')
        error.filename = '<string>'
        error.lineno = self._lineno
        error.end_lineno = self._lineno
        error.offset = _blen(self._buf[:self._inp])
        self._done = _E_ERROR
        raise error

    def _warn(self, msg, error_msg):
        import warnings
        try:
            warnings.warn_explicit(msg, SyntaxWarning, '<string>', self._lineno)
        except SyntaxWarning:
            self._syntaxerror(error_msg)

    def _continuation_line(self):
        c = self._nextc()
        if c == '\r':
            c = self._nextc()
        if c != '\n':
            self._tokerror(SyntaxError,
                           'unexpected character after line continuation character')
        c = self._nextc()
        if not c:
            self._cur = self._inp
            self._eof_error()
        self._backup(c)
        return c

    def _indentation(self):
        # This measures the indentation of a new line and queues indents or
        # dedents. It returns whether the line holds only a comment or spaces.
        col = 0
        altcol = 0
        cont_line_col = 0
        while True:
            c = self._nextc()
            if c == ' ':
                col += 1
                altcol += 1
            elif c == '\t':
                col = (col // _TABSIZE + 1) * _TABSIZE
                altcol += 1
            elif c == '\x0c':
                col = altcol = 0
            elif c == '\\':
                # The first backslash after the indentation fixes the level.
                cont_line_col = cont_line_col or col
                c = self._continuation_line()
            else:
                break
        self._backup(c)
        blankline = c == '#' or c == '\n' or c == '\r'
        if blankline or self._level != 0:
            return blankline
        if cont_line_col:
            col = altcol = cont_line_col
        indstack = self._indstack
        altindstack = self._altindstack
        if col == indstack[-1]:
            if altcol != altindstack[-1]:
                self._tabspace()
        elif col > indstack[-1]:
            if len(indstack) >= _MAXINDENT:
                self._cur = self._inp
                self._tokerror(IndentationError, 'too many levels of indentation')
            if altcol <= altindstack[-1]:
                self._tabspace()
            self._pendin += 1
            indstack.append(col)
            altindstack.append(altcol)
        else:
            while len(indstack) > 1 and col < indstack[-1]:
                self._pendin -= 1
                indstack.pop()
                altindstack.pop()
            if col != indstack[-1]:
                self._cur = self._inp
                self._tokerror(IndentationError,
                               'unindent does not match any outer indentation level')
            if altcol != altindstack[-1]:
                self._tabspace()
        return False

    def _tabspace(self):
        self._cur = self._inp
        self._tokerror(TabError, 'inconsistent use of tabs and spaces in indentation')

    def _normal(self, mode):
        extra = self._extra
        while True:
            self._start = None
            blankline = False
            if self._atbol:
                self._atbol = False
                blankline = self._indentation()
            self._start = self._cur
            pendin = self._pendin
            if pendin != 0:
                cur = self._cur
                if pendin < 0:
                    self._pendin = pendin + 1
                    if extra:
                        return (_DEDENT, cur, cur)
                    return (_DEDENT, None, None)
                self._pendin = pendin - 1
                if extra:
                    return (_INDENT, 0, cur)
                return (_INDENT, None, None)
            # The C lexer peeks here, which can read the next line.
            self._backup(self._nextc())
            while True:
                result = self._again(mode, blankline)
                if result is None:
                    # A line continuation reads the next line.
                    continue
                if result is False:
                    break
                return result

    def _again(self, mode, blankline):
        # This lexes one token after any indentation. It returns None to
        # restart after a line continuation and False to restart at the next
        # line after a blank line.
        extra = self._extra
        self._start = None
        buf = self._buf
        cur = self._cur
        inp = self._inp
        while cur < inp and buf[cur] in _SPACES:
            cur += 1
        self._cur = cur
        c = self._nextc()
        while c in _SPACES and c:
            c = self._nextc()
        start = self._cur - 1
        self._start = start
        buf = self._buf
        if c == '#':
            cur = self._cur
            end = buf.find('\n', cur)
            if end < 0:
                end = self._inp
            carriage = buf.find('\r', cur, end)
            if carriage >= 0:
                end = carriage
            self._cur = end
            if extra:
                self._comment_newline = blankline
                return (_COMMENT, start, end)
            c = self._nextc()

        if not c:
            if self._level:
                self._eof_error()
            return (_ENDMARKER, None, None)

        if c in _IDENT_START_ASCII or c >= '\x80':
            return self._name(c)

        if c == '\r':
            c = self._nextc()

        if c == '\n':
            self._atbol = True
            if blankline or self._level > 0:
                if extra:
                    self._comment_newline = False
                    return (_NL, start, self._cur)
                return False
            if self._comment_newline and extra:
                self._comment_newline = False
                return (_NL, start, self._cur)
            return (_NEWLINE, start, self._cur - 1)

        if c == '.':
            c = self._nextc()
            if '0' <= c <= '9':
                return self._number_rest(c, 1)
            if c == '.':
                c = self._nextc()
                if c == '.':
                    return (52, start, self._cur)
                self._backup(c)
                self._backup('.')
            else:
                self._backup(c)
            return (23, start, self._cur)

        if '0' <= c <= '9':
            return self._number(c)

        if c == "'" or c == '"':
            return self._string(c)

        if c == '\\':
            self._continuation_line()
            return None

        return self._operator(c, mode)

    def _name(self, c):
        saw_b = saw_r = saw_u = saw_f = saw_t = False
        while True:
            if not saw_b and c in _PREFIX_B:
                saw_b = True
            elif not saw_u and c in _PREFIX_U:
                saw_u = True
            elif not saw_r and c in _PREFIX_R:
                saw_r = True
            elif not saw_f and c in _PREFIX_F:
                saw_f = True
            elif not saw_t and c in _PREFIX_T:
                saw_t = True
            else:
                break
            c = self._nextc()
            if c == '"' or c == "'":
                self._check_prefixes(saw_b, saw_r, saw_u, saw_f, saw_t)
                if saw_f or saw_t:
                    return self._fstring_start(c)
                return self._string(c)
        buf = self._buf
        cur = self._cur - 1
        inp = self._inp
        nonascii = False
        while cur < inp:
            ch = buf[cur]
            if ch in _IDENT_ASCII:
                cur += 1
            elif ch >= '\x80':
                nonascii = True
                cur += 1
            else:
                break
        self._cur = cur
        if nonascii and not self._extra:
            self._verify_identifier()
        return (_NAME, self._start, self._cur)

    def _check_prefixes(self, saw_b, saw_r, saw_u, saw_f, saw_t):
        pairs = ((saw_u and saw_b, 'u', 'b'), (saw_u and saw_r, 'u', 'r'),
                 (saw_u and saw_f, 'u', 'f'), (saw_u and saw_t, 'u', 't'),
                 (saw_b and saw_f, 'b', 'f'), (saw_b and saw_t, 'b', 't'),
                 (saw_f and saw_t, 'f', 't'))
        for bad, first, second in pairs:
            if bad:
                self._known_range_error(
                    "'%s' and '%s' prefixes are incompatible" % (first, second),
                    self._cur)

    def _verify_identifier(self):
        start = self._start
        text = self._buf[start:self._cur]
        if text.isidentifier():
            return
        invalid = 0
        while invalid < len(text) and text[:invalid + 1].isidentifier():
            invalid += 1
        ch = text[invalid]
        self._cur = start + invalid + 1
        if ch.isprintable():
            self._syntaxerror("invalid character '%s' (U+%04X)" % (ch, ord(ch)))
        self._syntaxerror('invalid non-printable character U+%04X' % ord(ch))

    def _decimal_tail(self):
        while True:
            c = self._nextc()
            while '0' <= c <= '9':
                c = self._nextc()
            if c != '_':
                return c
            c = self._nextc()
            if not '0' <= c <= '9':
                self._backup(c)
                self._syntaxerror('invalid decimal literal')

    def _lookahead(self, test):
        buf = self._buf
        cur = self._cur
        if not buf.startswith(test, cur):
            return False
        after = cur + len(test)
        return after >= self._inp or not _is_ident_char(buf[after])

    def _verify_end_of_number(self, c, kind):
        if self._extra:
            return
        found = False
        if c == 'a':
            found = self._lookahead('nd')
        elif c == 'e':
            found = self._lookahead('lse')
        elif c == 'f':
            found = self._lookahead('or')
        elif c == 'i':
            c2 = self._nextc()
            found = c2 == 'f' or c2 == 'n' or c2 == 's'
            self._backup(c2)
        elif c == 'o':
            found = self._lookahead('r')
        elif c == 'n':
            found = self._lookahead('ot')
        msg = 'invalid %s literal' % kind
        if found:
            self._backup(c)
            self._warn(msg, msg)
            self._nextc()
        elif c and c < '\x80' and c in _IDENT_ASCII:
            self._backup(c)
            self._syntaxerror(msg)

    def _radix(self, digits, kind, check_digit):
        # This lexes the digits after 0x, 0o or 0b.
        c = self._nextc()
        while True:
            if c == '_':
                c = self._nextc()
            if c not in digits or not c:
                if check_digit and '0' <= c <= '9':
                    self._syntaxerror("invalid digit '%s' in %s literal" % (c, kind))
                self._backup(c)
                self._syntaxerror('invalid %s literal' % kind)
            c = self._nextc()
            while c in digits and c:
                c = self._nextc()
            if c != '_':
                break
        if check_digit and '0' <= c <= '9':
            self._syntaxerror("invalid digit '%s' in %s literal" % (c, kind))
        self._verify_end_of_number(c, kind)
        self._backup(c)
        return (_NUMBER, self._start, self._cur)

    def _number(self, c):
        if c != '0':
            return self._number_rest(self._decimal_tail(), 0)
        c = self._nextc()
        if c == 'x' or c == 'X':
            return self._radix(_XDIGITS, 'hexadecimal', False)
        if c == 'o' or c == 'O':
            return self._radix('01234567', 'octal', True)
        if c == 'b' or c == 'B':
            return self._radix('01', 'binary', True)
        nonzero = False
        while True:
            if c == '_':
                c = self._nextc()
                if not '0' <= c <= '9':
                    self._backup(c)
                    self._syntaxerror('invalid decimal literal')
            if c != '0':
                break
            c = self._nextc()
        zeros_end = self._cur
        if '0' <= c <= '9':
            nonzero = True
            c = self._decimal_tail()
        if c == '.':
            return self._number_rest(self._nextc(), 1)
        if c == 'e' or c == 'E':
            return self._number_rest(c, 2)
        if c == 'j' or c == 'J':
            return self._number_rest(c, 3)
        if nonzero and not self._extra:
            self._backup(c)
            self._known_range_error(
                'leading zeros in decimal integer literals are not permitted; '
                'use an 0o prefix for octal integers', zeros_end)
        self._verify_end_of_number(c, 'decimal')
        self._backup(c)
        return (_NUMBER, self._start, self._cur)

    def _number_rest(self, c, stage):
        # The stages are the C lexer's labels: 0 follows the integer part,
        # 1 is the fraction, 2 the exponent and 3 the imaginary suffix.
        if stage == 0 and c == '.':
            c = self._nextc()
            stage = 1
        if stage == 1:
            if '0' <= c <= '9':
                c = self._decimal_tail()
            stage = 0
        if stage == 0 and (c == 'e' or c == 'E'):
            stage = 2
        if stage == 2:
            e = c
            c = self._nextc()
            if c == '+' or c == '-':
                c = self._nextc()
                if not '0' <= c <= '9':
                    self._backup(c)
                    self._syntaxerror('invalid decimal literal')
            elif not '0' <= c <= '9':
                self._backup(c)
                self._verify_end_of_number(e, 'decimal')
                self._backup(e)
                return (_NUMBER, self._start, self._cur)
            c = self._decimal_tail()
        if stage == 3 or c == 'j' or c == 'J':
            c = self._nextc()
            self._verify_end_of_number(c, 'imaginary')
        else:
            self._verify_end_of_number(c, 'decimal')
        self._backup(c)
        return (_NUMBER, self._start, self._cur)

    def _fstring_start(self, quote):
        quote_size = 1
        self._first_lineno = self._lineno
        self._multi_line_start = self._line_start
        after_quote = self._nextc()
        if after_quote == quote:
            after_after_quote = self._nextc()
            if after_after_quote == quote:
                quote_size = 3
            else:
                self._backup(after_after_quote)
                self._backup(after_quote)
        if after_quote != quote:
            self._backup(after_quote)
        start = self._start
        if len(self._modes) >= _MAXFSTRINGLEVEL:
            self._syntaxerror('too many nested f-strings or t-strings')
        buf = self._buf
        mode = _Mode()
        mode.kind = _FSTRING
        mode.quote = quote
        mode.quote_size = quote_size
        mode.start = start
        mode.multi_line_start = self._line_start
        mode.first_line = self._lineno
        first = buf[start]
        second = buf[start + 1]
        if first == 't' or first == 'T':
            mode.raw = second == 'r' or second == 'R'
            mode.tstring = True
        elif first == 'f' or first == 'F':
            mode.raw = second == 'r' or second == 'R'
        else:
            mode.raw = True
            mode.tstring = second == 't' or second == 'T'
        mode.curly_bracket_expr_start_depth = -1
        self._modes.append(mode)
        if mode.tstring:
            return (_TSTRING_START, start, self._cur)
        return (_FSTRING_START, start, self._cur)

    def _string(self, quote):
        quote_size = 1
        end_quote_size = 0
        has_escaped_quote = False
        self._first_lineno = self._lineno
        self._multi_line_start = self._line_start
        c = self._nextc()
        if c == quote:
            c = self._nextc()
            if c == quote:
                quote_size = 3
            else:
                end_quote_size = 1
        if c != quote:
            self._backup(c)
        while end_quote_size != quote_size:
            if end_quote_size == 0:
                # This skips the characters that need no attention.
                buf = self._buf
                cur = self._cur
                inp = self._inp
                end = buf.find(quote, cur, inp)
                if end < 0:
                    end = inp
                slash = buf.find('\\', cur, end)
                if slash >= 0:
                    end = slash
                if quote_size == 1:
                    newline = buf.find('\n', cur, end)
                    if newline >= 0:
                        end = newline
                self._cur = end
            c = self._nextc()
            if not c or (quote_size == 1 and c == '\n'):
                self._cur = self._start + 1
                self._line_start = self._multi_line_start
                detected = self._lineno
                self._lineno = self._first_lineno
                if len(self._modes) > 1:
                    mode = self._modes[-1]
                    if mode.quote == quote and mode.quote_size == quote_size:
                        self._syntaxerror("%s-string: expecting '}'" % self._prefix())
                if quote_size == 3:
                    self._syntaxerror('unterminated triple-quoted string literal'
                                      ' (detected at line %d)' % detected)
                if has_escaped_quote:
                    self._syntaxerror('unterminated string literal (detected at line %d);'
                                      ' perhaps you escaped the end quote?' % detected)
                self._syntaxerror('unterminated string literal (detected at line %d)'
                                  % detected)
            if c == quote:
                end_quote_size += 1
            else:
                end_quote_size = 0
                if c == '\\':
                    c = self._nextc()
                    if c == quote:
                        has_escaped_quote = True
                    if c == '\r':
                        c = self._nextc()
        return (_STRING, self._start, self._cur)

    def _prefix(self):
        return 't' if self._modes[-1].tstring else 'f'

    def _operator(self, c, mode):
        start = self._start
        inside = len(self._modes) > 1
        if inside and c in _FSTRING_PUNCT and mode.curly_bracket_expr_start_depth >= 0:
            cursor = mode.curly_bracket_depth - (c != '{')
            if c == ':' and cursor == mode.curly_bracket_expr_start_depth:
                mode.kind = _FSTRING
                mode.in_format_spec = True
                return (_COLON, start, self._cur)
        c2 = self._nextc()
        kind = _TWO_CHARS.get(c + c2)
        if kind is not None:
            c3 = self._nextc()
            kind3 = _THREE_CHARS.get(c + c2 + c3)
            if kind3 is not None:
                kind = kind3
            else:
                self._backup(c3)
            return (kind, start, self._cur)
        self._backup(c2)
        if c in _OPENERS:
            if self._level >= _MAXLEVEL:
                self._syntaxerror('too many nested parentheses')
            self._parenstack.append(c)
            self._parenlinenostack.append(self._lineno)
            self._level += 1
            if inside:
                mode.curly_bracket_depth += 1
        elif c in _CLOSERS:
            self._close(c, mode, inside)
        if not c.isprintable():
            self._syntaxerror('invalid non-printable character U+%04X' % ord(c))
        return (_ONE_CHAR.get(c, _OP), start, self._cur)

    def _close(self, c, mode, inside):
        extra = self._extra
        if inside and not mode.curly_bracket_depth and c == '}':
            self._syntaxerror("%s-string: single '}' is not allowed" % self._prefix())
        if not extra and not self._level:
            self._syntaxerror("unmatched '%s'" % c)
        if self._level > 0:
            self._level -= 1
            opening = self._parenstack.pop()
            opening_line = self._parenlinenostack.pop()
            matched = ((opening == '(' and c == ')') or (opening == '[' and c == ']')
                       or (opening == '{' and c == '}'))
            if not extra and not matched:
                if inside and opening == '{':
                    previous = mode.curly_bracket_depth - 1
                    if previous == mode.curly_bracket_expr_start_depth:
                        self._syntaxerror("%s-string: unmatched '%s'" % (self._prefix(), c))
                if opening_line != self._lineno:
                    self._syntaxerror(
                        "closing parenthesis '%s' does not match opening "
                        "parenthesis '%s' on line %d" % (c, opening, opening_line))
                self._syntaxerror("closing parenthesis '%s' does not match opening "
                                  "parenthesis '%s'" % (c, opening))
        if inside:
            mode.curly_bracket_depth -= 1
            if mode.curly_bracket_depth < 0:
                self._syntaxerror("%s-string: unmatched '%s'" % (self._prefix(), c))
            if c == '}' and (mode.curly_bracket_depth
                             == mode.curly_bracket_expr_start_depth):
                mode.curly_bracket_expr_start_depth -= 1
                mode.kind = _FSTRING
                mode.in_format_spec = False

    def _fstring(self, mode):
        self._start = start = self._cur
        self._first_lineno = self._lineno
        start_char = self._nextc()
        if start_char == '{':
            peek = self._nextc()
            self._backup(peek)
            self._backup(start_char)
            if peek != '{':
                self._enter_expression(mode)
                return self._normal(mode)
        else:
            self._backup(start_char)
        quote = mode.quote
        quote_size = mode.quote_size
        at_end = True
        for _ in range(quote_size):
            c = self._nextc()
            if c != quote:
                self._backup(c)
                at_end = False
                break
        if at_end:
            self._modes.pop()
            return (_TSTRING_END if mode.tstring else _FSTRING_END, start, self._cur)
        middle = _TSTRING_MIDDLE if mode.tstring else _FSTRING_MIDDLE
        self._multi_line_start = self._line_start
        end_quote_size = 0
        unicode_escape = False
        while end_quote_size != quote_size:
            if end_quote_size == 0:
                buf = self._buf
                cur = self._cur
                inp = self._inp
                while cur < inp:
                    ch = buf[cur]
                    if ch in _MIDDLE_STOPS or ch == quote:
                        break
                    cur += 1
                self._cur = cur
            c = self._nextc()
            in_format_spec = mode.in_format_spec and mode.curly_bracket_expr_start_depth >= 0
            if not c or (quote_size == 1 and c == '\n'):
                if in_format_spec and c == '\n':
                    if quote_size == 1:
                        prefix = self._prefix()
                        self._syntaxerror(
                            '%s-string: newlines are not allowed in format specifiers'
                            ' for single quoted %s-strings' % (prefix, prefix))
                    self._backup(c)
                    mode.kind = _REGULAR
                    mode.in_format_spec = False
                    return (middle, start, self._cur)
                self._cur = mode.start + 1
                self._line_start = mode.multi_line_start
                detected = self._lineno
                self._lineno = mode.first_line
                if quote_size == 3:
                    self._syntaxerror('unterminated triple-quoted %s-string literal'
                                      ' (detected at line %d)' % (self._prefix(), detected))
                self._syntaxerror('unterminated %s-string literal (detected at line %d)'
                                  % (self._prefix(), detected))
            if c == quote:
                end_quote_size += 1
                continue
            end_quote_size = 0
            if c == '{':
                peek = self._nextc()
                if peek != '{' or in_format_spec:
                    self._backup(peek)
                    self._backup(c)
                    self._enter_expression(mode)
                    mode.in_format_spec = False
                    return (middle, start, self._cur)
                return (middle, start, self._cur - 1)
            if c == '}':
                if unicode_escape:
                    return (middle, start, self._cur)
                peek = self._nextc()
                if peek == '}' and not in_format_spec and mode.curly_bracket_depth == 0:
                    return (middle, start, self._cur - 1)
                self._backup(peek)
                self._backup(c)
                mode.kind = _REGULAR
                mode.in_format_spec = False
                return (middle, start, self._cur)
            if c == '\\':
                peek = self._nextc()
                if peek == '\r':
                    peek = self._nextc()
                if peek == '{' or peek == '}':
                    if not mode.raw:
                        self._warn(
                            '"\\%s" is an invalid escape sequence. Such sequences will not'
                            ' work in the future. Did you mean "\\\\%s"? A raw string is'
                            ' also an option.' % (peek, peek),
                            '"\\%s" is an invalid escape sequence. Did you mean "\\\\%s"?'
                            ' A raw string is also an option.' % (peek, peek))
                    self._backup(peek)
                    continue
                if not mode.raw and peek == 'N':
                    peek = self._nextc()
                    if peek == '{':
                        unicode_escape = True
                    else:
                        self._backup(peek)
        for _ in range(quote_size):
            self._backup(quote)
        return (middle, start, self._cur)

    def _enter_expression(self, mode):
        mode.curly_bracket_expr_start_depth += 1
        if mode.curly_bracket_expr_start_depth >= _MAX_EXPR_NESTING:
            self._syntaxerror('%s-string: expressions nested too deeply' % self._prefix())
        mode.kind = _REGULAR
