"""Template strings (PEP 750): the types `t"..."` builds and their helpers."""

import _native

Template = type(t"")
Interpolation = type(t"{0}".interpolations[0])
# A subscript returns a generic alias, as `Template[str]` does in CPython.
_native.class_dict_set(Template, "__class_getitem__", classmethod(type(list[int])))
_native.class_dict_set(Interpolation, "__class_getitem__", classmethod(type(list[int])))


def convert(obj, /, conversion):
    """Convert `obj` as a formatted string literal's `!s`, `!r` or `!a` would."""
    if conversion is None:
        return obj
    if conversion == "r":
        return repr(obj)
    if conversion == "s":
        return str(obj)
    if conversion == "a":
        return ascii(obj)
    raise ValueError(f"invalid conversion specifier: {conversion}")


def _template_unpickle(*args):
    if len(args) != 2:
        raise ValueError("Template expects tuple of length 2 to unpickle")
    strings, interpolations = args
    parts = []
    for i, s in enumerate(strings):
        parts.append(s)
        if i < len(interpolations):
            parts.append(interpolations[i])
    return Template(*parts)
