"""The `_queue` module, as CPython's C module: `SimpleQueue` and the `Empty` exception.

A put appends to a deque and never blocks, so a finalizer may call it while another put or a get
runs. The `_ready` lock stays held while a getter has nothing to wait for, and a put releases
it, so a blocked get wakes on the green-thread scheduler and checks the deque again.
"""

import time
from _collections import deque
from _thread import allocate_lock


class Empty(Exception):
    """Exception raised by Queue.get(block=0)/get_nowait()."""


Empty.__module__ = "_queue"


class SimpleQueue:
    """Simple, unbounded, reentrant FIFO queue."""

    __slots__ = ("_items", "_ready", "__weakref__")

    def __init__(self):
        self._items = deque()
        self._ready = allocate_lock()
        self._ready.acquire()

    def put(self, item, block=True, timeout=None):
        """Put the item on the queue."""
        self._items.append(item)
        # Two puts can both find the lock held, so the second release may fail.
        if self._ready.locked():
            try:
                self._ready.release()
            except RuntimeError:
                pass

    def put_nowait(self, item):
        """Put an item into the queue without blocking."""
        self.put(item)

    def get(self, block=True, timeout=None):
        """Remove and return an item from the queue."""
        deadline = None
        if block and timeout is not None:
            if timeout < 0:
                raise ValueError("'timeout' must be a non-negative number")
            deadline = time.monotonic() + timeout
        while not self._items:
            if not block:
                raise Empty
            if deadline is None:
                self._ready.acquire()
                continue
            left = deadline - time.monotonic()
            if left <= 0 or not self._ready.acquire(True, left):
                if self._items:
                    break
                raise Empty
        return self._items.popleft()

    def get_nowait(self):
        """Remove and return an item from the queue without blocking."""
        return self.get(False)

    def empty(self):
        """Return True if the queue is empty, False otherwise (not reliable!)."""
        return not self._items

    def qsize(self):
        """Return the approximate size of the queue (not reliable!)."""
        return len(self._items)

    def __class_getitem__(cls, item):
        import types

        return types.GenericAlias(cls, item)


SimpleQueue.__module__ = "_queue"
