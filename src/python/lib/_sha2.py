"""The SHA-224, SHA-256, SHA-384 and SHA-512 hashes of CPython's `_sha2`.

Each hash object keeps its state in a bytearray that `nat_hash.zig` updates in place.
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


class _Hash:
    __slots__ = ("_state",)
    _algo = 0
    _name = ""
    _digest_size = 0
    _block_size = 0

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '%s.%s' instances" % (cls.__module__, cls.__name__))

    @property
    def name(self):
        return self._name

    @property
    def digest_size(self):
        return self._digest_size

    @property
    def block_size(self):
        return self._block_size

    def update(self, data=_buffer, /, *args, **kwargs):
        # Exact bytes skip the checks and the conversion, since a caller may feed many small
        # pieces. `_buffer` marks a missing argument, since no caller passes it.
        if type(data) is bytes and not args and not kwargs:
            _native.hash_update(self._state, data)
            return
        if kwargs:
            raise TypeError("%s.update() takes no keyword arguments" % type(self).__name__)
        if data is _buffer or args:
            raise TypeError("%s.update() takes exactly one argument (%d given)"
                            % (type(self).__name__, len(args) + (data is not _buffer)))
        _native.hash_update(self._state, _buffer(data))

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


def _make(cls, fname, args, kwargs):
    data = _data(fname, args, kwargs)
    h = object.__new__(cls)
    h._state = _native.hash_new(cls._algo)
    if data is not _UNSET:
        _native.hash_update(h._state, _buffer(data))
    return h


class SHA224Type(_Hash):
    __slots__ = ()
    _algo, _name, _digest_size, _block_size = 2, "sha224", 28, 64


class SHA256Type(_Hash):
    __slots__ = ()
    _algo, _name, _digest_size, _block_size = 3, "sha256", 32, 64


class SHA384Type(_Hash):
    __slots__ = ()
    _algo, _name, _digest_size, _block_size = 4, "sha384", 48, 128


class SHA512Type(_Hash):
    __slots__ = ()
    _algo, _name, _digest_size, _block_size = 5, "sha512", 64, 128


def sha224(*args, **kwargs):
    """Return a new SHA-224 hash object; optionally initialized with a string."""
    return _make(SHA224Type, "sha224", args, kwargs)


def sha256(*args, **kwargs):
    """Return a new SHA-256 hash object; optionally initialized with a string."""
    return _make(SHA256Type, "sha256", args, kwargs)


def sha384(*args, **kwargs):
    """Return a new SHA-384 hash object; optionally initialized with a string."""
    return _make(SHA384Type, "sha384", args, kwargs)


def sha512(*args, **kwargs):
    """Return a new SHA-512 hash object; optionally initialized with a string."""
    return _make(SHA512Type, "sha512", args, kwargs)


# The hash types refuse new attributes, as C types do.
for _cls in (_Hash, SHA224Type, SHA256Type, SHA384Type, SHA512Type):
    _native.freeze_class(_cls)
del _cls
