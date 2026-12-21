"""The builtin types behind `types`, as CPython's `_types`.

Each type comes from an object of it. A capsule and a frame-locals proxy have no objects in
this interpreter, so those two are placeholder classes with CPython's names."""

import sys as _sys


def _f():
    pass


FunctionType = type(_f)
LambdaType = FunctionType
CodeType = type(_f.__code__)
MappingProxyType = type(type.__dict__)
SimpleNamespace = type(_sys.implementation)


def _cell_factory():
    a = 1

    def f():
        nonlocal a
    return f.__closure__[0]


CellType = type(_cell_factory())


def _g():
    yield 1


GeneratorType = type(_g())


async def _c():
    pass


_c = _c()
CoroutineType = type(_c)
_c.close()


async def _ag():
    yield


AsyncGeneratorType = type(_ag())


class _C:
    __slots__ = ("_slot",)

    def _m(self):
        pass


MethodType = type(_C()._m)
BuiltinFunctionType = type(len)
BuiltinMethodType = type([].append)
WrapperDescriptorType = type(object.__init__)
MethodWrapperType = type(object().__str__)
MethodDescriptorType = type(str.join)
ClassMethodDescriptorType = type(dict.__dict__["fromkeys"])
ModuleType = type(_sys)

try:
    raise TypeError
except TypeError as _exc:
    TracebackType = type(_exc.__traceback__)

FrameType = type(_sys._getframe())
GetSetDescriptorType = type(FunctionType.__code__)
MemberDescriptorType = type(_C.__dict__["_slot"])
GenericAlias = type(list[int])
UnionType = type(int | str)
EllipsisType = type(Ellipsis)
NoneType = type(None)
NotImplementedType = type(NotImplemented)


class CapsuleType:
    __slots__ = ()


class FrameLocalsProxyType:
    __slots__ = ()


# A lazy import of a loaded module is still lazy, and stays out of `sys.lazy_modules`. The
# filter stays off, since it could make the import eager.
_filter = _sys.get_lazy_imports_filter()
_sys.set_lazy_imports_filter(None)
try:
    LazyImportType = type(__lazy_import__("sys"))
finally:
    _sys.set_lazy_imports_filter(_filter)
del _filter


CapsuleType.__name__ = CapsuleType.__qualname__ = "PyCapsule"
FrameLocalsProxyType.__name__ = FrameLocalsProxyType.__qualname__ = "FrameLocalsProxy"
for _t in (CapsuleType, LazyImportType, FrameLocalsProxyType):
    _t.__module__ = "builtins"

__all__ = [
    "AsyncGeneratorType", "BuiltinFunctionType", "BuiltinMethodType", "CapsuleType", "CellType",
    "ClassMethodDescriptorType", "CodeType", "CoroutineType", "EllipsisType",
    "FrameLocalsProxyType", "FrameType", "FunctionType", "GeneratorType", "GenericAlias",
    "GetSetDescriptorType", "LambdaType", "LazyImportType", "MappingProxyType",
    "MemberDescriptorType", "MethodDescriptorType", "MethodType", "MethodWrapperType",
    "ModuleType", "NoneType", "NotImplementedType", "SimpleNamespace", "TracebackType",
    "UnionType", "WrapperDescriptorType",
]
del _sys, _f, _cell_factory, _g, _c, _ag, _C, _t
