"""The machinery of CPython's CJK codecs: codec objects, incremental encoders and decoders,
and stream readers and writers, with CPython's error handling, messages and positions.

The `_codecs_*` modules define each codec as a `_Codec` whose functions step through the
input as CPython's C codecs do. A step function returns 0 when it consumed its input, a
positive length for an illegal sequence at the returned position, or `toofew` when the input
ends inside a sequence. A codec keeps its state in eight bytes, as CPython does, so
`getstate` and `setstate` exchange the same integers.

`table` reads the mapping tables from `cjk.bin`, which `tools/gen_cjk.py` writes from
CPython 3.15. Each section inflates on the first use of a codec that needs it.
"""
import _codecs
import _native
import zlib

toofew = -2
flush = 1
_reset = 2
_kinds = ("dde", "de", "ddlee", "dde", "del", "dde", "dede", "de")
_sections = {}
_unset = object()


class _Codec:
    def __init__(self, name, encode, decode, state=None, config=None):
        self.name = name
        self.encode = encode
        self.decode = decode
        # The state functions, in the order encinit, encreset, decinit, decreset.
        self.state = state
        self.config = config


def _ints(data, pos, count):
    out = []
    append = out.append
    while count > 0:
        b = data[pos]
        pos += 1
        if b >= 0x80:
            n = b & 0x7F
            shift = 7
            b = 0x80
            while b >= 0x80:
                b = data[pos]
                pos += 1
                n |= (b & 0x7F) << shift
                shift += 7
            b = n
        append(b)
        count -= 1
    return out, pos


def _parse(data, kinds):
    out = []
    pos = 0
    for kind in kinds:
        (count,), pos = _ints(data, pos, 1)
        if kind == "d":
            deltas, pos = _ints(data, pos, 2 * count)
            table = {}
            code = 0
            u = 0
            for k in range(count):
                code += deltas[k]
                d = deltas[count + k]
                u += -(d >> 1) - 1 if d & 1 else d >> 1
                table[code] = u
        elif kind == "e":
            pairs, pos = _ints(data, pos, 2 * count)
            table = {}
            u = 0
            for k in range(0, 2 * count, 2):
                u += pairs[k]
                table[u] = pairs[k + 1]
        else:
            table, pos = _ints(data, pos, count)
        out.append(table)
    assert pos == len(data)
    return out


def table(index):
    """The tables of section `index` of `cjk.bin`, read on first use."""
    found = _sections.get(index)
    if found is None:
        blob = _native.cjk_data()
        assert blob[:4] == b"cjk1"
        start = 5 + 4 * blob[4]
        if index > 0:
            start = int.from_bytes(blob[1 + 4 * index:5 + 4 * index], "little")
        end = int.from_bytes(blob[5 + 4 * index:9 + 4 * index], "little")
        found = _sections[index] = _parse(zlib.decompress(blob[start:end]), _kinds[index])
    return found


def inverse(dec, flag=0, into=None):
    """Adds to `into` each code point of `dec` with its lowest code, marked by `flag`."""
    out = {} if into is None else into
    for code, u in dec.items():
        if u not in out:
            out[u] = code | flag
    return out


def patch(enc, diff):
    """Applies an encoding table's entries, where code 0xFFFF removes the code point."""
    for u, code in diff.items():
        if code == 0xFFFF:
            enc.pop(u, None)
        else:
            enc[u] = code
    return enc


def _errors(errors, fname):
    if errors is None:
        return "strict"
    if not isinstance(errors, str):
        raise TypeError("%s() argument 'errors' must be str or None, not %s"
                        % (fname, type(errors).__name__))
    return errors


def _ssize(n):
    if -(1 << 63) <= n < 1 << 63:
        return n
    return -1


def _buffer(data):
    if isinstance(data, bytes):
        return data
    if isinstance(data, bytearray):
        return bytes(data)
    if not isinstance(data, str):
        tobytes = getattr(type(data), "tobytes", None)
        if tobytes is not None:
            return tobytes(data)
        try:
            return bytes(memoryview(data))
        except TypeError:
            pass
    raise TypeError("a bytes-like object is required, not '%s'" % type(data).__name__)


def _text(obj, what):
    if isinstance(obj, str):
        return obj
    obj = str(obj)
    if not isinstance(obj, str):
        raise TypeError("couldn't convert the object to %s." % what)
    return obj


class _Run:
    """One call's input, output and cached exception, as CPython's coding buffers."""

    def __init__(self, data, out):
        self.data = data
        self.out = out
        self.exc = None


def _encerror(codec, st, run, errors, e, pos):
    reason = "illegal multibyte sequence"
    size = e
    if e == toofew:
        reason = "incomplete multibyte sequence"
        size = pos
    elif e < 0:
        raise RuntimeError("internal codec error")
    if errors == "replace":
        r, _ = codec.encode(st, "?", 0, 1, run.out, 0)
        if r != 0:
            run.out.append(0x3F)
    if errors == "replace" or errors == "ignore":
        return pos + size
    if run.exc is None:
        run.exc = UnicodeEncodeError(codec.name, run.data, pos, pos + size, reason)
    else:
        run.exc.start = pos
        run.exc.end = pos + size
        run.exc.reason = reason
    if errors == "strict":
        raise run.exc
    ret = _codecs.lookup_error(errors)(run.exc)
    if (not isinstance(ret, tuple) or len(ret) != 2 or not isinstance(ret[0], (str, bytes))
            or not isinstance(ret[1], int)):
        raise TypeError("encoding error handler must return (str, int) tuple")
    rep = ret[0]
    if isinstance(rep, str):
        rep = encode(codec, st, rep, "strict", flush)[0]
    run.out += rep
    return _newpos(ret[1], len(run.data))


def _newpos(n, length):
    newpos = _ssize(n)
    if newpos < 0 and newpos == n:
        newpos += length
    if newpos < 0 or newpos > length:
        raise IndexError("position %d from error handler out of bounds" % newpos)
    return newpos


def _decerror(codec, st, run, errors, e, pos):
    reason = "illegal multibyte sequence"
    size = e
    if e == toofew:
        reason = "incomplete multibyte sequence"
        size = len(run.data) - pos
    elif e < 0:
        raise RuntimeError("internal codec error")
    if errors == "replace":
        run.out.append("\ufffd")
    if errors == "replace" or errors == "ignore":
        return pos + size
    if run.exc is None:
        run.exc = UnicodeDecodeError(codec.name, run.data, pos, pos + size, reason)
    else:
        run.exc.start = pos
        run.exc.end = pos + size
        run.exc.reason = reason
    if errors == "strict":
        raise run.exc
    ret = _codecs.lookup_error(errors)(run.exc)
    if (not isinstance(ret, tuple) or len(ret) != 2 or not isinstance(ret[0], str)
            or not isinstance(ret[1], int)):
        raise TypeError("decoding error handler must return (str, int) tuple")
    run.out.append(ret[0])
    return _newpos(ret[1], len(run.data))


def encode(codec, st, text, errors, flags):
    """Encodes `text` from state `st`, returning the bytes and the position reached."""
    n = len(text)
    if n == 0 and not flags & _reset:
        return b"", 0
    out = bytearray()
    run = None
    pos = 0
    while pos < n:
        r, pos = codec.encode(st, text, pos, n, out, flags)
        if r == 0 or (r == toofew and not flags & flush):
            break
        if r > 0 and errors == "ignore":
            pos += r
            continue
        if run is None:
            run = _Run(text, out)
        pos = _encerror(codec, st, run, errors, r, pos)
        if r == toofew:
            break
    if flags & _reset and codec.state is not None:
        codec.state[1](st, out)
    return bytes(out), pos


def _feed(codec, st, run, errors, pos):
    n = len(run.data)
    while pos < n:
        r, pos = codec.decode(st, run.data, pos, n, run.out)
        if r == 0 or r == toofew:
            break
        pos = _decerror(codec, st, run, errors, r, pos)
    return pos


class MultibyteCodec:
    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_multibytecodec.MultibyteCodec' instances")

    def encode(self, input, errors=None):
        """Return an encoded string version of 'input'."""
        if type(input) is not str:
            input = _text(input, "unicode")
        if type(errors) is not str:
            errors = _errors(errors, "encode")
        codec = self._codec
        st = bytearray(8)
        if codec.state is not None:
            codec.state[0](st)
        return encode(codec, st, input, errors, flush | _reset)[0], len(input)

    def decode(self, input, errors=None):
        """Decodes 'input'."""
        data = _buffer(input)
        errors = _errors(errors, "decode")
        if not data:
            return "", 0
        codec = self._codec
        st = bytearray(8)
        if codec.state is not None:
            codec.state[2](st)
        run = _Run(data, [])
        _feed_all(codec, st, run, errors)
        return "".join(run.out), len(data)


def _feed_all(codec, st, run, errors):
    n = len(run.data)
    pos = 0
    while pos < n:
        r, pos = codec.decode(st, run.data, pos, n, run.out)
        if r == 0:
            break
        pos = _decerror(codec, st, run, errors, r, pos)


def __create_codec(arg):
    if not isinstance(arg, _Codec):
        raise ValueError("argument type invalid")
    self = object.__new__(MultibyteCodec)
    self._codec = arg
    return self


def _context(cls, self, errors, fname):
    if errors is not _unset and not isinstance(errors, str):
        raise TypeError("%s() argument %d must be str, not %s"
                        % (fname, 2 if fname[0] == "S" else 1, _typename(errors)))
    codec = getattr(cls, "codec", _unset)
    if codec is _unset:
        name = cls.__name__
        if cls.__module__ == "_multibytecodec":
            name = "_multibytecodec." + name
        raise AttributeError("type object '%s' has no attribute 'codec'" % name)
    if not isinstance(codec, MultibyteCodec):
        raise TypeError("codec is unexpected type")
    self._codec = codec._codec
    self._errors = "strict" if errors is _unset else errors
    self._st = bytearray(8)
    return self._codec.state


def _typename(obj):
    return "None" if obj is None else type(obj).__name__


def _get_errors(self):
    return self._errors


def _set_errors(self, value):
    if not isinstance(value, str):
        raise TypeError("errors must be a string")
    self._errors = value


def _del_errors(self):
    raise AttributeError("cannot delete attribute")


_errors_property = property(_get_errors, _set_errors, _del_errors, "how to treat errors")


def _encode_stateful(self, text, final):
    text = _text(text, "str")
    orig = self._pending
    inbuf = text if orig is None else orig + text
    self._pending = None
    flags = flush | _reset if final else 0
    try:
        out, pos = encode(self._codec, self._st, inbuf, self._errors, flags)
    except BaseException:
        self._pending = orig
        raise
    n = len(inbuf)
    if pos < n:
        if n - pos > 2:
            raise UnicodeEncodeError(self._codec.name, inbuf, pos, n, "pending buffer overflow")
        self._pending = inbuf[pos:]
    return out


def _keep_pending(self, run, pos):
    rest = run.data[pos:]
    if len(rest) + len(self._pending) > 8:
        n = len(run.data)
        raise UnicodeDecodeError(self._codec.name, run.data, 0, n, "pending buffer overflow")
    self._pending += rest


def _state_bytes(state, size):
    if not isinstance(state, int):
        raise TypeError("setstate() argument must be int, not %s" % type(state).__name__)
    if state < 0:
        raise OverflowError("can't convert negative int to unsigned")
    if state >= 1 << (8 * size):
        raise OverflowError("int too big to convert")
    return state.to_bytes(size, "little")


class MultibyteIncrementalEncoder:
    def __new__(cls, errors=_unset):
        self = object.__new__(cls)
        state = _context(cls, self, errors, "IncrementalEncoder")
        self._pending = None
        if state is not None:
            state[0](self._st)
        return self

    def __init__(self, *args, **kwargs):
        pass

    errors = _errors_property

    def encode(self, input, final=False):
        return _encode_stateful(self, input, final)

    def getstate(self):
        pending = b""
        if self._pending is not None:
            pending = self._pending.encode("utf-8")
            if len(pending) > 8:
                raise UnicodeEncodeError(self._codec.name, self._pending, 0,
                                         len(self._pending), "pending buffer too large")
        return int.from_bytes(bytes([len(pending)]) + pending + bytes(self._st), "little")

    def setstate(self, state):
        b = _state_bytes(state, 17)
        if b[0] > 8:
            raise UnicodeError("pending buffer too large")
        self._pending = b[1:1 + b[0]].decode("utf-8")
        self._st[:] = b[1 + b[0]:9 + b[0]]

    def reset(self):
        state = self._codec.state
        if state is not None:
            state[1](self._st, bytearray())
        self._pending = None


class MultibyteIncrementalDecoder:
    def __new__(cls, errors=_unset):
        self = object.__new__(cls)
        state = _context(cls, self, errors, "IncrementalDecoder")
        self._pending = b""
        if state is not None:
            state[2](self._st)
        return self

    def __init__(self, *args, **kwargs):
        pass

    errors = _errors_property

    def decode(self, input, final=False):
        data = _buffer(input)
        orig = self._pending
        run = _Run(orig + data, [])
        self._pending = b""
        pos = _feed(self._codec, self._st, run, self._errors, 0)
        if final and pos < len(run.data):
            try:
                pos = _decerror(self._codec, self._st, run, self._errors, toofew, pos)
            except BaseException:
                self._pending = orig
                raise
        if pos < len(run.data):
            _keep_pending(self, run, pos)
        return "".join(run.out)

    def getstate(self):
        return self._pending, int.from_bytes(bytes(self._st), "little")

    def setstate(self, state):
        if not isinstance(state, tuple):
            raise TypeError("setstate() argument must be tuple, not %s" % type(state).__name__)
        if len(state) != 2 or not isinstance(state[0], bytes) or not isinstance(state[1], int):
            raise TypeError("setstate(): illegal state argument")
        b = _state_bytes(state[1], 8)
        if len(state[0]) > 8:
            raise UnicodeDecodeError(self._codec.name, state[0], 0, len(state[0]),
                                     "pending buffer too large")
        self._pending = state[0]
        self._st[:] = b

    def reset(self):
        state = self._codec.state
        if state is not None:
            state[3](self._st)
        self._pending = b""


def _size(obj):
    if obj is None:
        return -1
    if isinstance(obj, int):
        return obj
    raise TypeError("arg 1 must be an integer")


class MultibyteStreamReader:
    def __new__(cls, stream, errors=_unset):
        self = object.__new__(cls)
        state = _context(cls, self, errors, "StreamReader")
        self._stream = stream
        self._pending = b""
        if state is not None:
            state[2](self._st)
        return self

    def __init__(self, *args, **kwargs):
        pass

    errors = _errors_property
    stream = property(lambda self: self._stream)

    def _iread(self, method, size):
        if size == 0:
            return ""
        out = []
        while True:
            read = getattr(self._stream, method)
            data = read() if size < 0 else read(size)
            if not isinstance(data, bytes):
                raise TypeError("stream function returned a non-bytes object (%.100s)"
                                % type(data).__name__)
            eof = len(data) == 0
            run = _Run(self._pending + data, out)
            self._pending = b""
            n = len(run.data)
            pos = 0
            if n > 0:
                pos = _feed(self._codec, self._st, run, self._errors, 0)
            if (eof or size < 0) and pos < n:
                pos = _decerror(self._codec, self._st, run, self._errors, toofew, pos)
            if pos < n:
                _keep_pending(self, run, pos)
            if size < 0 or out or n == 0:
                return "".join(out)
            size = 1

    def read(self, sizeobj=None):
        return self._iread("read", _size(sizeobj))

    def readline(self, sizeobj=None):
        return self._iread("readline", _size(sizeobj))

    def readlines(self, sizehintobj=None):
        return self._iread("read", _size(sizehintobj)).splitlines(True)

    def reset(self):
        state = self._codec.state
        if state is not None:
            state[3](self._st)
        self._pending = b""


class MultibyteStreamWriter:
    def __new__(cls, stream, errors=_unset):
        self = object.__new__(cls)
        state = _context(cls, self, errors, "StreamWriter")
        self._stream = stream
        self._pending = None
        if state is not None:
            state[0](self._st)
        return self

    def __init__(self, *args, **kwargs):
        pass

    errors = _errors_property
    stream = property(lambda self: self._stream)

    def write(self, strobj):
        self._stream.write(_encode_stateful(self, strobj, False))

    def writelines(self, lines):
        if isinstance(lines, dict) or not hasattr(type(lines), "__getitem__"):
            raise TypeError("arg must be a sequence object")
        i = 0
        while i < len(lines):
            self.write(lines[i])
            i += 1

    def reset(self):
        if self._pending is None:
            return
        pending = self._pending
        self._pending = None
        out = encode(self._codec, self._st, pending, self._errors, flush | _reset)[0]
        if out:
            self._stream.write(out)
