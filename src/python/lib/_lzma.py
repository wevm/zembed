"""The `_lzma` module that CPython's `lzma` wraps, over the natives of `nat_lzma.zig`.

A decompressor reads the `.xz` format, the legacy `.lzma` format, raw LZMA1 and raw LZMA2,
then undoes the delta, x86 and IA-64 filters of a raw chain. It keeps the compressed input of
its stream and decodes it again from the start at each call until the stream ends, which
costs time that grows with the stream for each call. A compressor keeps its input and writes
the whole stream at `flush`: LZMA2 chunks stored without compression, in an `.xz` stream or
raw, or LZMA1 literals with an end marker, raw or in the legacy format. Its bytes differ from
liblzma's where liblzma finds matches, but liblzma reads them. Other filters raise LZMAError."""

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


_BCJ = (FILTER_X86, FILTER_POWERPC, FILTER_IA64, FILTER_ARM, FILTER_ARMTHUMB, FILTER_SPARC)
_LZMA_KEYS = frozenset(("id", "preset", "dict_size", "lc", "lp", "pb", "mode", "nice_len",
                        "mf", "depth"))
# The dictionary size of each preset, as liblzma's `lzma_lzma_preset` sets it.
_PRESET_DICT = (1 << 18, 1 << 20, 1 << 21, 1 << 22, 1 << 22, 1 << 23, 1 << 23, 1 << 24,
                1 << 25, 1 << 26)


def _int(name, value):
    if not isinstance(value, int):
        raise TypeError("'%s' must be an integer, not %s" % (name, type(value).__name__))
    return value


def _preset_dict(preset):
    preset = _int("preset", preset)
    if preset < 0:
        raise ValueError("preset must be non-negative")
    if preset > 0xFFFFFFFF:
        raise OverflowError("preset is too large")
    if preset & ~PRESET_EXTREME > 9:
        raise LZMAError("Invalid compression preset: %d" % preset)
    return _PRESET_DICT[preset & ~PRESET_EXTREME]


def _parse_filter(spec):
    """A filter specifier as a dict with its defaults, checked as liblzma checks it."""
    try:
        fid = spec["id"]
    except KeyError:
        raise ValueError("Filter specifier must have an \"id\" entry") from None
    if not hasattr(spec, "keys"):
        raise TypeError("Filter specifier must be a dict or dict-like object")
    keys = set(spec.keys())
    if fid in (FILTER_LZMA1, FILTER_LZMA2):
        if not keys <= _LZMA_KEYS:
            raise ValueError("Invalid filter specifier for LZMA filter")
        f = {"id": fid, "dict_size": _preset_dict(spec.get("preset", PRESET_DEFAULT)),
             "lc": 3, "lp": 0, "pb": 2}
        for k in ("dict_size", "lc", "lp", "pb"):
            if k in spec:
                f[k] = _int(k, spec[k])
        if f["lc"] > 4 or f["lp"] > 4 or f["pb"] > 4 or f["lc"] + f["lp"] > 4:
            raise LZMAError("Invalid or unsupported options")
        return f
    if fid == FILTER_DELTA:
        if not keys <= {"id", "dist"}:
            raise ValueError("Invalid filter specifier for delta filter")
        return {"id": fid, "dist": _int("dist", spec.get("dist", 1))}
    if fid in _BCJ:
        if not keys <= {"id", "start_offset"}:
            raise ValueError("Invalid filter specifier for BCJ filter")
        return {"id": fid, "start_offset": _int("start_offset", spec.get("start_offset", 0))}
    raise ValueError("Invalid filter ID: %d" % fid)


def _parse_chain(filters):
    """The checked chain: up to three delta or BCJ filters, then one LZMA filter."""
    if isinstance(filters, (str, bytes, bytearray)):
        raise TypeError("string indices must be integers, not 'str'")
    if isinstance(filters, dict):
        raise TypeError("dict is not a sequence")
    chain = [_parse_filter(f) for f in filters]
    if not chain or len(chain) > 4:
        raise LZMAError("Invalid or unsupported options")
    for f in chain[:-1]:
        if f["id"] != FILTER_DELTA and f["id"] not in _BCJ:
            raise LZMAError("Invalid or unsupported options")
    if chain[-1]["id"] not in (FILTER_LZMA1, FILTER_LZMA2):
        raise LZMAError("Invalid or unsupported options")
    for f in chain:
        if f["id"] == FILTER_DELTA and not 1 <= f["dist"] <= 256:
            raise LZMAError("Invalid or unsupported options")
        if f["id"] not in (FILTER_LZMA1, FILTER_LZMA2, FILTER_DELTA, FILTER_X86, FILTER_IA64):
            raise LZMAError("Invalid or unsupported options")
    return chain


def _lzma1(f):
    return (f["lc"], f["lp"], f["pb"], f["dict_size"]) if f["id"] == FILTER_LZMA1 else None


def _delta(data, dist, encode):
    out = bytearray(data)
    if encode:
        for i in range(len(out) - 1, dist - 1, -1):
            out[i] = (out[i] - data[i - dist]) & 0xFF
    else:
        for i in range(dist, len(out)):
            out[i] = (out[i] + out[i - dist]) & 0xFF
    return bytes(out)


_X86_ALLOWED = (True, True, True, False, True, False, False, False)
_X86_BIT = (0, 1, 2, 2, 3, 3, 3, 3)


def _x86(data, now, encode):
    """The x86 BCJ filter of liblzma's `simple/x86.c` over a whole stream."""
    buf = bytearray(data)
    prev_mask = 0
    prev_pos = (now - 5) & 0xFFFFFFFF
    pos = 0
    limit = len(buf) - 5
    while pos <= limit:
        b = buf[pos]
        if b != 0xE8 and b != 0xE9:
            pos += 1
            continue
        offset = (now + pos - prev_pos) & 0xFFFFFFFF
        prev_pos = (now + pos) & 0xFFFFFFFF
        if offset > 5:
            prev_mask = 0
        else:
            for _ in range(offset):
                prev_mask = ((prev_mask & 0x77) << 1) & 0xFFFFFFFF
        b = buf[pos + 4]
        if (b == 0 or b == 0xFF) and _X86_ALLOWED[(prev_mask >> 1) & 7] and (prev_mask >> 1) < 0x10:
            src = b << 24 | buf[pos + 3] << 16 | buf[pos + 2] << 8 | buf[pos + 1]
            while True:
                if encode:
                    dest = (src + now + pos + 5) & 0xFFFFFFFF
                else:
                    dest = (src - (now + pos + 5)) & 0xFFFFFFFF
                if prev_mask == 0:
                    break
                i = _X86_BIT[prev_mask >> 1]
                b = (dest >> (24 - i * 8)) & 0xFF
                if not (b == 0 or b == 0xFF):
                    break
                src = dest ^ ((1 << (32 - i * 8)) - 1)
            buf[pos + 4] = 0xFF if (dest >> 24) & 1 else 0
            buf[pos + 3] = (dest >> 16) & 0xFF
            buf[pos + 2] = (dest >> 8) & 0xFF
            buf[pos + 1] = dest & 0xFF
            pos += 5
            prev_mask = 0
        else:
            pos += 1
            prev_mask |= 1
            if b == 0 or b == 0xFF:
                prev_mask |= 0x10
    return bytes(buf)


_IA64_BRANCH = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                4, 4, 6, 6, 0, 0, 7, 7, 4, 4, 0, 0, 4, 4, 0, 0)


def _ia64(data, now, encode):
    """The IA-64 BCJ filter of liblzma's `simple/ia64.c` over a whole stream."""
    buf = bytearray(data)
    for i in range(0, len(buf) - 15, 16):
        mask = _IA64_BRANCH[buf[i] & 0x1F]
        for slot in range(3):
            if not (mask >> slot) & 1:
                continue
            bit_pos = 5 + 41 * slot
            byte_pos = i + (bit_pos >> 3)
            bit_res = bit_pos & 7
            instruction = int.from_bytes(buf[byte_pos:byte_pos + 6], "little")
            norm = instruction >> bit_res
            if (norm >> 37) & 0xF != 0x5 or (norm >> 9) & 0x7 != 0:
                continue
            src = ((norm >> 13) & 0xFFFFF | ((norm >> 36) & 1) << 20) << 4
            if encode:
                dest = (now + i + src) & 0xFFFFFFFF
            else:
                dest = (src - (now + i)) & 0xFFFFFFFF
            dest >>= 4
            norm &= ~(0x8FFFFF << 13)
            norm |= (dest & 0xFFFFF) << 13
            norm |= (dest & 0x100000) << (36 - 20)
            instruction = (instruction & ((1 << bit_res) - 1)) | (norm << bit_res)
            buf[byte_pos:byte_pos + 6] = (instruction & 0xFFFFFFFFFFFF).to_bytes(6, "little")
    return bytes(buf)


def _apply(chain, data, encode):
    """Runs the delta and BCJ filters before the LZMA filter, forward or in reverse."""
    steps = chain[:-1] if encode else chain[-2::-1]
    for f in steps:
        if f["id"] == FILTER_DELTA:
            data = _delta(data, f["dist"], encode)
        elif f["id"] == FILTER_X86:
            data = _x86(data, f["start_offset"], encode)
        else:
            data = _ia64(data, f["start_offset"], encode)
    return data


class LZMACompressor:
    """Create a compressor object for compressing data incrementally."""

    def __init__(self, format=FORMAT_XZ, check=-1, preset=None, filters=None):
        format = _int("format", format)
        check = _int("check", check)
        if format not in (FORMAT_XZ, FORMAT_ALONE, FORMAT_RAW):
            raise ValueError("Invalid container format: %d" % format)
        if check != -1 and format != FORMAT_XZ:
            raise ValueError("Integrity checks are only supported by FORMAT_XZ")
        if preset is not None and filters is not None:
            raise ValueError("Cannot specify both preset and filter chain")
        dict_size = _preset_dict(PRESET_DEFAULT if preset is None else preset)
        if filters is None:
            if format == FORMAT_RAW:
                raise ValueError("Must specify filters for FORMAT_RAW")
            lzma_id = FILTER_LZMA1 if format == FORMAT_ALONE else FILTER_LZMA2
            chain = [{"id": lzma_id, "dict_size": dict_size, "lc": 3, "lp": 0, "pb": 2}]
        else:
            chain = _parse_chain(filters)
        last = chain[-1]["id"]
        if format == FORMAT_XZ and (len(chain) > 1 or last != FILTER_LZMA2):
            raise LZMAError("Invalid or unsupported options")
        if format == FORMAT_ALONE and (len(chain) > 1 or last != FILTER_LZMA1):
            raise LZMAError("Invalid or unsupported options")
        if check == -1:
            check = CHECK_CRC64 if format == FORMAT_XZ else CHECK_NONE
        if not is_check_supported(check):
            raise LZMAError("Unsupported integrity check")
        self._format = format
        self._check = check
        self._chain = chain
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
        data = _apply(self._chain, bytes(self._data), True)
        return _native.lzma_encode(data, self._format, self._check, _lzma1(self._chain[-1]))

    def __reduce__(self):
        raise TypeError("cannot pickle 'LZMACompressor' object")


def _dict_need(fmt, data):
    """The dictionary size a stream's header names, or 0 before the header arrives."""
    if fmt == FORMAT_ALONE and len(data) >= 5:
        return int.from_bytes(data[1:5], "little")
    if fmt == FORMAT_XZ and len(data) >= 18 and data[13] & 0x3C == 0:
        at = 14 + bool(data[13] & 0x40) + bool(data[13] & 0x80)
        if at + 2 < len(data) and data[at] == 0x21 and data[at + 2] <= 40:
            n = data[at + 2]
            return (2 | (n & 1)) << (n // 2 + 11)
    return 0


class LZMADecompressor:
    """Create a decompressor object for decompressing data incrementally."""

    _format = FORMAT_AUTO
    _memlimit = None
    _chain = None
    _input = b""
    _given = 0
    _out = b""
    _ended = False
    check = CHECK_UNKNOWN
    unused_data = b""
    needs_input = True

    def __init__(self, format=FORMAT_AUTO, memlimit=None, filters=None):
        format = _int("format", format)
        if memlimit is not None:
            memlimit = _int("memlimit", memlimit)
        if format not in (FORMAT_AUTO, FORMAT_XZ, FORMAT_ALONE, FORMAT_RAW):
            raise ValueError("Invalid container format: %d" % format)
        if memlimit is not None and format == FORMAT_RAW:
            raise ValueError("Cannot specify memory limit with FORMAT_RAW")
        if format == FORMAT_RAW:
            if filters is None:
                raise ValueError("Must specify filters for FORMAT_RAW")
            self._chain = _parse_chain(filters)
        elif filters is not None:
            raise ValueError("Cannot specify filters except with FORMAT_RAW")
        self._format = format
        self._memlimit = memlimit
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
            if fmt == FORMAT_ALONE:
                self.check = CHECK_NONE
        if self._memlimit is not None and self._memlimit < _dict_need(fmt, self._input):
            raise LZMAError("Memory usage limit exceeded")
        lzma1 = _lzma1(self._chain[-1]) if self._chain else None
        status, out, used, check = _native.lzma_decode(bytes(self._input), fmt, lzma1)
        if status == -1:
            if fmt == FORMAT_XZ and not self._input.startswith(_XZ_MAGIC):
                raise LZMAError("Input format not supported by decoder")
            raise LZMAError("Unsupported options")
        if status == -3:
            raise LZMAError("Corrupt input data")
        if fmt == FORMAT_XZ and len(self._input) >= 12:
            self.check = self._input[7] & 0x0F
        filtered = self._chain and len(self._chain) > 1
        if status != 0:
            # A filtered prefix may change as more input arrives, so it waits for the end.
            if not filtered and len(out) > self._given:
                self._out += out[self._given:]
                self._given = len(out)
            return
        if filtered:
            out = _apply(self._chain, out, False)
        self._out += out[self._given:]
        self._given = len(out)
        self._ended = True
        self.unused_data = bytes(self._input[used:])
        self._input = bytearray()

    def decompress(self, data, max_length=-1):
        if max_length is not None:
            _int("max_length", max_length)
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
    if not hasattr(filter, "keys"):
        raise TypeError("Filter specifier must be a dict or dict-like object")
    f = _parse_filter(filter)
    fid = f["id"]
    if fid == FILTER_LZMA1:
        head = (f["pb"] * 5 + f["lp"]) * 9 + f["lc"]
        return bytes([head]) + f["dict_size"].to_bytes(4, "little")
    if fid == FILTER_LZMA2:
        for n in range(41):
            if (2 | (n & 1)) << (n // 2 + 11) >= f["dict_size"]:
                return bytes([n])
        return bytes([40])
    if fid == FILTER_DELTA:
        if not 1 <= f["dist"] <= 256:
            raise LZMAError("Invalid or unsupported options")
        return bytes([f["dist"] - 1])
    start = f["start_offset"]
    return start.to_bytes(4, "little") if start else b""


def _decode_filter_properties(filter_id, encoded_props, /):
    props = bytes(memoryview(encoded_props))
    if filter_id == FILTER_LZMA1:
        if len(props) != 5 or props[0] >= 225:
            raise LZMAError("Invalid or unsupported options")
        head = props[0]
        return {"id": filter_id, "lc": head % 9, "lp": head // 9 % 5, "pb": head // 45,
                "dict_size": int.from_bytes(props[1:], "little")}
    if filter_id == FILTER_LZMA2:
        if len(props) != 1 or props[0] > 40:
            raise LZMAError("Invalid or unsupported options")
        n = props[0]
        size = 0xFFFFFFFF if n == 40 else (2 | (n & 1)) << (n // 2 + 11)
        return {"id": FILTER_LZMA2, "dict_size": size}
    if filter_id == FILTER_DELTA:
        if len(props) != 1:
            raise LZMAError("Invalid or unsupported options")
        return {"id": filter_id, "dist": props[0] + 1}
    if filter_id in _BCJ:
        if len(props) not in (0, 4):
            raise LZMAError("Invalid or unsupported options")
        start = int.from_bytes(props, "little")
        return {"id": filter_id, "start_offset": start} if start else {"id": filter_id}
    raise ValueError("Invalid filter ID: %d" % filter_id)


def _keep_unbound():
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
