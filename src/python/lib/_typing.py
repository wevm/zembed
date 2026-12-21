"""Primitives for the typing module, ported from CPython 3.15's Objects/typevarobject.c.

The module defines TypeVar, ParamSpec, TypeVarTuple, their ParamSpec attributes,
TypeAliasType, Generic and the NoDefault marker. `Union` is the prelude's union class, which
`int | str` also returns. Each class reports `__module__ == 'typing'` and refuses subclassing
where CPython does. Substitution and type checks call into `typing` lazily, as the C code does.
"""
import sys as _sys

# Format.STRING of annotationlib, which an evaluator answers with source text.
_format_string = 4

# The absent value of an optional field, which CPython stores as NULL.
_unset = object()

Union = type(int | str)
_GenericAlias = type(list[int])


# CPython's `_idfunc` is a builtin, which binds no receiver as `NewType.__call__`.
@staticmethod
def _idfunc(x, /):
    return x


def _refuse_subclass(qualified):
    def __init_subclass__(cls, **kwargs):
        raise TypeError("type '%s' is not an acceptable base type" % qualified)
    return classmethod(__init_subclass__)


def _refuse_setattr(qualified, members, getsets):
    # Members report CPython's "readonly attribute" and getsets their "not writable" message.
    def __setattr__(self, name, value):
        if name in members:
            raise AttributeError("readonly attribute")
        if name in getsets:
            raise AttributeError("attribute '%s' of '%s' objects is not writable"
                                 % (name, qualified))
        object.__setattr__(self, name, value)
    return __setattr__


def _check_name(owner, name):
    if not isinstance(name, str):
        raise TypeError("%s() argument 'name' must be str, not %s"
                        % (owner, type(name).__name__))


def _caller():
    # Frame 0 is this function and frame 1 the constructor, so frame 2 made the call.
    try:
        frame = _sys._getframe(2)
    except ValueError:
        return None
    return frame.f_globals.get("__name__")


def _typing_module():
    return __import__("typing")


def _type_check(arg, msg):
    # Calling typing for None would bootstrap typing for no reason, as in CPython.
    if arg is None:
        return type(None)
    return _typing_module()._type_check(arg, msg)


def _type_repr(p):
    if p is Ellipsis:
        return "..."
    if p is type(None):
        return "None"
    if hasattr(p, "__origin__") and hasattr(p, "__args__"):
        return repr(p)
    qualname = getattr(p, "__qualname__", None)
    if qualname is None:
        return repr(p)
    module = getattr(p, "__module__", None)
    if module is None:
        return repr(p)
    if isinstance(module, str) and module == "builtins":
        return str(qualname)
    return "%s.%s" % (module, qualname)


def _unpack(param):
    return _typing_module().Unpack[param]


def _unpack_typevartuples(params):
    # A TypeVarTuple passed to Generic must be unpacked.
    if not any(type(p) is TypeVarTuple for p in params):
        return params
    return tuple(_unpack(p) if type(p) is TypeVarTuple else p for p in params)


def _variance(covariant, contravariant, infer_variance):
    if covariant and contravariant:
        raise ValueError("Bivariant types are not supported.")
    if infer_variance and (covariant or contravariant):
        raise ValueError("Variance cannot be specified with infer_variance.")


def _variance_repr(param):
    if param._infer_variance:
        return param._name
    if param._covariant:
        return "+" + param._name
    if param._contravariant:
        return "-" + param._name
    return "~" + param._name


def _not_implemented():
    # A compiled evaluator refuses formats past VALUE_WITH_FAKE_GLOBALS, as CPython's do.
    raise NotImplementedError


def _lazy(param, field, evaluate):
    # A lazy field calls its evaluator once and keeps the result.
    value = getattr(param, field)
    if value is not _unset:
        return value
    value = getattr(param, evaluate)(1)
    object.__setattr__(param, field, value)
    return value


def _default(param):
    if param._default is not _unset:
        return param._default
    if param._evaluate_default is _unset:
        return NoDefault
    return _lazy(param, "_default", "_evaluate_default")


def _evaluator(param, evaluate, field):
    if getattr(param, evaluate) is not _unset:
        return getattr(param, evaluate)
    if getattr(param, field) is not _unset:
        return _ConstEvaluator._make(getattr(param, field))
    return None


def _has_default(param):
    if param._evaluate_default is not _unset:
        return True
    return param._default is not NoDefault and param._default is not _unset


def _init_fields(param, fields):
    for name, value in fields.items():
        object.__setattr__(param, name, value)


def _union_or(self, other):
    return Union[self, other]


def _union_ror(self, other):
    return Union[other, self]


def _prepare_subst(self, alias, args):
    # A TypeVar without a value in `args` takes its default or fails.
    params = alias.__parameters__
    i = params.index(self)
    args_len = len(args)
    if i < args_len:
        return args
    if i == args_len:
        dflt = _default(self)
        if dflt is not NoDefault:
            return args + (dflt,)
    raise TypeError("Too few arguments for %s; actual %d, expected at least %d"
                    % (alias, args_len, i + 1))


class NoDefaultType:
    """The type of the NoDefault singleton."""

    __module__ = "builtins"
    __init_subclass__ = _refuse_subclass("NoDefaultType")

    def __new__(cls, *args, **kwargs):
        if args or kwargs:
            raise TypeError("NoDefaultType takes no arguments")
        return NoDefault

    def __repr__(self):
        return "typing.NoDefault"

    def __reduce__(self):
        return "NoDefault"


NoDefault = object.__new__(NoDefaultType)
# CPython's `_typing` exports the singleton but not its type.
del NoDefaultType


class _ConstEvaluator:
    """Internal type for implementing evaluation functions."""

    __module__ = "_typing"
    __init_subclass__ = _refuse_subclass("_typing._ConstEvaluator")

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_typing._ConstEvaluator' instances")

    @staticmethod
    def _make(value):
        ce = object.__new__(_ConstEvaluator)
        ce._value = value
        return ce

    def __repr__(self):
        return "<constevaluator %r>" % (self._value,)

    def __call__(self, *args, **kwargs):
        if kwargs:
            raise TypeError("constevaluator.__call__() takes no keyword arguments")
        if len(args) != 1:
            raise TypeError("constevaluator.__call__() takes exactly one argument (%d given)"
                            % len(args))
        fmt = args[0]
        if not isinstance(fmt, int):
            raise TypeError("'%s' object cannot be interpreted as an integer"
                            % type(fmt).__name__)
        value = self._value
        if fmt != _format_string:
            return value
        if isinstance(value, tuple):
            return "(" + ", ".join(_type_repr(v) for v in value) + ")"
        return _type_repr(value)


class TypeVar:
    """Type variable.

The preferred way to construct a type variable is via the dedicated
syntax for generic functions, classes, and type aliases::

    class Sequence[T]:  # T is a TypeVar
        ...

Reusable type variables can also be constructed manually::

   T = TypeVar('T')  # Can be anything
   S = TypeVar('S', bound=str)  # Can be any subtype of str
   A = TypeVar('A', str, bytes)  # Must be exactly str or bytes
   D = TypeVar('D', default=int)  # Defaults to int
"""

    __module__ = "typing"
    __init_subclass__ = _refuse_subclass("typing.TypeVar")
    __setattr__ = _refuse_setattr(
        "typing.TypeVar",
        ("__name__", "__covariant__", "__contravariant__", "__infer_variance__"),
        ("__bound__", "__constraints__", "__default__", "evaluate_bound",
         "evaluate_constraints", "evaluate_default"))

    def __init__(self, name, *constraints, bound=None, default=NoDefault,
                 covariant=False, contravariant=False, infer_variance=False):
        _check_name("typevar", name)
        _variance(covariant, contravariant, infer_variance)
        bound = _unset if bound is None else _type_check(bound, "Bound must be a type.")
        if len(constraints) == 1:
            raise TypeError("A single constraint is not allowed")
        if not constraints:
            constraints = _unset
        elif bound is not _unset:
            raise TypeError("Constraints cannot be combined with bound=...")
        _init_fields(self, {
            "_name": name, "_bound": bound, "_evaluate_bound": _unset,
            "_constraints": constraints, "_evaluate_constraints": _unset,
            "_default": default, "_evaluate_default": _unset,
            "_covariant": bool(covariant), "_contravariant": bool(contravariant),
            "_infer_variance": bool(infer_variance), "__module__": _caller()})

    @property
    def __name__(self):
        return self._name

    @property
    def __covariant__(self):
        return self._covariant

    @property
    def __contravariant__(self):
        return self._contravariant

    @property
    def __infer_variance__(self):
        return self._infer_variance

    @property
    def __bound__(self):
        if self._bound is _unset and self._evaluate_bound is _unset:
            return None
        return _lazy(self, "_bound", "_evaluate_bound")

    @property
    def __constraints__(self):
        if self._constraints is _unset and self._evaluate_constraints is _unset:
            return ()
        return _lazy(self, "_constraints", "_evaluate_constraints")

    @property
    def __default__(self):
        return _default(self)

    @property
    def evaluate_bound(self):
        return _evaluator(self, "_evaluate_bound", "_bound")

    @property
    def evaluate_constraints(self):
        return _evaluator(self, "_evaluate_constraints", "_constraints")

    @property
    def evaluate_default(self):
        return _evaluator(self, "_evaluate_default", "_default")

    def __repr__(self):
        return _variance_repr(self)

    __or__ = _union_or
    __ror__ = _union_ror

    def __typing_subst__(self, arg, /):
        return _typing_module()._typevar_subst(self, arg)

    def __typing_prepare_subst__(self, alias, args, /):
        return _prepare_subst(self, alias, args)

    def __reduce__(self):
        return self._name

    def has_default(self):
        return _has_default(self)

    def __mro_entries__(self, bases, /):
        raise TypeError("Cannot subclass an instance of TypeVar")


def _paramspec_attr_eq(self, other):
    if type(self) is not type(other):
        return NotImplemented
    return self.__origin__ == other.__origin__


def _paramspec_attr_ne(self, other):
    if type(self) is not type(other):
        return NotImplemented
    return self.__origin__ != other.__origin__


def _paramspec_attr_repr(attr, suffix):
    origin = attr.__origin__
    if type(origin) is ParamSpec:
        return origin._name + suffix
    return repr(origin) + suffix


class ParamSpecArgs:
    """The args for a ParamSpec object.

Given a ParamSpec object P, P.args is an instance of ParamSpecArgs.

ParamSpecArgs objects have a reference back to their ParamSpec::

    >>> P = ParamSpec("P")
    >>> P.args.__origin__ is P
    True

This type is meant for runtime introspection and has no special meaning
to static type checkers.
"""

    __module__ = "typing"
    __init_subclass__ = _refuse_subclass("typing.ParamSpecArgs")
    __setattr__ = _refuse_setattr("typing.ParamSpecArgs", ("__origin__",), ())

    def __init__(self, origin):
        object.__setattr__(self, "__origin__", origin)

    def __repr__(self):
        return _paramspec_attr_repr(self, ".args")

    __eq__ = _paramspec_attr_eq
    __ne__ = _paramspec_attr_ne
    __hash__ = None

    def __mro_entries__(self, bases, /):
        raise TypeError("Cannot subclass an instance of ParamSpecArgs")


class ParamSpecKwargs:
    """The kwargs for a ParamSpec object.

Given a ParamSpec object P, P.kwargs is an instance of ParamSpecKwargs.

ParamSpecKwargs objects have a reference back to their ParamSpec::

    >>> P = ParamSpec("P")
    >>> P.kwargs.__origin__ is P
    True

This type is meant for runtime introspection and has no special meaning
to static type checkers.
"""

    __module__ = "typing"
    __init_subclass__ = _refuse_subclass("typing.ParamSpecKwargs")
    __setattr__ = _refuse_setattr("typing.ParamSpecKwargs", ("__origin__",), ())

    def __init__(self, origin):
        object.__setattr__(self, "__origin__", origin)

    def __repr__(self):
        return _paramspec_attr_repr(self, ".kwargs")

    __eq__ = _paramspec_attr_eq
    __ne__ = _paramspec_attr_ne
    __hash__ = None

    def __mro_entries__(self, bases, /):
        raise TypeError("Cannot subclass an instance of ParamSpecKwargs")


class ParamSpec:
    """Parameter specification variable.

The preferred way to construct a parameter specification is via the
dedicated syntax for generic functions, classes, and type aliases,
where the use of '**' creates a parameter specification::

    type IntFunc[**P] = Callable[P, int]

For compatibility with Python 3.11 and earlier, ParamSpec objects
can also be created as follows::

    P = ParamSpec('P')
    DefaultP = ParamSpec('DefaultP', default=[int, str])
"""

    __module__ = "typing"
    __init_subclass__ = _refuse_subclass("typing.ParamSpec")
    __setattr__ = _refuse_setattr(
        "typing.ParamSpec",
        ("__name__", "__bound__", "__covariant__", "__contravariant__", "__infer_variance__"),
        ("args", "kwargs", "__default__", "evaluate_default"))

    def __init__(self, name, *, bound=None, default=NoDefault,
                 covariant=False, contravariant=False, infer_variance=False):
        _check_name("paramspec", name)
        _variance(covariant, contravariant, infer_variance)
        _init_fields(self, {
            "_name": name, "_bound": bound, "_default": default, "_evaluate_default": _unset,
            "_covariant": bool(covariant), "_contravariant": bool(contravariant),
            "_infer_variance": bool(infer_variance), "__module__": _caller()})

    @property
    def __name__(self):
        return self._name

    @property
    def __bound__(self):
        return None if self._bound is _unset else self._bound

    @property
    def __covariant__(self):
        return self._covariant

    @property
    def __contravariant__(self):
        return self._contravariant

    @property
    def __infer_variance__(self):
        return self._infer_variance

    @property
    def args(self):
        """Represents positional arguments."""
        return ParamSpecArgs(self)

    @property
    def kwargs(self):
        """Represents keyword arguments."""
        return ParamSpecKwargs(self)

    @property
    def __default__(self):
        """The default value for this ParamSpec."""
        return _default(self)

    @property
    def evaluate_default(self):
        return _evaluator(self, "_evaluate_default", "_default")

    def __repr__(self):
        return _variance_repr(self)

    # Unions of ParamSpecs have no defined meaning, but CPython allows them.
    __or__ = _union_or
    __ror__ = _union_ror

    def __typing_subst__(self, arg, /):
        return _typing_module()._paramspec_subst(self, arg)

    def __typing_prepare_subst__(self, alias, args, /):
        return _typing_module()._paramspec_prepare_subst(self, alias, args)

    def __reduce__(self):
        return self._name

    def has_default(self):
        return _has_default(self)

    def __mro_entries__(self, bases, /):
        raise TypeError("Cannot subclass an instance of ParamSpec")


class TypeVarTuple:
    """Type variable tuple. A specialized form of type variable that enables
variadic generics.

The preferred way to construct a type variable tuple is via the
dedicated syntax for generic functions, classes, and type aliases,
where a single '*' indicates a type variable tuple::

    def move_first_element_to_last[T, *Ts](tup: tuple[T, *Ts]) -> tuple[*Ts, T]:
        return (*tup[1:], tup[0])

For compatibility with Python 3.11 and earlier, TypeVarTuple objects
can also be created as follows::

    Ts = TypeVarTuple('Ts')  # Can be given any name
    DefaultTs = TypeVarTuple('Ts', default=(str, int))
"""

    __module__ = "typing"
    __init_subclass__ = _refuse_subclass("typing.TypeVarTuple")
    __setattr__ = _refuse_setattr(
        "typing.TypeVarTuple",
        ("__name__", "__bound__", "__covariant__", "__contravariant__", "__infer_variance__"),
        ("__default__", "evaluate_default"))

    def __init__(self, name, *, default=NoDefault, bound=None,
                 covariant=False, contravariant=False, infer_variance=False):
        _check_name("typevartuple", name)
        _variance(covariant, contravariant, infer_variance)
        _init_fields(self, {
            "_name": name, "_bound": bound, "_default": default, "_evaluate_default": _unset,
            "_covariant": bool(covariant), "_contravariant": bool(contravariant),
            "_infer_variance": bool(infer_variance), "__module__": _caller()})

    @property
    def __name__(self):
        return self._name

    @property
    def __bound__(self):
        return None if self._bound is _unset else self._bound

    @property
    def __covariant__(self):
        return self._covariant

    @property
    def __contravariant__(self):
        return self._contravariant

    @property
    def __infer_variance__(self):
        return self._infer_variance

    @property
    def __default__(self):
        """The default value for this TypeVarTuple."""
        return _default(self)

    @property
    def evaluate_default(self):
        return _evaluator(self, "_evaluate_default", "_default")

    def __iter__(self):
        return iter((_unpack(self),))

    def __repr__(self):
        return _variance_repr(self)

    def __typing_subst__(self, arg, /):
        raise TypeError("Substitution of bare TypeVarTuple is not supported")

    def __typing_prepare_subst__(self, alias, args, /):
        return _typing_module()._typevartuple_prepare_subst(self, alias, args)

    def __reduce__(self):
        return self._name

    def has_default(self):
        return _has_default(self)

    def __mro_entries__(self, bases, /):
        raise TypeError("Cannot subclass an instance of TypeVarTuple")


def _type_param_default(param):
    if type(param) is TypeVar or type(param) is ParamSpec or type(param) is TypeVarTuple:
        return _default(param)
    raise TypeError("Expected a type param, got %r" % (param,))


def _check_type_params(type_params):
    # A parameter without a default may not follow one with a default.
    if type_params is _unset or not type_params:
        return _unset
    default_seen = False
    for param in type_params:
        if _type_param_default(param) is not NoDefault:
            default_seen = True
        elif default_seen:
            raise TypeError("non-default type parameter '%r' follows default type parameter"
                            % (param,))
    return type_params


def _alias_setattr(self, name, value):
    # A type alias has no __dict__, and only its __module__ is writable.
    if name == "__module__":
        object.__setattr__(self, name, value)
        return
    if name in ("__name__", "__qualname__"):
        raise AttributeError("readonly attribute")
    if name in ("__parameters__", "__type_params__", "__value__", "evaluate_value"):
        raise AttributeError("attribute '%s' of 'typing.TypeAliasType' objects is not writable"
                             % name)
    raise AttributeError("'typing.TypeAliasType' object has no attribute '%s' and no __dict__ "
                         "for setting new attributes" % name)


def _alias_unionable(obj):
    return (obj is None or isinstance(obj, type) or isinstance(obj, _GenericAlias)
            or type(obj) is Union or type(obj) is TypeAliasType or type(obj) is sentinel)


class TypeAliasType:
    """Type alias.

Type aliases are created through the type statement::

    type Alias = int

In this example, Alias and int will be treated equivalently by static
type checkers.

At runtime, Alias is an instance of TypeAliasType. The __name__
attribute holds the name of the type alias. The value of the type alias
is stored in the __value__ attribute. It is evaluated lazily, so the
value is computed only if the attribute is accessed. The __module__
attribute holds the name of the module in which the type alias was
defined. It can be assigned to.

Type aliases can also be generic::

    type ListOrSet[T] = list[T] | set[T]

In this case, the type parameters of the alias are stored in the
__type_params__ attribute.

See PEP 695 for more information.
"""

    __module__ = "typing"
    __init_subclass__ = _refuse_subclass("typing.TypeAliasType")
    __setattr__ = _alias_setattr

    def __init__(self, name, value, *, type_params=_unset, qualname=None):
        if type_params is not _unset and not isinstance(type_params, tuple):
            raise TypeError("type_params must be a tuple")
        _check_name("typealias", name)
        if qualname is None:
            qualname = name
        elif not isinstance(qualname, str):
            raise TypeError("qualname must be a string")
        _init_fields(self, {
            "__name__": name, "__qualname__": qualname,
            "_type_params": _check_type_params(type_params),
            "_compute_value": _unset, "_value": value, "__module__": _caller()})

    @property
    def __value__(self):
        if self._value is _unset:
            object.__setattr__(self, "_value", self._compute_value(1))
        return self._value

    @property
    def evaluate_value(self):
        if self._compute_value is not _unset:
            return self._compute_value
        return _ConstEvaluator._make(self._value)

    @property
    def __parameters__(self):
        if self._type_params is _unset:
            return ()
        return _unpack_typevartuples(self._type_params)

    @property
    def __type_params__(self):
        if self._type_params is _unset:
            return ()
        return self._type_params

    def __repr__(self):
        return self.__qualname__

    def __reduce__(self):
        return self.__name__

    def __getitem__(self, args):
        if self._type_params is _unset:
            raise TypeError("Only generic type aliases are subscriptable")
        return _GenericAlias(self, args)

    def __iter__(self):
        return iter((_unpack(self),))

    def __or__(self, other):
        if not _alias_unionable(other):
            return NotImplemented
        return Union[self, other]

    def __ror__(self, other):
        if not _alias_unionable(other):
            return NotImplemented
        return Union[other, self]


class Generic:
    """Abstract base class for generic types.

On Python 3.12 and newer, generic classes implicitly inherit from
Generic when they declare a parameter list after the class's name::

    class Mapping[KT, VT]:
        def __getitem__(self, key: KT) -> VT:
            ...
        # Etc.

On older versions of Python, however, generic classes have to
explicitly inherit from Generic.
"""

    __module__ = "typing"

    @classmethod
    def __class_getitem__(cls, *args, **kwargs):
        """Parameterizes a generic class.

At least, parameterizing a generic class is the *main* thing this
method does. For example, for some generic class `Foo`, this is
called when we do `Foo[int]` - there, with `cls=Foo` and
`params=int`.
"""
        return _typing_module()._generic_class_getitem(cls, *args, **kwargs)

    @classmethod
    def __init_subclass__(cls, *args, **kwargs):
        """Function to initialize subclasses."""
        return _typing_module()._generic_init_subclass(cls, *args, **kwargs)


def _make_typevar(name, evaluate_bound, evaluate_constraints):
    # The type parameter syntax creates a TypeVar that infers its variance.
    tv = object.__new__(TypeVar)
    _init_fields(tv, {
        "_name": name, "_bound": _unset, "_evaluate_bound": evaluate_bound,
        "_constraints": _unset, "_evaluate_constraints": evaluate_constraints,
        "_default": _unset, "_evaluate_default": _unset,
        "_covariant": False, "_contravariant": False, "_infer_variance": True})
    return tv


def _make_paramspec(name):
    ps = object.__new__(ParamSpec)
    _init_fields(ps, {
        "_name": name, "_bound": _unset, "_default": _unset, "_evaluate_default": _unset,
        "_covariant": False, "_contravariant": False, "_infer_variance": True})
    return ps


def _make_typevartuple(name):
    tvt = object.__new__(TypeVarTuple)
    _init_fields(tvt, {
        "_name": name, "_bound": _unset, "_default": _unset, "_evaluate_default": _unset,
        "_covariant": False, "_contravariant": False, "_infer_variance": True})
    return tvt


def _set_typeparam_default(param, evaluate_default):
    if type(param) is TypeVar or type(param) is ParamSpec or type(param) is TypeVarTuple:
        object.__setattr__(param, "_evaluate_default", evaluate_default)
        return param
    raise TypeError("Expected a type param, got %r" % (param,))


def _make_typealias(name, type_params, compute_value):
    # The type statement passes a function that computes the value on first access.
    alias = object.__new__(TypeAliasType)
    if type_params is None or type_params == ():
        type_params = _unset
    _init_fields(alias, {
        "__name__": name, "__qualname__": compute_value.__code__.co_qualname,
        "_type_params": type_params, "_compute_value": compute_value, "_value": _unset,
        "__module__": getattr(compute_value, "__module__", None)})
    return alias
