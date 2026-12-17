"""Module implements the Mersenne Twister random number generator, as CPython's `_random`.

The generator runs natively in `nat_rand.zig` and keeps its state in a bytearray. Seeding
with None reads 2496 bytes of the host's entropy through `_native.urandom`. A machine whose
host supplies no entropy seeds with zero words instead, so its unseeded generators are
deterministic, where CPython would fall back to the time and the process id.
"""
import _native

_N = 624


def _seed_key(n):
    """The non-negative int CPython's `random_seed` splits into key words."""
    if type(n) is int:
        return -n if n < 0 else n
    if isinstance(n, int):
        return int.__abs__(n)
    return hash(n) & 0xFFFFFFFFFFFFFFFF


class Random:
    """Random() -> create a random number generator with its own internal state."""

    def __new__(cls, *args, **kwargs):
        if cls is Random and kwargs:
            raise TypeError("Random() takes no keyword arguments")
        self = object.__new__(cls)
        self._mt_state = bytearray(4 * (_N + 1))
        return self

    def __init__(self, *args):
        if len(args) > 1:
            raise TypeError("Random expected at most 1 argument, got %d" % len(args))
        Random.seed(self, *args)

    def seed(self, n=None, /):
        """seed([n]) -> None.

        Defaults to use urandom and falls back to a combination
        of the current time and the process identifier.
        """
        if n is None:
            key = _native.urandom(4 * _N)
            _native.mt_seed(self._mt_state, bytes(4 * _N) if key is None else key)
        else:
            _native.mt_seed(self._mt_state, _seed_key(n))

    def random(self):
        """random() -> x in the interval [0, 1)."""
        return _native.mt_random(self._mt_state)

    def getrandbits(self, k, /):
        """getrandbits(k) -> x.  Generates an int with k random bits."""
        if not isinstance(k, int):
            index = getattr(type(k), "__index__", None)
            if index is None:
                raise TypeError("'%s' object cannot be interpreted as an integer"
                                % type(k).__name__)
            k = index(k)
        if k < 0:
            raise ValueError("Cannot convert negative int")
        if k >= 1 << 64:
            raise OverflowError("Python int too large for C uint64_t")
        return _native.mt_getrandbits(self._mt_state, k)

    def getstate(self):
        """getstate() -> tuple containing the current state."""
        return _native.mt_getstate(self._mt_state)

    def setstate(self, state, /):
        """setstate(state) -> None.  Restores generator state."""
        if not isinstance(state, tuple):
            raise TypeError("state vector must be a tuple")
        if len(state) != _N + 1:
            raise ValueError("state vector is the wrong size")
        words = []
        for i in range(_N):
            x = state[i]
            if not isinstance(x, int):
                raise TypeError("an integer is required")
            if x < 0:
                raise OverflowError("can't convert negative value to unsigned int")
            if x >= 1 << 64:
                raise OverflowError("Python int too large to convert to C unsigned long")
            words.append(x & 0xFFFFFFFF)
        index = state[_N]
        if not isinstance(index, int):
            index = getattr(type(index), "__index__", None)
            if index is None:
                raise TypeError("'%s' object cannot be interpreted as an integer"
                                % type(state[_N]).__name__)
            index = index(state[_N])
        if index < -(1 << 63) or index >= 1 << 63:
            raise OverflowError("Python int too large to convert to C long")
        if index < 0 or index > _N:
            raise ValueError("invalid state")
        words.append(index)
        _native.mt_setstate(self._mt_state, tuple(words))


Random.__module__ = "_random"
