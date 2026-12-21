"""Names for the interpreter's internal types, as CPython's `types` module."""
import sys as _sys


def _f():
    pass


async def _c():
    pass


def _g():
    yield 1


async def _ag():
    yield 1


class _C:
    def _m(self):
        pass


FunctionType = type(_f)
LambdaType = type(lambda: None)
CodeType = type(_f.__code__)
MappingProxyType = type(type.__dict__)
SimpleNamespace = type(_sys.implementation)
GeneratorType = type(_g())
_co = _c()
CoroutineType = type(_co)
_co.close()
AsyncGeneratorType = type(_ag())
MethodType = type(_C()._m)
BuiltinFunctionType = type(len)
BuiltinMethodType = type([].append)
MethodDescriptorType = type(list.append)
WrapperDescriptorType = type(list.append)
MethodWrapperType = type([].__len__)
GetSetDescriptorType = type(FunctionType.__code__)


class _Slotted:
    __slots__ = ("member",)


MemberDescriptorType = type(_Slotted.member)
del _Slotted
ModuleType = type(_sys)
# A lazy import of a loaded module stays lazy, and the filter stays off while it is made.
_filter = _sys.get_lazy_imports_filter()
_sys.set_lazy_imports_filter(None)
try:
    LazyImportType = type(__lazy_import__("sys"))
finally:
    _sys.set_lazy_imports_filter(_filter)
del _filter
NoneType = type(None)
EllipsisType = type(Ellipsis)
NotImplementedType = type(NotImplemented)
GenericAlias = type(list[int])
UnionType = type(int | str)
try:
    raise TypeError
except TypeError as _e:
    TracebackType = type(_e.__traceback__)
    FrameType = type(_e.__traceback__.tb_frame) if hasattr(_e.__traceback__, "tb_frame") else None


def new_class(name, bases=(), kwds=None, exec_body=None):
    kwds = dict(kwds or {})
    meta = kwds.pop("metaclass", type)
    ns = {}
    if exec_body is not None:
        exec_body(ns)
    return meta(name, tuple(bases), ns, **kwds)


def coroutine(func):
    if not callable(func):
        raise TypeError("types.coroutine() expects a callable")
    code = getattr(func, "__code__", None)
    if type(func) is FunctionType and type(code) is CodeType and code.co_flags & 0x180 == 0:
        # A generator function gains CO_ITERABLE_COROUTINE, so its generators await as they are.
        if code.co_flags & 0x20:
            func.__code__ = code.replace(co_flags=code.co_flags | 0x100)
    return func


def get_original_bases(cls):
    return cls.__dict__.get("__orig_bases__", cls.__bases__)


class DynamicClassAttribute(property):
    pass
