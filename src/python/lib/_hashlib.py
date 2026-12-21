"""The interface of CPython's OpenSSL-backed `_hashlib`, built on the builtin hash modules.

The machine has no OpenSSL. Each `openssl_*` constructor returns the builtin module's hash
object, and `HMAC` keeps an inner and an outer builtin hash state, as RFC 2104 defines.
"""
import _blake2
import _md5
import _native
import _operator
import _sha1
import _sha2
import _sha3

_GIL_MINSIZE = 2048

compare_digest = _operator._compare_digest

_builtins = {
    "md5": _md5.md5, "sha1": _sha1.sha1,
    "sha224": _sha2.sha224, "sha256": _sha2.sha256,
    "sha384": _sha2.sha384, "sha512": _sha2.sha512,
    "sha3_224": _sha3.sha3_224, "sha3_256": _sha3.sha3_256,
    "sha3_384": _sha3.sha3_384, "sha3_512": _sha3.sha3_512,
    "shake_128": _sha3.shake_128, "shake_256": _sha3.shake_256,
}
_xofs = ("shake_128", "shake_256")

openssl_md_meth_names = frozenset(list(_builtins) + ["blake2b", "blake2s"])


class UnsupportedDigestmodError(ValueError):
    pass


def _unsupported(name):
    return UnsupportedDigestmodError(
        "[digital envelope routines] unsupported hash algorithm %s" % (name,))


class _Internal:
    __slots__ = ()

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_hashlib.%s' instances" % cls.__name__)


class HASH(_Internal):
    __slots__ = ()


class HASHXOF(HASH):
    __slots__ = ()


class _Constructor:
    """A named constructor, whose type `hmac` tells apart from other callables."""
    __slots__ = ("_name",)

    def __init__(self, name):
        self._name = name

    @property
    def __name__(self):
        return "openssl_" + self._name

    def __call__(self, *args, **kwargs):
        return _builtins[self._name](*args, **kwargs)

    def __repr__(self):
        return "<built-in function openssl_%s>" % self._name


_constructors = {}
for _name in _builtins:
    _cons = _Constructor(_name)
    globals()["openssl_" + _name] = _cons
    _constructors[_cons] = _name
del _name, _cons


def _builtin(digestmod):
    """Returns the builtin constructor `digestmod` names, or raises the unsupported error."""
    if isinstance(digestmod, _Constructor):
        name = digestmod._name
    elif isinstance(digestmod, str):
        name = digestmod.lower()
    else:
        raise _unsupported(digestmod)
    if name in ("blake2b", "blake2s"):
        return getattr(_blake2, name)
    cons = _builtins.get(name)
    if cons is None:
        raise _unsupported(digestmod)
    return cons


def new(name, /, *args, **kwargs):
    """Return a new hash object using the named algorithm."""
    if not isinstance(name, str):
        raise TypeError("new() argument 'name' must be str, not %s" % type(name).__name__)
    return _builtin(name)(*args, **kwargs)


def get_fips_mode():
    """Determine the OpenSSL FIPS mode of operation, which is always off."""
    return 0


def _bytes(obj):
    if isinstance(obj, str):
        raise TypeError("Strings must be encoded before hashing")
    try:
        return bytes(memoryview(obj))
    except TypeError:
        raise TypeError("object supporting the buffer API required") from None


def _key(obj):
    try:
        return bytes(memoryview(obj))
    except TypeError:
        raise TypeError("a bytes-like object is required, not '%s'"
                        % type(obj).__name__) from None


def _hmac_cons(digestmod):
    if digestmod is None:
        raise TypeError("Missing required parameter 'digestmod'.")
    cons = _builtin(digestmod)
    if cons is _sha3.shake_128 or cons is _sha3.shake_256:
        raise _unsupported(digestmod)
    return cons


class HMAC(_Internal):
    __slots__ = ("_inner", "_outer")

    @property
    def name(self):
        return "hmac-" + self._inner.name

    @property
    def digest_size(self):
        return self._inner.digest_size

    @property
    def block_size(self):
        return self._inner.block_size

    def update(self, msg):
        """Update the HMAC object with msg."""
        self._inner.update(_bytes(msg))

    def copy(self):
        """Return a copy ("clone") of the HMAC object."""
        other = object.__new__(HMAC)
        other._inner = self._inner.copy()
        other._outer = self._outer.copy()
        return other

    def digest(self, *args):
        """Return the digest of the bytes passed to the update() method so far."""
        if args:
            raise TypeError("HMAC.digest() takes no arguments (%d given)" % len(args))
        outer = self._outer.copy()
        outer.update(self._inner.digest())
        return outer.digest()

    def hexdigest(self, *args):
        """Return hexadecimal digest of the bytes passed to the update() method so far."""
        if args:
            raise TypeError("HMAC.hexdigest() takes no arguments (%d given)" % len(args))
        return self.digest().hex()

    def __repr__(self):
        return "<%s HMAC object @ %#x>" % (self._inner.name, id(self))


def _hmac(key, cons):
    inner = cons()
    outer = cons()
    block = inner.block_size
    if len(key) > block:
        key = cons(key).digest()
    key = key.ljust(block, b"\0")
    inner.update(key.translate(_trans_36))
    outer.update(key.translate(_trans_5c))
    h = object.__new__(HMAC)
    h._inner = inner
    h._outer = outer
    return h


# The internal types refuse new attributes, as C types do.
for _cls in (_Internal, HASH, HASHXOF, HMAC):
    _native.freeze_class(_cls)
del _cls

_trans_5c = bytes(x ^ 0x5C for x in range(256))
_trans_36 = bytes(x ^ 0x36 for x in range(256))


def hmac_new(key, msg=b"", digestmod=None):
    """Return a new hmac object."""
    key = _key(key)
    h = _hmac(key, _hmac_cons(digestmod))
    if msg is not None:
        h.update(msg)
    return h


def hmac_digest(key, msg, digest):
    """Single-shot HMAC."""
    key = _key(key)
    h = _hmac(key, _hmac_cons(digest) if digest is not None else _builtin(digest))
    h.update(msg)
    return h.digest()


def _index(value):
    if isinstance(value, float):
        raise TypeError("'float' object cannot be interpreted as an integer")
    return _operator.index(value)


def pbkdf2_hmac(hash_name, password, salt, iterations, dklen=None):
    """Password based key derivation function 2 (PKCS #5 v2.0) with HMAC as pseudorandom
    function."""
    if not isinstance(hash_name, str):
        raise TypeError("pbkdf2_hmac() argument 'hash_name' must be str, not %s"
                        % type(hash_name).__name__)
    password = _key(password)
    salt = _key(salt)
    iterations = _index(iterations)
    if iterations < 1:
        raise ValueError("iteration value must be greater than 0.")
    if iterations > 0x7FFFFFFF:
        raise OverflowError("iteration value is too great.")
    cons = _builtin(hash_name)
    if cons is _sha3.shake_128 or cons is _sha3.shake_256:
        raise ValueError("key length must be greater than 0.")
    prf = _hmac(password, cons)
    if dklen is None:
        dklen = prf.digest_size
    dklen = _index(dklen)
    if dklen < 1:
        raise ValueError("key length must be greater than 0.")
    if dklen > 0x7FFFFFFF:
        raise OverflowError("key length is too great.")
    out = bytearray()
    block = 1
    while len(out) < dklen:
        h = prf.copy()
        h.update(salt + block.to_bytes(4, "big"))
        u = h.digest()
        acc = int.from_bytes(u, "big")
        for _ in range(iterations - 1):
            h = prf.copy()
            h.update(u)
            u = h.digest()
            acc ^= int.from_bytes(u, "big")
        out += acc.to_bytes(len(u), "big")
        block += 1
    return bytes(out[:dklen])


def _scrypt_int(value):
    value = _index(value)
    if value < 0:
        raise ValueError("Cannot convert negative int")
    return value


def scrypt(password, *, salt, n, r, p, maxmem=0, dklen=64):
    """scrypt password-based key derivation function."""
    password = _key(password)
    salt = _key(salt)
    n = _scrypt_int(n)
    r = _scrypt_int(r)
    p = _scrypt_int(p)
    maxmem = _index(maxmem)
    dklen = _index(dklen)
    if n < 2 or n & (n - 1):
        raise ValueError("n must be a power of 2")
    if not -1 << 63 <= maxmem < 1 << 63:
        raise OverflowError("Python int too large to convert to C long")
    if maxmem < 0 or maxmem > 0x7FFFFFFF:
        raise ValueError("maxmem must be positive and at most 2147483647")
    if dklen < 1 or dklen > 0x7FFFFFFF:
        raise ValueError("dklen must be at least 1 and at most 2147483647")
    if r < 1 or p < 1 or r * p >= 1 << 30 or (r < 16 and n >= 1 << (16 * r)):
        raise ValueError("invalid parameter combination for n, r, p, and maxmem")
    chunk = 128 * r
    # OpenSSL's default limit is 32 MiB, and it counts the blocks of every lane and V.
    if chunk * (n + 2) + chunk * p > (maxmem or 32 << 20):
        raise ValueError("[digital envelope routines] memory limit exceeded")
    blocks = bytearray(pbkdf2_hmac("sha256", password, salt, 1, chunk * p))
    work = bytearray(chunk * (n + 2))
    for i in range(p):
        work[:chunk] = blocks[i * chunk:(i + 1) * chunk]
        _native.scrypt_romix(work, n)
        blocks[i * chunk:(i + 1) * chunk] = work[:chunk]
    return pbkdf2_hmac("sha256", password, bytes(blocks), 1, dklen)
