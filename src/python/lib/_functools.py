"""The accelerator names `functools` imports from `_functools`, served by its Python code.

This interpreter runs `functools`'s own `partial`, `reduce`, `cmp_to_key` and LRU cache
wrapper, so `_functools` re-exports them under the accelerator's names. `functools` imports
each name after it defines it, so the names resolve on first use through the module's
`__getattr__`. The functions stay unbound when a class stores them, as C builtins do.

`partial` is a subclass with the C type's rules: `func`, `args` and `keywords` are read-only,
and a call or a repr reads them once before it runs any Python code of the arguments."""

import _native
import sys as _sys

_names = ("cmp_to_key", "partial", "Placeholder", "_PlaceholderType", "_lru_cache_wrapper",
          "reduce")


def __getattr__(name):
    f = _sys.modules.get("functools")
    if name not in _names or f is None or not hasattr(f, name):
        raise AttributeError("module '_functools' has no attribute '%s'" % name)
    value = getattr(f, name)
    if name == "cmp_to_key" or name == "reduce":
        _native.unbound(value)
    if name == "partial":
        value = _c_partial(value, f.recursive_repr)
    globals()[name] = value
    return value


def _c_partial(base, recursive_repr):
    slots = {name: base.__dict__[name] for name in ("func", "args", "keywords")}

    def readonly(name):
        slot = slots[name]

        def get(self):
            return slot.__get__(self, type(self))

        def set(self, value):
            if getattr(self, "_ready", False):
                raise AttributeError("readonly attribute")
            slot.__set__(self, value)
        return property(get, set)

    func_get = slots["func"].__get__
    args_get = slots["args"].__get__
    kw_get = slots["keywords"].__get__

    class partial(base):
        __slots__ = ("_ready", "_fast")
        __doc__ = base.__doc__
        func = readonly("func")
        args = readonly("args")
        keywords = readonly("keywords")

        def __delattr__(self, name):
            if name == "__dict__":
                raise TypeError("cannot delete __dict__")
            base.__delattr__(self, name)

        def __new__(cls, func, /, *args, **keywords):
            self = base.__new__(cls, func, *args, **keywords)
            self._ready = True
            self._remember()
            return self

        def _remember(self):
            # A partial without placeholders calls its function with its arguments first,
            # which `_fast` holds so a call skips the slot reads. Its keywords dict can gain
            # items later, so a call checks that it stays empty.
            fast = self._phcount == 0
            self._fast = (func_get(self, base), args_get(self, base), kw_get(self, base)) \
                if fast else None

        def __setstate__(self, state):
            self._ready = False
            self._fast = None
            try:
                base.__setstate__(self, state)
            finally:
                self._ready = True
            self._remember()

        def __call__(self, /, *args, **keywords):
            fast = self._fast
            if fast is not None and not keywords and not fast[2]:
                return fast[0](*fast[1], *args)
            # The slots read directly, since a call is the hot path of a partial.
            func, pto_args, kw = func_get(self, base), args_get(self, base), kw_get(self, base)
            phcount = self._phcount
            if phcount:
                try:
                    pto_args = self._merger(pto_args + args)
                    args = args[phcount:]
                except IndexError:
                    raise TypeError("missing positional arguments in 'partial' call; "
                                    f"expected at least {phcount}, got {len(args)}")
            if keywords:
                # Each key hashes and compares in Python, as the C type merges a dict.
                kw = dict(kw)
                for k, v in keywords.items():
                    kw[k] = v
            return func(*pto_args, *args, **kw)

        @recursive_repr()
        def __repr__(self):
            func, args, keywords = self.func, self.args, dict(self.keywords)
            cls = type(self)
            parts = [repr(func)]
            parts.extend(repr(a) for a in args)
            parts.extend(f"{k}={v!r}" for k, v in keywords.items())
            return f"{cls.__module__}.{cls.__qualname__}({', '.join(parts)})"

    partial.__module__ = base.__module__
    partial.__qualname__ = base.__qualname__
    return partial
