"""The functions in this module allow compression and decompression using the zlib library.

Zembed compresses and decompresses with `std.compress.flate` through `nat_zlib.zig`, as
CPython's `zlib` module does with zlib. Decompression reads any valid raw, zlib or gzip
stream. The compressed bytes differ from zlib's, but they round-trip and any inflater,
CPython's included, reads them. A window smaller than 32 KiB, or the Huffman-only
strategy, compresses without back-references so the stream fits the window. A dictionary
given to a compressor goes into the zlib header but does not shorten the output.

A compressor object returns only the header from `compress`. It keeps its input and compresses
it again at each flush, so the bytes up to every flush stay the same. A decompressor object
keeps the compressed input of its stream and decodes it again at each call. Both cost time
that grows with the stream for each call.
"""
import _native

MAX_WBITS = 15
DEFLATED = 8
DEF_MEM_LEVEL = 8
DEF_BUF_SIZE = 16384
ZLIB_VERSION = "1.3.2"
ZLIB_RUNTIME_VERSION = "1.3.2"
Z_NO_COMPRESSION = 0
Z_BEST_SPEED = 1
Z_BEST_COMPRESSION = 9
Z_DEFAULT_COMPRESSION = -1
Z_FILTERED = 1
Z_HUFFMAN_ONLY = 2
Z_RLE = 3
Z_FIXED = 4
Z_DEFAULT_STRATEGY = 0
Z_NO_FLUSH = 0
Z_PARTIAL_FLUSH = 1
Z_SYNC_FLUSH = 2
Z_FULL_FLUSH = 3
Z_FINISH = 4
Z_BLOCK = 5
Z_TREES = 6


class error(Exception):
    pass


error.__module__ = "zlib"


def _buffer(data):
    if isinstance(data, (bytes, bytearray)):
        return data
    tobytes = getattr(type(data), "tobytes", None)
    if tobytes is not None and not isinstance(data, str):
        return tobytes(data)
    raise TypeError("a bytes-like object is required, not '%s'" % type(data).__name__)


def _int(v):
    if isinstance(v, int):
        return v
    if isinstance(v, float):
        raise TypeError("'float' object cannot be interpreted as an integer")
    index = getattr(type(v), "__index__", None)
    if index is None:
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(v).__name__)
    return index(v)


def _ssize(v, name):
    v = _int(v)
    if v < -(1 << 63) or v >= 1 << 63:
        raise OverflowError("Python int too large to convert to C ssize_t")
    return v


def _inflate_error(status, msg, what="while decompressing data"):
    if status == -4:
        return error("Error -2 while preparing to decompress data: inconsistent stream state")
    if status == -2:
        return error("Error 2 %s" % what)
    return error("Error -3 %s: %s" % (what, msg))


def adler32(data, value=1, /):
    """Compute an Adler-32 checksum of data."""
    return _native.zlib_adler32(_buffer(data), _int(value) & 0xFFFFFFFF)


def crc32(data, value=0, /):
    """Compute a CRC-32 checksum of data."""
    return _native.bin_crc32(_buffer(data), _int(value) & 0xFFFFFFFF)


def _gf2_times(mat, vec):
    s = 0
    i = 0
    while vec:
        if vec & 1:
            s ^= mat[i]
        vec >>= 1
        i += 1
    return s


def _combine(sum1, sum2, len2, poly):
    """The CRC-32 of two concatenated pieces, by zlib's matrix method."""
    if len2 <= 0:
        return sum1
    odd = [poly] + [1 << n for n in range(31)]
    even = [_gf2_times(odd, odd[n]) for n in range(32)]
    odd = [_gf2_times(even, even[n]) for n in range(32)]
    while True:
        even = [_gf2_times(odd, odd[n]) for n in range(32)]
        if len2 & 1:
            sum1 = _gf2_times(even, sum1)
        len2 >>= 1
        if not len2:
            break
        odd = [_gf2_times(even, even[n]) for n in range(32)]
        if len2 & 1:
            sum1 = _gf2_times(odd, sum1)
        len2 >>= 1
        if not len2:
            break
    return sum1 ^ sum2


def crc32_combine(crc1, crc2, len2, /):
    """Combine two CRC-32 check values into one."""
    return _combine(_int(crc1) & 0xFFFFFFFF, _int(crc2) & 0xFFFFFFFF, _ssize(len2, "len2"),
                    0xEDB88320)


def adler32_combine(adler1, adler2, len2, /):
    """Combine two Adler-32 check values into one."""
    adler1 = _int(adler1) & 0xFFFFFFFF
    adler2 = _int(adler2) & 0xFFFFFFFF
    len2 = _ssize(len2, "len2")
    if len2 < 0:
        return 0xFFFFFFFF
    base = 65521
    rem = len2 % base
    sum1 = adler1 & 0xFFFF
    sum2 = (rem * sum1) % base
    sum1 += (adler2 & 0xFFFF) + base - 1
    sum2 += (adler1 >> 16) + (adler2 >> 16) + base - rem
    if sum1 >= base:
        sum1 -= base
    if sum1 >= base:
        sum1 -= base
    if sum2 >= base << 1:
        sum2 -= base << 1
    if sum2 >= base:
        sum2 -= base
    return sum1 | (sum2 << 16)


def _valid_deflate(level, wbits):
    return -1 <= level <= 9 and (8 <= wbits <= 15 or -15 <= wbits <= -9 or 25 <= wbits <= 31)


def compress(data, /, level=Z_DEFAULT_COMPRESSION, wbits=MAX_WBITS):
    """Returns a bytes object containing compressed data."""
    data = _buffer(data)
    level = _int(level)
    wbits = _int(wbits)
    if not _valid_deflate(level, wbits):
        raise error("Bad compression level")
    return _native.zlib_deflate(data, level, wbits, 0, (), True, None)


def decompress(data, /, wbits=MAX_WBITS, bufsize=DEF_BUF_SIZE):
    """Returns a bytes object containing the uncompressed data."""
    data = _buffer(data)
    wbits = _int(wbits)
    if _ssize(bufsize, "bufsize") < 0:
        raise ValueError("bufsize cannot be negative")
    status, out, _ = _native.zlib_inflate(data, wbits, None, 0, -1)
    if status < 0:
        raise _inflate_error(status, out)
    if status != 0:
        raise error("Error -5 while decompressing data: incomplete or truncated stream")
    return out


class Compress:
    """A compressor object, which `compressobj` returns."""

    def __init__(self, level, wbits, strategy, zdict):
        self._level = level
        self._wbits = wbits
        self._strategy = strategy
        self._zdict = zdict
        self._data = bytearray()
        self._flushes = []
        self._emitted = 0
        self._finished = False

    def compress(self, data, /):
        """Returns a bytes object containing compressed data."""
        data = _buffer(data)
        if self._finished:
            raise error("Error -2 while compressing data: inconsistent stream state")
        self._data += data
        if self._emitted:
            return b""
        header = _native.zlib_deflate(b"", self._level, self._wbits, self._strategy, (), False,
                                      self._zdict)
        self._emitted = len(header)
        return header

    def flush(self, mode=Z_FINISH, /):
        """Return a bytes object containing any remaining compressed data."""
        mode = _int(mode)
        if mode == Z_NO_FLUSH:
            return b""
        if self._finished or mode not in (1, 2, 3, 4, 5, 6):
            raise error("Error -2 while flushing: inconsistent stream state")
        finish = mode == Z_FINISH
        if not finish:
            self._flushes.append(len(self._data))
        stream = _native.zlib_deflate(self._data, self._level, self._wbits, self._strategy,
                                      tuple(self._flushes), finish, self._zdict)
        out = stream[self._emitted:]
        self._emitted = len(stream)
        if finish:
            self._finished = True
            self._data = bytearray()
        return out

    def copy(self):
        """Return a copy of the compression object."""
        if self._finished:
            raise ValueError("Inconsistent stream state")
        c = Compress(self._level, self._wbits, self._strategy, self._zdict)
        c._data = bytearray(self._data)
        c._flushes = list(self._flushes)
        c._emitted = self._emitted
        return c

    __copy__ = copy

    def __deepcopy__(self, memo):
        return self.copy()


def compressobj(level=Z_DEFAULT_COMPRESSION, method=DEFLATED, wbits=MAX_WBITS,
                memLevel=DEF_MEM_LEVEL, strategy=Z_DEFAULT_STRATEGY, zdict=None):
    """Return a compressor object."""
    level = _int(level)
    method = _int(method)
    wbits = _int(wbits)
    memLevel = _int(memLevel)
    strategy = _int(strategy)
    if zdict is not None:
        zdict = bytes(_buffer(zdict))
    ok = (_valid_deflate(level, wbits) and method == DEFLATED and 1 <= memLevel <= 9
          and 0 <= strategy <= 4)
    if not ok:
        raise ValueError("Invalid initialization option")
    return Compress(level, wbits, strategy, zdict)


class _Stream:
    """The compressed input of one stream, decoded again from its start at each call."""

    def __init__(self, wbits, zdict):
        self._wbits = wbits
        self._zdict = zdict
        self._input = b""
        self._produced = 0

    def _run(self, data, limit):
        """Decodes the stream with `data` appended. Returns `(status, output, rest)`, where
        `rest` is the input after the stream end or after the point the limit stopped."""
        buf = self._input + bytes(data) if self._input else bytes(data)
        status, out, consumed = _native.zlib_inflate(buf, self._wbits, self._zdict,
                                                     self._produced, limit)
        if status < 0:
            raise _inflate_error(status, out)
        self._produced += len(out)
        if status == 1:
            self._input = buf
            return status, out, b""
        self._input = buf[:consumed] if status == 2 else b""
        return status, out, buf[consumed:]


class Decompress:
    """A decompressor object, which `decompressobj` returns."""

    def __init__(self, wbits, zdict):
        self._stream = _Stream(wbits, zdict)
        self._eof = False
        self._unused_data = b""
        self._unconsumed_tail = b""

    @property
    def eof(self):
        return self._eof

    @property
    def unused_data(self):
        return self._unused_data

    @property
    def unconsumed_tail(self):
        return self._unconsumed_tail

    def decompress(self, data, /, max_length=0):
        """Return a bytes object containing the decompressed version of the data."""
        data = _buffer(data)
        max_length = _ssize(max_length, "max_length")
        if max_length < 0:
            raise ValueError("max_length cannot be negative")
        if self._eof:
            self._unused_data += bytes(data)
            return b""
        status, out, rest = self._stream._run(data, max_length or -1)
        if status == 0:
            self._eof = True
            self._unused_data = rest
            self._unconsumed_tail = b""
        else:
            self._unconsumed_tail = rest
        return out

    def flush(self, length=DEF_BUF_SIZE, /):
        """Return a bytes object containing any remaining decompressed data."""
        if _ssize(length, "length") <= 0:
            raise ValueError("length must be greater than zero")
        if self._eof:
            return b""
        tail = self._unconsumed_tail
        self._unconsumed_tail = b""
        status, out, rest = self._stream._run(tail, -1)
        if status == 0:
            self._eof = True
            self._unused_data = rest
        return out

    def copy(self):
        """Return a copy of the decompression object."""
        d = Decompress(self._stream._wbits, self._stream._zdict)
        d._stream._input = self._stream._input
        d._stream._produced = self._stream._produced
        d._eof = self._eof
        d._unused_data = self._unused_data
        d._unconsumed_tail = self._unconsumed_tail
        return d

    __copy__ = copy

    def __deepcopy__(self, memo):
        return self.copy()


def _check_inflate_wbits(wbits):
    if not (wbits == 0 or 8 <= abs(wbits) <= 15 or wbits in (16, 32) or 24 <= wbits <= 31
            or 40 <= wbits <= 47):
        raise ValueError("Invalid initialization option")


def decompressobj(wbits=MAX_WBITS, zdict=b""):
    """Return a decompressor object."""
    wbits = _int(wbits)
    if zdict != b"":
        if not isinstance(zdict, (bytes, bytearray)) and \
                getattr(type(zdict), "tobytes", None) is None:
            raise TypeError("zdict argument must support the buffer protocol")
        zdict = bytes(_buffer(zdict))
    _check_inflate_wbits(wbits)
    return Decompress(wbits, zdict or None)


class _ZlibDecompressor:
    """Create a decompressor object for decompressing data incrementally."""

    def __init__(self, wbits=MAX_WBITS, zdict=b""):
        wbits = _int(wbits)
        _check_inflate_wbits(wbits)
        self._stream = _Stream(wbits, bytes(_buffer(zdict)) if zdict else None)
        self._pending = b""
        self.eof = False
        self.unused_data = b""
        self.needs_input = True

    def decompress(self, data, max_length=-1):
        """Decompress data, returning a bytes object of at most max_length bytes."""
        data = _buffer(data)
        max_length = _ssize(max_length, "max_length")
        if self.eof:
            raise EOFError("End of stream already reached")
        pending = self._pending + bytes(data) if self._pending else data
        status, out, rest = self._stream._run(pending, max_length if max_length >= 0 else -1)
        if status == 0:
            self.eof = True
            self.needs_input = False
            self.unused_data = rest
            self._pending = b""
        elif status == 1:
            self.needs_input = True
            self._pending = b""
        else:
            self.needs_input = False
            self._pending = rest
        return out


Compress.__module__ = "zlib"
Decompress.__module__ = "zlib"
_ZlibDecompressor.__module__ = "zlib"


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
