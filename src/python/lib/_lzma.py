"""The `_lzma` module that CPython's `lzma` wraps, over the natives of `nat_lzma.zig`.

A decompressor reads the `.xz` format, the legacy `.lzma` format and raw LZMA2. It keeps the
compressed input of its stream and decodes it again from the start at each call until the
stream ends, which costs time that grows with the stream for each call. A compressor keeps
its input and writes the whole stream at `flush`, as an `.xz` stream of LZMA2 chunks stored
without compression, or raw LZMA2. Its bytes differ from liblzma's, but `xz` reads them. The
legacy format and other filter chains have no encoder here and raise LZMAError."""

import _native

FORMAT_AUTO = 0
FORMAT_XZ = 1
FORMAT_ALONE = 2
FORMAT_RAW = 3
CHECK_NONE = 0
CHECK_CRC32 = 1
CHECK_CRC64 = 4
CHECK_SHA256 = 10
CHECK_ID_MAX = 15
CHECK_UNKNOWN = 16
FILTER_LZMA1 = 0x4000000000000001
FILTER_LZMA2 = 0x21
FILTER_DELTA = 0x03
FILTER_X86 = 0x04
FILTER_POWERPC = 0x05
FILTER_IA64 = 0x06
FILTER_ARM = 0x07
FILTER_ARMTHUMB = 0x08
FILTER_SPARC = 0x09
MF_HC3 = 0x03
MF_HC4 = 0x04
MF_BT2 = 0x12
MF_BT3 = 0x13
MF_BT4 = 0x14
MODE_FAST = 1
MODE_NORMAL = 2
PRESET_DEFAULT = 6
PRESET_EXTREME = 0x80000000

_XZ_MAGIC = b"\xfd7zXZ\x00"


class LZMAError(Exception):
    """Call to liblzma failed."""


LZMAError.__module__ = "_lzma"


def is_check_supported(check_id, /):
    return check_id in (CHECK_NONE, CHECK_CRC32, CHECK_CRC64, CHECK_SHA256)


def _check_filters(filters, raw):
    """Accept only one LZMA2 filter, the chain the encoder writes."""
    if filters is None:
        if raw:
            raise ValueError("Must specify filters for FORMAT_RAW")
        return
    if not raw:
        raise ValueError("Cannot specify filters except with FORMAT_RAW")
    filters = list(filters)
    for f in filters:
        if not isinstance(f, dict) or "id" not in f:
            raise ValueError("Filter specifier must have an \"id\" entry")
    if len(filters) != 1 or filters[0]["id"] != FILTER_LZMA2:
        raise LZMAError("Invalid or unsupported options")


class LZMACompressor:
    """Create a compressor object for compressing data incrementally."""

    def __init__(self, format=FORMAT_XZ, check=-1, preset=None, filters=None):
        if format not in (FORMAT_XZ, FORMAT_ALONE, FORMAT_RAW):
            raise ValueError("Invalid container format: %d" % format)
        if check != -1 and format != FORMAT_XZ:
            raise ValueError("Integrity checks are only supported by FORMAT_XZ")
        if preset is not None and filters is not None:
            raise ValueError("Cannot specify both preset and filter chain")
        if preset is not None and (preset & ~PRESET_EXTREME) > 9:
            raise LZMAError("Invalid compression preset: %d" % preset)
        if format == FORMAT_RAW:
            _check_filters(filters, True)
        elif filters is not None:
            _check_filters([dict(f) for f in filters] if format == FORMAT_XZ else filters, True)
        if format == FORMAT_ALONE:
            raise LZMAError("Invalid or unsupported options")
        if check == -1:
            check = CHECK_CRC64
        if not is_check_supported(check):
            raise LZMAError("Unsupported integrity check")
        self._format = format
        self._check = check
        self._data = bytearray()
        self._done = False

    def compress(self, data, /):
        if self._done:
            raise ValueError("Compressor has been flushed")
        self._data += memoryview(data).cast("B")
        return b""

    def flush(self):
        if self._done:
            raise ValueError("Repeated call to flush()")
        self._done = True
        return _native.lzma_encode(bytes(self._data), self._format, self._check)

    def __reduce__(self):
        raise TypeError("cannot pickle 'LZMACompressor' object")


class LZMADecompressor:
    """Create a decompressor object for decompressing data incrementally."""

    def __init__(self, format=FORMAT_AUTO, memlimit=None, filters=None):
        if format not in (FORMAT_AUTO, FORMAT_XZ, FORMAT_ALONE, FORMAT_RAW):
            raise ValueError("Invalid container format: %d" % format)
        if memlimit is not None and format == FORMAT_RAW:
            raise ValueError("Cannot specify memory limit with FORMAT_RAW")
        _check_filters(filters, format == FORMAT_RAW)
        self._format = format
        self._input = bytearray()
        self._given = 0
        self._out = b""
        self._ended = False
        self.check = CHECK_UNKNOWN if format in (FORMAT_AUTO, FORMAT_XZ) else CHECK_NONE
        self.unused_data = b""
        self.needs_input = True

    @property
    def eof(self):
        return self._ended and not self._out

    def _decode(self):
        fmt = self._format
        if fmt == FORMAT_AUTO:
            if len(self._input) < 6 and _XZ_MAGIC.startswith(bytes(self._input)):
                return
            fmt = FORMAT_XZ if self._input.startswith(_XZ_MAGIC) else FORMAT_ALONE
        status, out, used, check = _native.lzma_decode(bytes(self._input), fmt)
        if status == -1:
            if fmt == FORMAT_XZ and not self._input.startswith(_XZ_MAGIC):
                raise LZMAError("Input format not supported by decoder")
            raise LZMAError("Unsupported options")
        if status == -3:
            raise LZMAError("Corrupt input data")
        if fmt == FORMAT_XZ and len(self._input) >= 12:
            self.check = self._input[7] & 0x0F
        self._out += out[self._given:]
        self._given = len(out)
        if status == 0:
            self._ended = True
            self.unused_data = bytes(self._input[used:])
            self._input = bytearray()

    def decompress(self, data, max_length=-1):
        if self.eof:
            raise EOFError("Already at end of stream")
        data = memoryview(data).cast("B")
        if self._ended:
            self.unused_data += data
        elif data or not self._out:
            self._input += data
            self._decode()
        if max_length is None or max_length < 0:
            out, self._out = self._out, b""
        else:
            out, self._out = self._out[:max_length], self._out[max_length:]
        self.needs_input = not self._ended and not self._out
        return out

    def __reduce__(self):
        raise TypeError("cannot pickle 'LZMADecompressor' object")


def _encode_filter_properties(filter, /):
    if filter.get("id") != FILTER_LZMA2:
        raise ValueError("Invalid filter ID: %d" % filter.get("id", 0))
    size = filter.get("dict_size", 1 << 23)
    for n in range(41):
        top = (2 | (n & 1)) << (n // 2 + 11)
        if top >= size:
            return bytes([n])
    return bytes([40])


def _decode_filter_properties(filter_id, encoded_props, /):
    if filter_id != FILTER_LZMA2:
        raise ValueError("Invalid filter ID: %d" % filter_id)
    if len(encoded_props) != 1 or encoded_props[0] > 40:
        raise LZMAError("Invalid or unsupported options")
    n = encoded_props[0]
    size = 0xFFFFFFFF if n == 40 else (2 | (n & 1)) << (n // 2 + 11)
    return {"id": FILTER_LZMA2, "dict_size": size}


def _keep_unbound():
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
