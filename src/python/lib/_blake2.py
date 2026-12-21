"""The BLAKE2b and BLAKE2s hashes of CPython's `_blake2`, with keys, salts, personalization
and the tree parameters of RFC 7693 and the BLAKE2 paper.

Each hash object keeps its state in a bytearray that `nat_hash.zig` updates in place. The last
byte of the state is the digest size.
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


BLAKE2B_SALT_SIZE = 16
BLAKE2B_PERSON_SIZE = 16
BLAKE2B_MAX_KEY_SIZE = 64
BLAKE2B_MAX_DIGEST_SIZE = 64
BLAKE2S_SALT_SIZE = 8
BLAKE2S_PERSON_SIZE = 8
BLAKE2S_MAX_KEY_SIZE = 32
BLAKE2S_MAX_DIGEST_SIZE = 32

_PARAMS = ("digest_size", "key", "salt", "person", "fanout", "depth", "leaf_size",
           "node_offset", "node_depth", "inner_size", "last_node")


def _index(v):
    if not isinstance(v, int):
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(v).__name__)
    return int(v)


def _c_int(v):
    v = _index(v)
    if v < -(1 << 31) or v >= 1 << 31:
        raise OverflowError("Python int too large to convert to C int")
    return v


def _c_unsigned(v, ctype):
    v = _index(v)
    if v < 0:
        raise ValueError("Cannot convert negative int")
    if v >= 1 << 64:
        raise OverflowError("Python int too large for C %s" % ctype)
    return v


def _bytes_arg(v):
    if isinstance(v, (bytes, bytearray)):
        return v
    if not isinstance(v, str):
        try:
            return bytes(memoryview(v))
        except TypeError:
            pass
    raise TypeError("a bytes-like object is required, not '%s'" % type(v).__name__)


def _between(name, v, low, high):
    if v < low or v > high:
        raise ValueError("'%s' must be between %d and %d" % (name, low, high))


def _maximum(name, v, size):
    if len(v) > size:
        raise ValueError("maximum %s length is %d bytes, got %d" % (name, size, len(v)))


class _Blake2:
    __slots__ = ("_state",)
    _algo = 12
    block_size = 0

    def __new__(cls, *args, **kwargs):
        fname = cls.__name__
        rest = {k: kwargs[k] for k in kwargs if k not in _PARAMS}
        data = _data(fname, args, rest)
        get = kwargs.get
        size = _c_int(get("digest_size", cls.MAX_DIGEST_SIZE))
        key = _bytes_arg(get("key", b""))
        salt = _bytes_arg(get("salt", b""))
        person = _bytes_arg(get("person", b""))
        fanout = _c_int(get("fanout", 1))
        depth = _c_int(get("depth", 1))
        leaf_size = _c_unsigned(get("leaf_size", 0), "unsigned long")
        node_offset = _c_unsigned(get("node_offset", 0), "unsigned long long")
        node_depth = _c_int(get("node_depth", 0))
        inner_size = _c_int(get("inner_size", 0))
        last_node = bool(get("last_node", False))
        if size < 1 or size > cls.MAX_DIGEST_SIZE:
            raise ValueError("digest_size for %s must be between 1 and %d bytes, got %d"
                             % (fname, cls.MAX_DIGEST_SIZE, size))
        _maximum("key", key, cls.MAX_KEY_SIZE)
        _maximum("salt", salt, cls.SALT_SIZE)
        _maximum("person", person, cls.PERSON_SIZE)
        _between("fanout", fanout, 0, 255)
        _between("depth", depth, 1, 255)
        if leaf_size > 0xFFFFFFFF:
            raise OverflowError("'leaf_size' is too large")
        if node_offset >= 1 << (64 if cls._algo == 12 else 48):
            raise OverflowError("'node_offset' is too large")
        _between("node_depth", node_depth, 0, 255)
        _between("inner_size", inner_size, 0, cls.MAX_DIGEST_SIZE)
        h = object.__new__(cls)
        h._state = _native.blake2_new(cls._algo, size, key, salt, person, fanout, depth,
                                      leaf_size, node_offset & 0xFFFFFFFF, node_offset >> 32,
                                      node_depth, inner_size, last_node)
        if data is not _UNSET:
            _native.hash_update(h._state, _buffer(data))
        return h

    @property
    def name(self):
        return type(self).__name__

    @property
    def digest_size(self):
        return self._state[-1]

    def update(self, *args, **kwargs):
        if kwargs:
            raise TypeError("%s.update() takes no keyword arguments" % type(self).__name__)
        if len(args) != 1:
            raise TypeError("%s.update() takes exactly one argument (%d given)"
                            % (type(self).__name__, len(args)))
        _native.hash_update(self._state, _buffer(args[0]))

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

    def copy(self, *args):
        if args:
            raise TypeError("copy() takes no arguments")
        other = object.__new__(type(self))
        other._state = bytearray(self._state)
        return other


class blake2b(_Blake2):
    """Return a new BLAKE2b hash object."""
    __slots__ = ()
    _algo = 12
    block_size = 128
    SALT_SIZE = BLAKE2B_SALT_SIZE
    PERSON_SIZE = BLAKE2B_PERSON_SIZE
    MAX_KEY_SIZE = BLAKE2B_MAX_KEY_SIZE
    MAX_DIGEST_SIZE = BLAKE2B_MAX_DIGEST_SIZE


class blake2s(_Blake2):
    """Return a new BLAKE2s hash object."""
    __slots__ = ()
    _algo = 13
    block_size = 64
    SALT_SIZE = BLAKE2S_SALT_SIZE
    PERSON_SIZE = BLAKE2S_PERSON_SIZE
    MAX_KEY_SIZE = BLAKE2S_MAX_KEY_SIZE
    MAX_DIGEST_SIZE = BLAKE2S_MAX_DIGEST_SIZE


# The hash types refuse new attributes, as C types do.
for _cls in (_Blake2, blake2b, blake2s):
    _native.freeze_class(_cls)
del _cls
