"""Cross-interpreter queues, as CPython's `_interpqueues` module.

The machine runs one interpreter, so a queue is a bounded deque that this interpreter puts to
and gets from. A queue lives while its references last: `create` makes it with none, `bind`
takes one, and the `release` that drops the last destroys it. `get` and `put` raise the empty
and full errors that `_register_heap_types` names, as the C module does.
"""

from _collections import deque as _deque


class QueueError(RuntimeError):
    """Indicates that a queue-related error happened."""


class QueueNotFoundError(QueueError):
    pass


QueueError.__module__ = "concurrent.interpreters"
QueueNotFoundError.__module__ = "concurrent.interpreters"


class _Queue:
    __slots__ = ("items", "maxsize", "unboundop", "fallback", "refs")

    def __init__(self, maxsize, unboundop, fallback):
        self.items = _deque()
        self.maxsize = maxsize
        self.unboundop = unboundop
        self.fallback = fallback
        self.refs = 0


_queues = {}
_next_id = [1]
_errors = [QueueError, QueueError]


def _find(qid):
    q = _queues.get(qid)
    if q is None:
        raise QueueNotFoundError("queue %d not found" % qid)
    return q


def _op(op, default):
    if op == -1:
        return default
    if op not in (1, 2, 3):
        raise ValueError("unsupported unboundop %d" % op)
    return op


def _register_heap_types(queuetype, emptyerror, fullerror):
    _errors[0] = emptyerror
    _errors[1] = fullerror


def create(maxsize, unboundop=-1, fallback=-1):
    unboundop = _op(unboundop, 1)
    qid = _next_id[0]
    _next_id[0] += 1
    _queues[qid] = _Queue(maxsize, unboundop, _op(fallback, unboundop))
    return qid


def destroy(qid):
    _find(qid)
    del _queues[qid]


def list_all():
    return [(qid, q.unboundop, q.fallback) for qid, q in _queues.items()]


def bind(qid):
    _find(qid).refs += 1


def release(qid):
    q = _find(qid)
    q.refs -= 1
    if q.refs <= 0:
        del _queues[qid]


def get_queue_defaults(qid):
    q = _find(qid)
    return (q.unboundop, q.fallback)


def get_maxsize(qid):
    return _find(qid).maxsize


def get_count(qid):
    return len(_find(qid).items)


def is_full(qid):
    q = _find(qid)
    return 0 < q.maxsize <= len(q.items)


def put(qid, obj, unboundop=-1, fallback=-1):
    q = _find(qid)
    _op(unboundop, q.unboundop)
    if 0 < q.maxsize <= len(q.items):
        raise _errors[1]("queue %d is full" % qid)
    q.items.append(obj)


def get(qid):
    q = _find(qid)
    if not q.items:
        raise _errors[0]("queue %d is empty" % qid)
    return (q.items.popleft(), None)
