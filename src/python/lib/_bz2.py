"""The `_bz2` module that CPython's `bz2` wraps, over the natives of `nat_bz2.zig`.

A decompressor decodes each block once its input has all arrived and keeps only the input
of the block it has not finished. A compressor writes each block once its input fills it
and keeps the input of the block it has not filled. Its bytes differ from libbzip2's, but
`bzip2` reads them."""

import _native


class BZ2Compressor:
    """Create a compressor object for compressing data incrementally.

    compresslevel
      Compression level, as a number between 1 and 9.

    For one-shot compression, use the compress() function instead."""

    def __init__(self, compresslevel=9, /):
        if not isinstance(compresslevel, int):
            raise TypeError("'%s' object cannot be interpreted as an integer"
                            % type(compresslevel).__name__)
        if not 1 <= compresslevel <= 9:
            raise ValueError("compresslevel must be between 1 and 9")
        self._level = compresslevel
        self._data = bytearray()
        self._done = False
        # The bits of a partial byte, how many there are (-1 before the header), and the
        # combined CRC of the blocks written.
        self._state = (0, -1, 0)
        # A block holds at most its limit after the run-length pass, which grows input by at
        # most a quarter, so less input than this cannot fill one. Past it, the input waits
        # to double before the next scan, so long runs cost linear time.
        self._next = (compresslevel * 100_000 - 19) * 4 // 5

    def _encode(self, final):
        out, used, *self._state = _native.bz2_encode(bytes(self._data), self._level, final,
                                                     *self._state)
        del self._data[:used]
        return out

    def compress(self, data, /):
        """Provide data to the compressor object."""
        if self._done:
            raise ValueError("Compressor has been flushed")
        self._data += memoryview(data).cast("B")
        if len(self._data) < self._next:
            return b""
        out = self._encode(False)
        self._next = max(len(self._data) * 2, (self._level * 100_000 - 19) * 4 // 5)
        return out

    def flush(self):
        """Finish the compression process."""
        if self._done:
            raise ValueError("Repeated call to flush()")
        self._done = True
        return self._encode(True)

    def __reduce__(self):
        raise TypeError("cannot pickle '_bz2.BZ2Compressor' object")


class BZ2Decompressor:
    """Create a decompressor object for decompressing data incrementally.

    For one-shot decompression, use the decompress() function instead."""

    # The input from the first byte of the next unfinished block, the bit where that block
    # starts in it, the stream's block size and the combined CRC so far. The class holds the
    # starting values, so an object that `__init__` never ran on decompresses too.
    _input = b""
    _bit = 0
    _level = 0
    _crc = 0
    _out = b""
    _pos = 0
    _ended = False
    _failed = False
    unused_data = b""
    needs_input = True

    def __init__(self):
        self._input = bytearray()
        self._bit = self._level = self._crc = 0
        # Output not yet returned starts at `_pos` in `_out`, so a reader that takes a little at
        # a time does not copy the rest at each call.
        self._out = b""
        self._pos = 0
        self._ended = self._failed = False
        self.unused_data = b""
        self.needs_input = True

    @property
    def eof(self):
        """True if the end-of-stream marker has been reached."""
        return self._ended and self._pos == len(self._out)

    def _decode(self):
        if self._level == 0:
            head = bytes(self._input[:4])
            if not (b"BZh".startswith(head[:3]) and (len(head) < 4 or 0x31 <= head[3] <= 0x39)):
                self._failed = True
                self.needs_input = False
                raise OSError("Invalid data stream")
            if len(head) < 4:
                return
            self._level = head[3] - 0x30
            self._bit = 32
        try:
            status, out, bit, crc = _native.bz2_decode(bytes(self._input), self._bit,
                                                       self._level, self._crc)
        except OSError:
            self._failed = True
            self.needs_input = False
            raise
        self._out = self._out[self._pos:] + out
        self._pos = 0
        self._crc = crc
        drop = bit // 8
        del self._input[:drop]
        self._bit = bit - drop * 8
        if status == 1:
            self._ended = True
            self.unused_data = bytes(self._input[(self._bit + 7) // 8:])
            self._input = bytearray()

    def decompress(self, data, max_length=-1):
        """Decompress *data*, returning uncompressed data as bytes.

        If *max_length* is nonnegative, returns at most *max_length* bytes of
        decompressed data."""
        if self.eof:
            raise EOFError("End of stream already reached")
        if self._failed:
            raise ValueError("Decompressor is unusable after a previous error")
        data = memoryview(data).cast("B")
        if not isinstance(self._input, bytearray):
            self._input = bytearray()
        if self._ended:
            self.unused_data += data
        elif data or self._pos == len(self._out):
            self._input += data
            self._decode()
        end = len(self._out)
        if max_length is not None and max_length >= 0:
            end = min(end, self._pos + max_length)
        out = self._out[self._pos:end]
        self._pos = end
        self.needs_input = not self._ended and self._pos == len(self._out)
        return out

    def __reduce__(self):
        raise TypeError("cannot pickle '_bz2.BZ2Decompressor' object")


BZ2Compressor.__module__ = BZ2Decompressor.__module__ = "_bz2"
