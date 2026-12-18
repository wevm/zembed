"""Heap queue algorithm (a.k.a. priority queue), as CPython's `_heapq` module.

An operation on a list whose compared items are all ints and floats, all strs or all
tuples of those runs natively in `nat_rand.zig`, which the min-heap functions call first.
Any other operation runs CPython's C algorithm here, with the same comparisons in the same
order.
"""
import _native

__about__ = "Heap queues"

_PUSH, _POP, _REPLACE, _PUSHPOP, _HEAPIFY = 0, 1, 2, 3, 4


def _check(heap, name, single=False):
    if not isinstance(heap, list):
        if single:
            raise TypeError("%s() argument must be list, not %s" % (name, type(heap).__name__))
        raise TypeError("%s() argument 1 must be list, not %s" % (name, type(heap).__name__))


def _changed():
    raise RuntimeError("list changed size during iteration")


def _siftdown(heap, startpos, pos, mx):
    size = len(heap)
    if pos >= size:
        raise IndexError("index out of range")
    newitem = heap[pos]
    while pos > startpos:
        parentpos = (pos - 1) >> 1
        parent = heap[parentpos]
        cmp = parent < newitem if mx else newitem < parent
        if size != len(heap):
            _changed()
        if not cmp:
            break
        parent = heap[parentpos]
        newitem = heap[pos]
        heap[parentpos] = newitem
        heap[pos] = parent
        pos = parentpos


def _siftup(heap, pos, mx):
    endpos = len(heap)
    startpos = pos
    if pos >= endpos:
        raise IndexError("index out of range")
    limit = endpos >> 1
    while pos < limit:
        childpos = 2 * pos + 1
        if childpos + 1 < endpos:
            a = heap[childpos]
            b = heap[childpos + 1]
            cmp = b < a if mx else a < b
            if not cmp:
                childpos += 1
            if endpos != len(heap):
                _changed()
        tmp1 = heap[childpos]
        tmp2 = heap[pos]
        heap[childpos] = tmp2
        heap[pos] = tmp1
        pos = childpos
    _siftdown(heap, startpos, pos, mx)


def _push(heap, item, mx, name):
    _check(heap, name)
    if _native.heap_fast(_PUSH, heap, item, mx) is NotImplemented:
        list.append(heap, item)
        _siftdown(heap, 0, len(heap) - 1, mx)


def _pop(heap, mx, name):
    _check(heap, name, True)
    r = _native.heap_fast(_POP, heap, None, mx)
    if r is not NotImplemented:
        return r
    lastelt = list.pop(heap)
    if not heap:
        return lastelt
    returnitem = heap[0]
    list.__setitem__(heap, 0, lastelt)
    _siftup(heap, 0, mx)
    return returnitem


def _replace(heap, item, mx, name):
    _check(heap, name)
    r = _native.heap_fast(_REPLACE, heap, item, mx)
    if r is not NotImplemented:
        return r
    returnitem = heap[0]
    list.__setitem__(heap, 0, item)
    _siftup(heap, 0, mx)
    return returnitem


def _pushpop(heap, item, mx, name):
    _check(heap, name)
    r = _native.heap_fast(_PUSHPOP, heap, item, mx)
    if r is not NotImplemented:
        return r
    if not len(heap):
        return item
    top = heap[0]
    if not (item < top if mx else top < item):
        return item
    if not len(heap):
        raise IndexError("index out of range")
    returnitem = heap[0]
    list.__setitem__(heap, 0, item)
    _siftup(heap, 0, mx)
    return returnitem


def _heapify(heap, mx, name):
    _check(heap, name, True)
    if _native.heap_fast(_HEAPIFY, heap, None, mx) is NotImplemented:
        for i in range((len(heap) >> 1) - 1, -1, -1):
            _siftup(heap, i, mx)


def heappush(heap, item, /):
    """Push item onto heap, maintaining the heap invariant."""
    if _native.heap_fast(_PUSH, heap, item, False) is NotImplemented:
        _push(heap, item, False, "heappush")


def heappop(heap, /):
    """Pop the smallest item off the heap, maintaining the heap invariant."""
    r = _native.heap_fast(_POP, heap, None, False)
    return _pop(heap, False, "heappop") if r is NotImplemented else r


def heapreplace(heap, item, /):
    """Pop and return the current smallest value, and add the new item."""
    r = _native.heap_fast(_REPLACE, heap, item, False)
    return _replace(heap, item, False, "heapreplace") if r is NotImplemented else r


def heappushpop(heap, item, /):
    """Push item on the heap, then pop and return the smallest item from the heap."""
    r = _native.heap_fast(_PUSHPOP, heap, item, False)
    return _pushpop(heap, item, False, "heappushpop") if r is NotImplemented else r


def heapify(heap, /):
    """Transform list into a heap, in-place, in O(len(heap)) time."""
    _heapify(heap, False, "heapify")


def heappush_max(heap, item, /):
    """Push item onto max heap, maintaining the heap invariant."""
    _push(heap, item, True, "heappush_max")


def heappop_max(heap, /):
    """Maxheap variant of heappop."""
    return _pop(heap, True, "heappop_max")


def heapreplace_max(heap, item, /):
    """Maxheap variant of heapreplace."""
    return _replace(heap, item, True, "heapreplace_max")


def heappushpop_max(heap, item, /):
    """Maxheap variant of heappushpop."""
    return _pushpop(heap, item, True, "heappushpop_max")


def heapify_max(heap, /):
    """Maxheap variant of heapify."""
    _heapify(heap, True, "heapify_max")


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
