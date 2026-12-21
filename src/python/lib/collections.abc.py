"""Abstract base classes of containers, as CPython's `collections.abc`, which names the
module `_collections_abc` itself."""
import _collections_abc
import sys

sys.modules[__name__] = _collections_abc
sys.modules["collections"].abc = _collections_abc
