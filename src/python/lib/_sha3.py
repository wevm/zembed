"""The SHA-3 and SHAKE hashes of CPython's `_sha3`.

Each hash object keeps its Keccak state in a bytearray that `nat_hash.zig` updates in place.
"""
import _native

_GIL_MINSIZE = 2048
_UNSET = object()


def _buffer(obj):
    if isinstance(obj, (bytes, bytearray)):
        return obj
    if isinstance(obj, str):
        raise TypeError("Strings must be encoded before hashing")
    try:
        return bytes(memoryview(obj))
    except TypeError:
        raise TypeError("object supporting the buffer API required") from None


def _data(fname, args, kwargs):
    if len(args) > 1:
        raise TypeError("%s() takes at most 1 positional argument (%d given)" % (fname, len(args)))
    data = args[0] if args else _UNSET
    string = _UNSET
    for k in kwargs:
        if k == "data":
            if args:
                raise TypeError("argument for %s() given by name ('data') and position (1)" % fname)
            data = kwargs[k]
        elif k == "string":
            string = kwargs[k]
        elif k != "usedforsecurity":
            raise TypeError("%s() got an unexpected keyword argument '%s'" % (fname, k))
    if string is not _UNSET:
        if data is not _UNSET:
            raise TypeError("'data' and 'string' are mutually exclusive and support for 'string' "
                            "keyword parameter is slated for removal in a future version.")
        import warnings
        warnings.warn("the 'string' keyword parameter is deprecated since Python 3.15 and slated "
                      "for removal in Python 3.19; use the 'data' keyword parameter or pass the "
                      "data to hash as a positional argument instead", DeprecationWarning, 4)
        data = string
    return data


implementation = "std.crypto"


class _Sponge:
    __slots__ = ("_state",)
    _algo = 0
    _rate = 0
    _digest_size = 0

    def __new__(cls, *args, **kwargs):
        data = _data(cls._fname, args, kwargs)
        h = object.__new__(cls)
        h._state = _native.hash_new(cls._algo)
        if data is not _UNSET:
            _native.hash_update(h._state, _buffer(data))
        return h

    @property
    def name(self):
        return type(self).__name__

    @property
    def digest_size(self):
        return self._digest_size

    @property
    def block_size(self):
        return self._rate

    @property
    def _rate_bits(self):
        return self._rate * 8

    @property
    def _capacity_bits(self):
        return 1600 - self._rate * 8

    @property
    def _suffix(self):
        return self._pad

    def update(self, *args, **kwargs):
        if kwargs:
            raise TypeError("%s.update() takes no keyword arguments" % type(self).__name__)
        if len(args) != 1:
            raise TypeError("%s.update() takes exactly one argument (%d given)"
                            % (type(self).__name__, len(args)))
        _native.hash_update(self._state, _buffer(args[0]))

    def copy(self, *args):
        if args:
            raise TypeError("copy() takes no arguments")
        other = object.__new__(type(self))
        other._state = bytearray(self._state)
        return other


class _Fixed(_Sponge):
    __slots__ = ()
    _fname = "sha3_224"
    _pad = b"\x06"

    def digest(self, *args):
        if args:
            raise TypeError("%s.digest() takes no arguments (%d given)"
                            % (type(self).__name__, len(args)))
        return _native.hash_digest(self._state, 0)

    def hexdigest(self, *args):
        if args:
            raise TypeError("%s.hexdigest() takes no arguments (%d given)"
                            % (type(self).__name__, len(args)))
        return _native.hash_digest(self._state, 0).hex()


def _length(fname, args, kwargs):
    n = len(args) + len(kwargs)
    if n > 1:
        raise TypeError("%s() takes at most 1 argument (%d given)" % (fname, n))
    if args:
        length = args[0]
    elif "length" in kwargs:
        length = kwargs["length"]
    else:
        raise TypeError("%s() missing required argument 'length' (pos 1)" % fname)
    if not isinstance(length, int):
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(length).__name__)
    if length < 0:
        raise ValueError("length cannot be negative")
    if length >= 1 << 63:
        raise OverflowError("Python int too large to convert to C ssize_t")
    if length >= 1 << 29:
        raise OverflowError("digest length is too large")
    return length


class _Shake(_Sponge):
    __slots__ = ()
    _fname = "sha3_224"
    _pad = b"\x1f"

    def digest(self, *args, **kwargs):
        return _native.hash_digest(self._state, _length("digest", args, kwargs))

    def hexdigest(self, *args, **kwargs):
        return _native.hash_digest(self._state, _length("hexdigest", args, kwargs)).hex()


class sha3_224(_Fixed):
    """sha3_224([data], *, usedforsecurity=True) -> SHA3 object

Return a new SHA3 hash object with a hashbit length of 28 bytes."""
    __slots__ = ()
    _algo, _rate, _digest_size = 6, 144, 28


class sha3_256(_Fixed):
    """sha3_256([data], *, usedforsecurity=True) -> SHA3 object

Return a new SHA3 hash object with a hashbit length of 32 bytes."""
    __slots__ = ()
    _algo, _rate, _digest_size = 7, 136, 32


class sha3_384(_Fixed):
    """sha3_384([data], *, usedforsecurity=True) -> SHA3 object

Return a new SHA3 hash object with a hashbit length of 48 bytes."""
    __slots__ = ()
    _algo, _rate, _digest_size = 8, 104, 48


class sha3_512(_Fixed):
    """sha3_512([data], *, usedforsecurity=True) -> SHA3 object

Return a new SHA3 hash object with a hashbit length of 64 bytes."""
    __slots__ = ()
    _algo, _rate, _digest_size = 9, 72, 64


class shake_128(_Shake):
    """shake_128([data], *, usedforsecurity=True) -> SHAKE object

Return a new SHAKE hash object."""
    __slots__ = ()
    _algo, _rate = 10, 168


class shake_256(_Shake):
    """shake_256([data], *, usedforsecurity=True) -> SHAKE object

Return a new SHAKE hash object."""
    __slots__ = ()
    _algo, _rate = 11, 136


# The hash types refuse new attributes, as C types do.
for _cls in (_Sponge, _Fixed, _Shake, sha3_224, sha3_256, sha3_384, sha3_512, shake_128,
             shake_256):
    _native.freeze_class(_cls)
del _cls
