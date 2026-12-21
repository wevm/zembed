"""Write `src/python/docs.bin`, the docstrings and text signatures of the builtins, from
CPython 3.15.

Run it from the repository root with the oracle interpreter:

    ~/.local/bin/python3.15 tools/gen_docs.py

The script reads each class and function of the `builtins` module, the classes of
`None`, `NotImplemented` and `...`, and the generator and coroutine types. A class contributes a
record for itself and one for each method, class method, static method and descriptor in
its own `__dict__`. The prelude's `_builtin_doc` inflates the file on the first request for
the `__doc__` or `__text_signature__` of a builtin, so startup never reads it.

The file is one zlib stream of UTF-8 text. It holds records of three fields: the key, the
text signature and the docstring. A NUL byte ends each field, and a lone 0x01 byte stands
for None. A class's key is its name, a member's key is `class.member`, and a function's key
is its name.
"""
import builtins
import sys
import types
import zlib

assert sys.version_info[:2] == (3, 15), "run with the CPython 3.15 oracle"

MEMBER_TYPES = {
    "method_descriptor", "wrapper_descriptor", "classmethod_descriptor",
    "builtin_function_or_method", "getset_descriptor", "member_descriptor",
    "staticmethod", "classmethod",
}


def field(value):
    """One field: the text, or 0x01 for None, then a NUL byte."""
    if value is None:
        return "\x01\x00"
    assert "\x00" not in value
    return value + "\x00"


def records():
    """Each record as a (key, signature, doc) triple, in the order of `builtins`."""
    seen = set()
    singletons = [(t.__name__, t) for t in (type(None), type(NotImplemented), type(...),
                                            types.GeneratorType, types.CoroutineType,
                                            types.AsyncGeneratorType)]
    for name, value in list(vars(builtins).items()) + singletons:
        if isinstance(value, type):
            if value.__name__ in seen:
                continue
            seen.add(value.__name__)
            # The `__doc__` of `type` and `property` is a descriptor in the class's dict.
            doc = type.__dict__["__doc__"].__get__(value)
            yield value.__name__, value.__text_signature__, doc
            for key, member in value.__dict__.items():
                if key == "__doc__" or type(member).__name__ not in MEMBER_TYPES:
                    continue
                if isinstance(member, (staticmethod, classmethod)):
                    member = member.__func__
                sig = getattr(member, "__text_signature__", None)
                doc = getattr(member, "__doc__", None)
                doc = doc if isinstance(doc, str) else None
                if sig is None and doc is None:
                    continue
                yield value.__name__ + "." + key, sig, doc
        elif type(value).__name__ == "builtin_function_or_method":
            yield name, value.__text_signature__, value.__doc__


def main():
    text = "".join(field(k) + field(s) + field(d) for k, s, d in records())
    blob = zlib.compress(text.encode(), 9)
    with open("src/python/docs.bin", "wb") as f:
        f.write(blob)
    print("src/python/docs.bin: %d bytes from %d" % (len(blob), len(text.encode())))


if __name__ == "__main__":
    main()
