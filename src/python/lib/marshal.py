"""CPython's marshal format for values, as its `marshal` module.

`dumps` writes no back-references, so its bytes can differ from CPython's where CPython shares
a repeated object, and `loads` reads both. A code object is written in this interpreter's own
layout, as type `c` with an HMAC-SHA256 tag under a key drawn when the module loads, and
`loads` accepts only code whose tag matches. So code round-trips within one run, and bytes
from elsewhere cannot forge bytecode. A host that supplies no entropy leaves the key zero."""

import _native
# The tag's hash loads with the module, as CPython's C marshal needs no import to sign code.
import _sha2

version = 5

_NULL = b"0"
_INT = ord("i")
_FLAG_REF = 0x80


def _w_long(out, x):
    out += (x & 0xFFFFFFFF).to_bytes(4, "little")


def _w_size(out, n):
    if n > 0x7FFFFFFF:
        raise ValueError("unmarshallable object")
    _w_long(out, n)


def _tag(payload):
    inner = _sha2.sha256(bytes(b ^ 0x36 for b in _KEY) + payload).digest()
    return _sha2.sha256(bytes(b ^ 0x5C for b in _KEY) + inner).digest()


# Without the host's entropy, the key is zero, as the machine's other unseeded state is.
_KEY = _native.urandom(64) or bytes(64)


def _dump(out, v, ver, depth, allow_code=True):
    if depth > 2000:
        raise ValueError("object too deeply nested to marshal")
    t = type(v)
    if v is None:
        out += b"N"
    elif v is True:
        out += b"T"
    elif v is False:
        out += b"F"
    elif v is StopIteration:
        out += b"S"
    elif v is Ellipsis:
        out += b"."
    elif t is int:
        if -0x80000000 <= v <= 0x7FFFFFFF:
            out += b"i"
            _w_long(out, v)
        else:
            out += b"l"
            n = abs(v)
            digits = []
            while n:
                digits.append(n & 0x7FFF)
                n >>= 15
            _w_long(out, len(digits) if v > 0 else -len(digits))
            for d in digits:
                out += d.to_bytes(2, "little")
    elif t is float:
        import _struct
        if ver > 1:
            out += b"g" + _struct.pack("<d", v)
        else:
            s = repr(v).encode()
            out += b"f" + bytes([len(s)]) + s
    elif t is complex:
        import _struct
        if ver > 1:
            out += b"y" + _struct.pack("<d", v.real) + _struct.pack("<d", v.imag)
        else:
            out += b"x"
            for part in (v.real, v.imag):
                s = repr(part).encode()
                out += bytes([len(s)]) + s
    elif t is str:
        if ver >= 4 and v.isascii():
            b = v.encode("ascii")
            if len(b) < 256:
                out += b"z" + bytes([len(b)]) + b
            else:
                out += b"a"
                _w_size(out, len(b))
                out += b
        else:
            b = v.encode("utf-8", "surrogatepass")
            out += b"u"
            _w_size(out, len(b))
            out += b
    elif t is bytes or t is bytearray or t is memoryview:
        b = bytes(v)
        out += b"s"
        _w_size(out, len(b))
        out += b
    elif t is tuple:
        if ver >= 4 and len(v) < 256:
            out += b")" + bytes([len(v)])
        else:
            out += b"("
            _w_size(out, len(v))
        for x in v:
            _dump(out, x, ver, depth + 1, allow_code)
    elif t is list:
        out += b"["
        _w_size(out, len(v))
        for x in v:
            _dump(out, x, ver, depth + 1, allow_code)
    elif t is dict:
        out += b"{"
        for k, x in v.items():
            _dump(out, k, ver, depth + 1, allow_code)
            _dump(out, x, ver, depth + 1, allow_code)
        out += _NULL
    elif t is set or t is frozenset:
        out += b"<" if t is set else b">"
        _w_size(out, len(v))
        for x in v:
            _dump(out, x, ver, depth + 1, allow_code)
    elif t is slice and ver >= 5:
        out += b":"
        for x in (v.start, v.stop, v.step):
            _dump(out, x, ver, depth + 1, allow_code)
    elif t is type(_tag.__code__):
        if not allow_code:
            raise ValueError("marshalling code objects is disallowed")
        payload = bytearray()
        _dump(payload, _native.code_parts(v), ver, depth + 1, allow_code)
        out += b"c"
        _w_size(out, len(payload))
        out += _tag(bytes(payload)) + payload
    else:
        # Any other object with a buffer is written as bytes, as CPython's `w_object`.
        try:
            b = memoryview(v).tobytes()
        except TypeError:
            raise ValueError("unmarshallable object") from None
        out += b"s"
        _w_size(out, len(b))
        out += b


def dumps(value, version=version, /, *, allow_code=True):
    out = bytearray()
    _dump(out, value, version, 0, allow_code)
    return bytes(out)


def dump(value, file, version=version, /, *, allow_code=True):
    file.write(dumps(value, version, allow_code=allow_code))


class _Reader:
    def __init__(self, data):
        self.data = data
        self.pos = 0
        self.refs = []
        self.allow_code = True

    def take(self, n):
        if self.pos + n > len(self.data):
            raise EOFError("marshal data too short")
        b = self.data[self.pos:self.pos + n]
        self.pos += n
        return b

    def byte(self):
        return self.take(1)[0]

    def long(self):
        return int.from_bytes(self.take(4), "little", signed=True)

    def size(self):
        n = self.long()
        if n < 0:
            raise ValueError("bad marshal data (size out of range)")
        return n


def _load(r):
    # A container's items load through an explicit stack, so nesting needs no recursion.
    stack = []
    while True:
        value = _load_scalar(r, stack)
        while value is not _MISSING:
            if not stack:
                return value
            frame = stack[-1]
            value = frame.add(value)
            if value is _MISSING:
                break
            stack.pop()


_MISSING = object()


class _Frame:
    def __init__(self, kind, n, ref):
        self.kind = kind
        self.n = n
        self.items = []
        self.key = _MISSING
        self.ref = ref

    def add(self, v):
        if self.kind == "{":
            if v is _NULL_MARK:
                return self.finish()
            if self.key is _MISSING:
                self.key = v
            else:
                self.items.append((self.key, v))
                self.key = _MISSING
            return _MISSING
        self.items.append(v)
        if len(self.items) == self.n:
            return self.finish()
        return _MISSING

    def finish(self):
        k = self.kind
        if k == "(":
            v = tuple(self.items)
        elif k == "[":
            v = self.items
        elif k == "{":
            v = dict(self.items)
        elif k == "<":
            v = set(self.items)
        elif k == ">":
            v = frozenset(self.items)
        else:
            v = slice(*self.items)
        if self.ref is not None:
            self.ref[0][self.ref[1]] = v
        return v


_NULL_MARK = object()


def _load_scalar(r, stack):
    code = r.byte()
    flag = code & _FLAG_REF
    c = chr(code & ~_FLAG_REF)

    def keep(v):
        if flag:
            r.refs.append(v)
        return v

    if c == "0":
        return _NULL_MARK
    if c == "N":
        return None
    if c == "T":
        return True
    if c == "F":
        return False
    if c == "S":
        return StopIteration
    if c == ".":
        return Ellipsis
    if c == "i":
        return keep(r.long())
    if c == "l":
        n = r.long()
        v = 0
        for i in range(abs(n)):
            d = int.from_bytes(r.take(2), "little")
            if d > 0x7FFF:
                raise ValueError("bad marshal data (digit out of range in long)")
            v |= d << (15 * i)
        return keep(-v if n < 0 else v)
    if c == "g":
        import _struct
        return keep(_struct.unpack("<d", r.take(8))[0])
    if c == "f":
        return keep(float(r.take(r.byte()).decode()))
    if c == "y":
        import _struct
        re_ = _struct.unpack("<d", r.take(8))[0]
        return keep(complex(re_, _struct.unpack("<d", r.take(8))[0]))
    if c == "x":
        re_ = float(r.take(r.byte()).decode())
        return keep(complex(re_, float(r.take(r.byte()).decode())))
    if c == "s":
        return keep(bytes(r.take(r.size())))
    if c in "u":
        return keep(bytes(r.take(r.size())).decode("utf-8", "surrogatepass"))
    if c in "taA":
        return keep(bytes(r.take(r.size())).decode("latin-1" if c != "t" else "utf-8"))
    if c in "zZ":
        return keep(bytes(r.take(r.byte())).decode("latin-1"))
    if c == "r":
        i = r.long()
        if not 0 <= i < len(r.refs):
            raise ValueError("bad marshal data (invalid reference)")
        return r.refs[i]
    if c in "()[<>{:":
        if c == ")":
            n = r.byte()
            c = "("
        elif c == "{":
            n = -1
        elif c == ":":
            n = 3
        else:
            n = r.size()
        ref = None
        if flag:
            r.refs.append(None)
            ref = (r.refs, len(r.refs) - 1)
        frame = _Frame(c, n, ref)
        if n == 0:
            return frame.finish()
        stack.append(frame)
        return _MISSING
    if c == "c":
        if not r.allow_code:
            raise ValueError("unmarshalling code objects is disallowed")
        n = r.size()
        tag = bytes(r.take(32))
        payload = bytes(r.take(n))
        if tag != _tag(payload):
            raise ValueError("bad marshal data (code from another process)")
        inner = _Reader(payload)
        return keep(_native.code_make(_load(inner)))
    raise ValueError("bad marshal data (unknown type code)")


def loads(data, /, *, allow_code=True):
    r = _Reader(bytes(data))
    r.allow_code = allow_code
    return _load(r)


def load(file, /, *, allow_code=True):
    data = file.read()
    r = _Reader(bytes(data))
    r.allow_code = allow_code
    return _load(r)


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
