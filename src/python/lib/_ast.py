"""The node classes of `ast`, generated from CPython 3.15's grammar.

Each row names a class, its base, its fields with their kind (`?` optional, `*` a list) and
its location attributes. `compile` builds trees of these classes for `PyCF_ONLY_AST`.
"""

_CONSTANTS = {'PyCF_ALLOW_TOP_LEVEL_AWAIT': 8192, 'PyCF_ONLY_AST': 1024, 'PyCF_OPTIMIZED_AST': 33792, 'PyCF_TYPE_COMMENTS': 4096}
_NODES = (
    ('mod', 'AST', (), (), 'mod = Module(stmt* body, type_ignore* type_ignores)\n    | Interactive(stmt* body)\n    | Expression(expr body)\n    | FunctionType(expr* argtypes, expr returns)'),
    ('Module', 'mod', (('body', '*'), ('type_ignores', '*')), (), 'Module(stmt* body, type_ignore* type_ignores)'),
    ('Interactive', 'mod', (('body', '*'),), (), 'Interactive(stmt* body)'),
    ('Expression', 'mod', (('body', ''),), (), 'Expression(expr body)'),
    ('FunctionType', 'mod', (('argtypes', '*'), ('returns', '')), (), 'FunctionType(expr* argtypes, expr returns)'),
    ('stmt', 'AST', (), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'stmt = FunctionDef(identifier name, arguments args, stmt* body, expr* decorator_list, expr? returns, string? type_comment, type_param* type_params)\n     | AsyncFunctionDef(identifier name, arguments args, stmt* body, expr* decorator_list, expr? returns, string? type_comment, type_param* type_params)\n     | ClassDef(identifier name, expr* bases, keyword* keywords, stmt* body, expr* decorator_list, type_param* type_params)\n     | Return(expr? value)\n     | Delete(expr* targets)\n     | Assign(expr* targets, expr value, string? type_comment)\n     | TypeAlias(expr name, type_param* type_params, expr value)\n     | AugAssign(expr target, operator op, expr value)\n     | AnnAssign(expr target, expr annotation, expr? value, int simple)\n     | For(expr target, expr iter, stmt* body, stmt* orelse, string? type_comment)\n     | AsyncFor(expr target, expr iter, stmt* body, stmt* orelse, string? type_comment)\n     | While(expr test, stmt* body, stmt* orelse)\n     | If(expr test, stmt* body, stmt* orelse)\n     | With(withitem* items, stmt* body, string? type_comment)\n     | AsyncWith(withitem* items, stmt* body, string? type_comment)\n     | Match(expr subject, match_case* cases)\n     | Raise(expr? exc, expr? cause)\n     | Try(stmt* body, excepthandler* handlers, stmt* orelse, stmt* finalbody)\n     | TryStar(stmt* body, excepthandler* handlers, stmt* orelse, stmt* finalbody)\n     | Assert(expr test, expr? msg)\n     | Import(alias* names, int? is_lazy)\n     | ImportFrom(identifier? module, alias* names, int? level, int? is_lazy)\n     | Global(identifier* names)\n     | Nonlocal(identifier* names)\n     | Expr(expr value)\n     | Pass\n     | Break\n     | Continue'),
    ('FunctionDef', 'stmt', (('name', ''), ('args', ''), ('body', '*'), ('decorator_list', '*'), ('returns', '?'), ('type_comment', '?'), ('type_params', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'FunctionDef(identifier name, arguments args, stmt* body, expr* decorator_list, expr? returns, string? type_comment, type_param* type_params)'),
    ('AsyncFunctionDef', 'stmt', (('name', ''), ('args', ''), ('body', '*'), ('decorator_list', '*'), ('returns', '?'), ('type_comment', '?'), ('type_params', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'AsyncFunctionDef(identifier name, arguments args, stmt* body, expr* decorator_list, expr? returns, string? type_comment, type_param* type_params)'),
    ('ClassDef', 'stmt', (('name', ''), ('bases', '*'), ('keywords', '*'), ('body', '*'), ('decorator_list', '*'), ('type_params', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'ClassDef(identifier name, expr* bases, keyword* keywords, stmt* body, expr* decorator_list, type_param* type_params)'),
    ('Return', 'stmt', (('value', '?'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Return(expr? value)'),
    ('Delete', 'stmt', (('targets', '*'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Delete(expr* targets)'),
    ('Assign', 'stmt', (('targets', '*'), ('value', ''), ('type_comment', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Assign(expr* targets, expr value, string? type_comment)'),
    ('TypeAlias', 'stmt', (('name', ''), ('type_params', '*'), ('value', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'TypeAlias(expr name, type_param* type_params, expr value)'),
    ('AugAssign', 'stmt', (('target', ''), ('op', ''), ('value', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'AugAssign(expr target, operator op, expr value)'),
    ('AnnAssign', 'stmt', (('target', ''), ('annotation', ''), ('value', '?'), ('simple', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'AnnAssign(expr target, expr annotation, expr? value, int simple)'),
    ('For', 'stmt', (('target', ''), ('iter', ''), ('body', '*'), ('orelse', '*'), ('type_comment', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'For(expr target, expr iter, stmt* body, stmt* orelse, string? type_comment)'),
    ('AsyncFor', 'stmt', (('target', ''), ('iter', ''), ('body', '*'), ('orelse', '*'), ('type_comment', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'AsyncFor(expr target, expr iter, stmt* body, stmt* orelse, string? type_comment)'),
    ('While', 'stmt', (('test', ''), ('body', '*'), ('orelse', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'While(expr test, stmt* body, stmt* orelse)'),
    ('If', 'stmt', (('test', ''), ('body', '*'), ('orelse', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'If(expr test, stmt* body, stmt* orelse)'),
    ('With', 'stmt', (('items', '*'), ('body', '*'), ('type_comment', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'With(withitem* items, stmt* body, string? type_comment)'),
    ('AsyncWith', 'stmt', (('items', '*'), ('body', '*'), ('type_comment', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'AsyncWith(withitem* items, stmt* body, string? type_comment)'),
    ('Match', 'stmt', (('subject', ''), ('cases', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Match(expr subject, match_case* cases)'),
    ('Raise', 'stmt', (('exc', '?'), ('cause', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Raise(expr? exc, expr? cause)'),
    ('Try', 'stmt', (('body', '*'), ('handlers', '*'), ('orelse', '*'), ('finalbody', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Try(stmt* body, excepthandler* handlers, stmt* orelse, stmt* finalbody)'),
    ('TryStar', 'stmt', (('body', '*'), ('handlers', '*'), ('orelse', '*'), ('finalbody', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'TryStar(stmt* body, excepthandler* handlers, stmt* orelse, stmt* finalbody)'),
    ('Assert', 'stmt', (('test', ''), ('msg', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Assert(expr test, expr? msg)'),
    ('Import', 'stmt', (('names', '*'), ('is_lazy', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Import(alias* names, int? is_lazy)'),
    ('ImportFrom', 'stmt', (('module', '?'), ('names', '*'), ('level', '?'), ('is_lazy', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'ImportFrom(identifier? module, alias* names, int? level, int? is_lazy)'),
    ('Global', 'stmt', (('names', '*'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Global(identifier* names)'),
    ('Nonlocal', 'stmt', (('names', '*'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Nonlocal(identifier* names)'),
    ('Expr', 'stmt', (('value', ''),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Expr(expr value)'),
    ('Pass', 'stmt', (), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Pass'),
    ('Break', 'stmt', (), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Break'),
    ('Continue', 'stmt', (), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Continue'),
    ('expr', 'AST', (), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'expr = BoolOp(boolop op, expr* values)\n     | NamedExpr(expr target, expr value)\n     | BinOp(expr left, operator op, expr right)\n     | UnaryOp(unaryop op, expr operand)\n     | Lambda(arguments args, expr body)\n     | IfExp(expr test, expr body, expr orelse)\n     | Dict(expr?* keys, expr* values)\n     | Set(expr* elts)\n     | ListComp(expr elt, comprehension* generators)\n     | SetComp(expr elt, comprehension* generators)\n     | DictComp(expr key, expr? value, comprehension* generators)\n     | GeneratorExp(expr elt, comprehension* generators)\n     | Await(expr value)\n     | Yield(expr? value)\n     | YieldFrom(expr value)\n     | Compare(expr left, cmpop* ops, expr* comparators)\n     | Call(expr func, expr* args, keyword* keywords)\n     | FormattedValue(expr value, int conversion, expr? format_spec)\n     | Interpolation(expr value, constant str, int conversion, expr? format_spec)\n     | JoinedStr(expr* values)\n     | TemplateStr(expr* values)\n     | Constant(constant value, string? kind)\n     | Attribute(expr value, identifier attr, expr_context ctx)\n     | Subscript(expr value, expr slice, expr_context ctx)\n     | Starred(expr value, expr_context ctx)\n     | Name(identifier id, expr_context ctx)\n     | List(expr* elts, expr_context ctx)\n     | Tuple(expr* elts, expr_context ctx)\n     | Slice(expr? lower, expr? upper, expr? step)'),
    ('BoolOp', 'expr', (('op', ''), ('values', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'BoolOp(boolop op, expr* values)'),
    ('NamedExpr', 'expr', (('target', ''), ('value', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'NamedExpr(expr target, expr value)'),
    ('BinOp', 'expr', (('left', ''), ('op', ''), ('right', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'BinOp(expr left, operator op, expr right)'),
    ('UnaryOp', 'expr', (('op', ''), ('operand', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'UnaryOp(unaryop op, expr operand)'),
    ('Lambda', 'expr', (('args', ''), ('body', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Lambda(arguments args, expr body)'),
    ('IfExp', 'expr', (('test', ''), ('body', ''), ('orelse', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'IfExp(expr test, expr body, expr orelse)'),
    ('Dict', 'expr', (('keys', '*'), ('values', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Dict(expr?* keys, expr* values)'),
    ('Set', 'expr', (('elts', '*'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Set(expr* elts)'),
    ('ListComp', 'expr', (('elt', ''), ('generators', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'ListComp(expr elt, comprehension* generators)'),
    ('SetComp', 'expr', (('elt', ''), ('generators', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'SetComp(expr elt, comprehension* generators)'),
    ('DictComp', 'expr', (('key', ''), ('value', '?'), ('generators', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'DictComp(expr key, expr? value, comprehension* generators)'),
    ('GeneratorExp', 'expr', (('elt', ''), ('generators', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'GeneratorExp(expr elt, comprehension* generators)'),
    ('Await', 'expr', (('value', ''),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Await(expr value)'),
    ('Yield', 'expr', (('value', '?'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Yield(expr? value)'),
    ('YieldFrom', 'expr', (('value', ''),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'YieldFrom(expr value)'),
    ('Compare', 'expr', (('left', ''), ('ops', '*'), ('comparators', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Compare(expr left, cmpop* ops, expr* comparators)'),
    ('Call', 'expr', (('func', ''), ('args', '*'), ('keywords', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Call(expr func, expr* args, keyword* keywords)'),
    ('FormattedValue', 'expr', (('value', ''), ('conversion', ''), ('format_spec', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'FormattedValue(expr value, int conversion, expr? format_spec)'),
    ('Interpolation', 'expr', (('value', ''), ('str', ''), ('conversion', ''), ('format_spec', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Interpolation(expr value, constant str, int conversion, expr? format_spec)'),
    ('JoinedStr', 'expr', (('values', '*'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'JoinedStr(expr* values)'),
    ('TemplateStr', 'expr', (('values', '*'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'TemplateStr(expr* values)'),
    ('Constant', 'expr', (('value', ''), ('kind', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Constant(constant value, string? kind)'),
    ('Attribute', 'expr', (('value', ''), ('attr', ''), ('ctx', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Attribute(expr value, identifier attr, expr_context ctx)'),
    ('Subscript', 'expr', (('value', ''), ('slice', ''), ('ctx', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Subscript(expr value, expr slice, expr_context ctx)'),
    ('Starred', 'expr', (('value', ''), ('ctx', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Starred(expr value, expr_context ctx)'),
    ('Name', 'expr', (('id', ''), ('ctx', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Name(identifier id, expr_context ctx)'),
    ('List', 'expr', (('elts', '*'), ('ctx', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'List(expr* elts, expr_context ctx)'),
    ('Tuple', 'expr', (('elts', '*'), ('ctx', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Tuple(expr* elts, expr_context ctx)'),
    ('Slice', 'expr', (('lower', '?'), ('upper', '?'), ('step', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'Slice(expr? lower, expr? upper, expr? step)'),
    ('expr_context', 'AST', (), (), 'expr_context = Load | Store | Del'),
    ('Load', 'expr_context', (), (), 'Load'),
    ('Store', 'expr_context', (), (), 'Store'),
    ('Del', 'expr_context', (), (), 'Del'),
    ('boolop', 'AST', (), (), 'boolop = And | Or'),
    ('And', 'boolop', (), (), 'And'),
    ('Or', 'boolop', (), (), 'Or'),
    ('operator', 'AST', (), (), 'operator = Add | Sub | Mult | MatMult | Div | Mod | Pow | LShift | RShift | BitOr | BitXor | BitAnd | FloorDiv'),
    ('Add', 'operator', (), (), 'Add'),
    ('Sub', 'operator', (), (), 'Sub'),
    ('Mult', 'operator', (), (), 'Mult'),
    ('MatMult', 'operator', (), (), 'MatMult'),
    ('Div', 'operator', (), (), 'Div'),
    ('Mod', 'operator', (), (), 'Mod'),
    ('Pow', 'operator', (), (), 'Pow'),
    ('LShift', 'operator', (), (), 'LShift'),
    ('RShift', 'operator', (), (), 'RShift'),
    ('BitOr', 'operator', (), (), 'BitOr'),
    ('BitXor', 'operator', (), (), 'BitXor'),
    ('BitAnd', 'operator', (), (), 'BitAnd'),
    ('FloorDiv', 'operator', (), (), 'FloorDiv'),
    ('unaryop', 'AST', (), (), 'unaryop = Invert | Not | UAdd | USub'),
    ('Invert', 'unaryop', (), (), 'Invert'),
    ('Not', 'unaryop', (), (), 'Not'),
    ('UAdd', 'unaryop', (), (), 'UAdd'),
    ('USub', 'unaryop', (), (), 'USub'),
    ('cmpop', 'AST', (), (), 'cmpop = Eq | NotEq | Lt | LtE | Gt | GtE | Is | IsNot | In | NotIn'),
    ('Eq', 'cmpop', (), (), 'Eq'),
    ('NotEq', 'cmpop', (), (), 'NotEq'),
    ('Lt', 'cmpop', (), (), 'Lt'),
    ('LtE', 'cmpop', (), (), 'LtE'),
    ('Gt', 'cmpop', (), (), 'Gt'),
    ('GtE', 'cmpop', (), (), 'GtE'),
    ('Is', 'cmpop', (), (), 'Is'),
    ('IsNot', 'cmpop', (), (), 'IsNot'),
    ('In', 'cmpop', (), (), 'In'),
    ('NotIn', 'cmpop', (), (), 'NotIn'),
    ('comprehension', 'AST', (('target', ''), ('iter', ''), ('ifs', '*'), ('is_async', '')), (), 'comprehension(expr target, expr iter, expr* ifs, int is_async)'),
    ('excepthandler', 'AST', (), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'excepthandler = ExceptHandler(expr? type, identifier? name, stmt* body)'),
    ('ExceptHandler', 'excepthandler', (('type', '?'), ('name', '?'), ('body', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'ExceptHandler(expr? type, identifier? name, stmt* body)'),
    ('arguments', 'AST', (('posonlyargs', '*'), ('args', '*'), ('vararg', '?'), ('kwonlyargs', '*'), ('kw_defaults', '*'), ('kwarg', '?'), ('defaults', '*')), (), 'arguments(arg* posonlyargs, arg* args, arg? vararg, arg* kwonlyargs, expr?* kw_defaults, arg? kwarg, expr* defaults)'),
    ('arg', 'AST', (('arg', ''), ('annotation', '?'), ('type_comment', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'arg(identifier arg, expr? annotation, string? type_comment)'),
    ('keyword', 'AST', (('arg', '?'), ('value', '')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'keyword(identifier? arg, expr value)'),
    ('alias', 'AST', (('name', ''), ('asname', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'alias(identifier name, identifier? asname)'),
    ('withitem', 'AST', (('context_expr', ''), ('optional_vars', '?')), (), 'withitem(expr context_expr, expr? optional_vars)'),
    ('match_case', 'AST', (('pattern', ''), ('guard', '?'), ('body', '*')), (), 'match_case(pattern pattern, expr? guard, stmt* body)'),
    ('pattern', 'AST', (), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'pattern = MatchValue(expr value)\n        | MatchSingleton(constant value)\n        | MatchSequence(pattern* patterns)\n        | MatchMapping(expr* keys, pattern* patterns, identifier? rest)\n        | MatchClass(expr cls, pattern* patterns, identifier* kwd_attrs, pattern* kwd_patterns)\n        | MatchStar(identifier? name)\n        | MatchAs(pattern? pattern, identifier? name)\n        | MatchOr(pattern* patterns)'),
    ('MatchValue', 'pattern', (('value', ''),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'MatchValue(expr value)'),
    ('MatchSingleton', 'pattern', (('value', ''),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'MatchSingleton(constant value)'),
    ('MatchSequence', 'pattern', (('patterns', '*'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'MatchSequence(pattern* patterns)'),
    ('MatchMapping', 'pattern', (('keys', '*'), ('patterns', '*'), ('rest', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'MatchMapping(expr* keys, pattern* patterns, identifier? rest)'),
    ('MatchClass', 'pattern', (('cls', ''), ('patterns', '*'), ('kwd_attrs', '*'), ('kwd_patterns', '*')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'MatchClass(expr cls, pattern* patterns, identifier* kwd_attrs, pattern* kwd_patterns)'),
    ('MatchStar', 'pattern', (('name', '?'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'MatchStar(identifier? name)'),
    ('MatchAs', 'pattern', (('pattern', '?'), ('name', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'MatchAs(pattern? pattern, identifier? name)'),
    ('MatchOr', 'pattern', (('patterns', '*'),), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'MatchOr(pattern* patterns)'),
    ('type_ignore', 'AST', (), (), 'type_ignore = TypeIgnore(int lineno, string tag)'),
    ('TypeIgnore', 'type_ignore', (('lineno', ''), ('tag', '')), (), 'TypeIgnore(int lineno, string tag)'),
    ('type_param', 'AST', (), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'type_param = TypeVar(identifier name, expr? bound, expr? default_value)\n           | ParamSpec(identifier name, expr? default_value)\n           | TypeVarTuple(identifier name, expr? default_value)'),
    ('TypeVar', 'type_param', (('name', ''), ('bound', '?'), ('default_value', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'TypeVar(identifier name, expr? bound, expr? default_value)'),
    ('ParamSpec', 'type_param', (('name', ''), ('default_value', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'ParamSpec(identifier name, expr? default_value)'),
    ('TypeVarTuple', 'type_param', (('name', ''), ('default_value', '?')), ('lineno', 'col_offset', 'end_lineno', 'end_col_offset'), 'TypeVarTuple(identifier name, expr? default_value)'),
)

globals().update(_CONSTANTS)

import _native

_MISSING = object()


def _tname(cls):
    """The type's name as `%T` formats it: `ast.Name`, or `__main__.MyNode`."""
    module = getattr(cls, "__module__", "builtins")
    if module == "builtins":
        return cls.__qualname__
    return "%s.%s" % (module, cls.__qualname__)


def _format_missing(missing, fields):
    total = left = len(missing)
    out = []
    for name in fields:
        if name not in missing:
            continue
        if left == 1:
            out.append("'%s'" % name)
        elif total == 2:
            out.append("'%s' and " % name)
        elif left == 2:
            out.append("'%s', and " % name)
        else:
            out.append("'%s', " % name)
        left -= 1
    return "".join(out)


class AST:
    _fields = ()
    _attributes = ()
    __match_args__ = ()

    def __init__(self, *args, **kwargs):
        cls = type(self)
        if cls in _ABSTRACT:
            import warnings
            warnings.warn(
                "Instantiating abstract AST node class %s is deprecated. "
                "This will become an error in Python 3.20" % _tname(cls),
                DeprecationWarning, stacklevel=2)
        fields = getattr(cls, "_fields", _MISSING)
        if fields is _MISSING:
            # CPython names the static `AST` type by its full name, `ast.AST`.
            name = "ast.AST" if cls is AST else cls.__name__
            raise AttributeError("type object '%s' has no attribute '_fields'" % name)
        if len(args) > len(fields):
            raise TypeError("%s constructor takes at most %d positional argument%s"
                            % (cls.__name__, len(fields), "" if len(fields) == 1 else "s"))
        remaining = set(fields)
        for name, value in zip(fields, args):
            setattr(self, name, value)
            remaining.discard(name)
        for key, value in kwargs.items():
            if key in fields:
                if key not in remaining:
                    raise TypeError("%s got multiple values for argument %r" % (_tname(cls), key))
                remaining.discard(key)
            elif key not in cls._attributes:
                raise TypeError("%s.__init__ got an unexpected keyword argument %r"
                                % (_tname(cls), key))
            setattr(self, key, value)
        if remaining:
            _init_defaults(self, cls, fields, remaining)

    def __reduce__(self):
        state = getattr(self, "__dict__", None)
        cls = type(self)
        if state is None:
            return (cls, ())
        fields = getattr(cls, "_fields", None)
        if fields is None:
            return (cls, (), state)
        args = []
        for name in fields:
            if name not in state:
                break
            args.append(None)
        return (cls, tuple(args), state)

    def __replace__(self, **kwargs):
        cls = type(self)
        payload = {}
        state = getattr(self, "__dict__", None)
        if state is not None:
            for name in getattr(cls, "_fields", ()) + getattr(cls, "_attributes", ()):
                if name in state:
                    payload[name] = state[name]
        payload.update(kwargs)
        return cls(**payload)

    def __repr__(self):
        return _repr(self, 3, set())


AST.__module__ = "ast"


def _init_defaults(self, cls, fields, remaining):
    """Gives each field the constructor left out its default, as CPython's `__init__` does."""
    types = getattr(cls, "_field_types", None)
    if types is None:
        return
    missing = set()
    for name in fields:
        if name not in remaining:
            continue
        if name not in types:
            raise TypeError("Field %r is missing from %s._field_types" % (name, _tname(cls)))
        kind = type(types[name]).__name__
        if kind in ("Union", "UnionType"):
            continue
        if kind == "GenericAlias":
            setattr(self, name, [])
        elif types[name] is expr_context:
            setattr(self, name, _LOAD)
        else:
            missing.add(name)
    if missing:
        raise TypeError("%s.__init__ missing %d required positional argument%s: %s"
                        % (_tname(cls), len(missing), "" if len(missing) == 1 else "s",
                           _format_missing(missing, fields)))


def _repr(node, depth, seen):
    name = type(node).__name__
    if depth <= 0 or id(node) in seen:
        return name + "(...)"
    fields = type(node)._fields
    if not fields:
        return name + "()"
    seen.add(id(node))
    try:
        parts = []
        for field in fields:
            value = getattr(node, field)
            if isinstance(value, (list, tuple)):
                text = _repr_list(value, depth, seen)
            elif isinstance(value, AST):
                text = _repr(value, depth - 1, seen)
            else:
                text = repr(value)
            parts.append("%s=%s" % (field, text))
        return "%s(%s)" % (name, ", ".join(parts))
    finally:
        seen.discard(id(node))


def _repr_list(items, depth, seen):
    """The first and last items of a list field, with `...` for the rest."""
    if not items:
        return repr(items)
    shown = [items[0]] if len(items) == 1 else [items[0], items[-1]]
    out = []
    for i, item in enumerate(shown):
        if isinstance(item, AST):
            out.append(_repr(item, depth - 1, seen))
        else:
            out.append(repr(item))
        if i == 0 and len(items) > 2:
            out[-1] += ", ..."
    text = ", ".join(out)
    return ("[%s]" if isinstance(items, list) else "(%s)") % text


def _signature(doc):
    """The fields of a constructor's ASDL signature: (name, type, qualifier) triples."""
    if " = " in doc or "(" not in doc:
        return ()
    out = []
    for part in doc[doc.index("(") + 1:-1].split(", "):
        kind, name = part.split(" ")
        qual = ""
        while kind[-1] in "?*":
            qual = kind[-1] + qual
            kind = kind[:-1]
        out.append((name, kind, qual))
    return tuple(out)


def _make():
    g = globals()
    # A second import of the module keeps the classes of the first, as CPython's does.
    saved = _native.prelude.get("_ast_classes")
    if saved is not None:
        g.update(saved)
        return
    scalars = {"identifier": str, "string": str, "int": int, "constant": object}
    rows = []
    for name, base, fields, attrs, doc in _NODES:
        names = tuple(f for f, k in fields)
        ns = {
            "_fields": names,
            "__match_args__": names,
            "__doc__": doc,
            "__module__": "ast",
        }
        if attrs or base == "AST":
            ns["_attributes"] = attrs
        cls = type(name, (g[base],), ns)
        g[name] = cls
        if " = " in doc:
            _ABSTRACT.add(cls)
        if attrs and base == "AST":
            cls.end_lineno = None
            cls.end_col_offset = None
        rows.append((cls, _signature(doc)))
    for cls, spec in rows:
        types = {}
        for name, kind, qual in spec:
            t = scalars.get(kind) or g[kind]
            if "*" in qual:
                t = list[t]
            elif qual == "?":
                t = t | None
                setattr(cls, name, None)
            types[name] = t
        if spec or " = " not in cls.__doc__:
            cls._field_types = types
            cls.__annotations__ = types
        cls._spec = spec
    saved = {cls.__name__: cls for cls, spec in rows}
    saved["AST"] = AST
    saved["_ABSTRACT"] = _ABSTRACT
    _native.prelude["_ast_classes"] = saved


_ABSTRACT = {AST}
_make()
del _make
_LOAD = Load()


def _wire():
    """The classes in the order the machine numbers them, checked against its field counts."""
    pairs = _native.ast_wire()
    g = globals()
    out = []
    for i in range(0, len(pairs), 2):
        cls = g[pairs[i]]
        if len(cls._fields) != pairs[i + 1]:
            raise SystemError("_ast: %s has %d fields" % (pairs[i], len(cls._fields)))
        out.append(cls)
    return tuple(out)


_WIRE = _wire()
_INDEX = {cls: i for i, cls in enumerate(_WIRE)}
_LOCATED = tuple(bool(cls._attributes) for cls in _WIRE)
_SINGLE = tuple(_LOAD if cls is Load else None if cls._fields or cls._attributes else cls()
                for cls in _WIRE)
_NAMES = tuple(cls._fields for cls in _WIRE)


def _build(prog):
    """The tree of a wire program: values, then lists, then each node after its fields."""
    stack = []
    push = stack.append
    wire = _WIRE
    names = _NAMES
    located = _LOCATED
    single = _SINGLE
    i = 0
    n = len(prog)
    while i < n:
        x = prog[i]
        i += 1
        if type(x) is not int:
            push(x)
        elif x >= 0:
            s = single[x]
            if s is not None:
                push(s)
                continue
            cls = wire[x]
            node = cls.__new__(cls)
            fields = names[x]
            k = len(fields)
            if k:
                d = node.__dict__
                base = len(stack) - k
                for j in range(k):
                    d[fields[j]] = stack[base + j]
                del stack[base:]
            if located[x]:
                node.lineno = prog[i]
                node.col_offset = prog[i + 1]
                node.end_lineno = prog[i + 2]
                node.end_col_offset = prog[i + 3]
                i += 4
            push(node)
        elif x == -1:
            push(prog[i])
            i += 1
        elif x == -3:
            push(int(prog[i], 0))
            i += 1
        elif x == -7:
            push(_identifier(prog[i]))
            i += 1
        elif x == -4:
            push(complex(prog[i], prog[i + 1]))
            i += 2
        else:
            k = prog[i]
            i += 1
            base = len(stack) - k
            items = stack[base:]
            del stack[base:]
            push(items if x == -2 else tuple(items) if x == -5 else frozenset(items))
    return stack[0]


def _identifier(name):
    """A name that is not ASCII, normalized to NFKC as CPython's parser does."""
    import unicodedata
    value = unicodedata.normalize("NFKC", name)
    if type(value) is not str:
        raise TypeError("unicodedata.normalize() must return a string, not %s"
                        % type(value).__name__)
    if value in ("True", "False", "None"):
        raise ValueError("identifier field can't represent '%s' constant" % value)
    return value


def _is_abstract(cls):
    """Whether `cls` is a sum type of the grammar, or `AST` itself."""
    return cls in _ABSTRACT


_ROOTS = {"exec": "Module", "eval": "Expression", "single": "Interactive",
          "func_type": "FunctionType"}


def _compile(source, filename, mode, flags=0, optimize=-1, feature_version=-1):
    """`compile()` for a tree, or for a source with `PyCF_ONLY_AST`."""
    if isinstance(filename, bytes):
        filename = filename.decode("utf-8", "surrogateescape")
    elif not isinstance(filename, str):
        filename = str(filename)
    if optimize < -1 or optimize > 2:
        raise ValueError("compile(): invalid optimize value")
    level = 0 if optimize == -1 else optimize
    optimized = (flags & PyCF_OPTIMIZED_AST) == PyCF_OPTIMIZED_AST
    if not isinstance(source, AST):
        if not flags & PyCF_ONLY_AST:
            raise TypeError("compile() arg 1 must be a string, bytes or AST object")
        tree = _build(_native.ast_parse(source, filename, mode))
        if flags & PyCF_TYPE_COMMENTS and type(tree) is Module:
            tree.type_ignores = _type_ignores(source, tree)
        if 0 <= feature_version < 15:
            _check_feature(tree, feature_version, filename)
        return _optimize(tree, level) if optimized else tree
    root = globals()[_ROOTS[mode]]
    if not isinstance(source, root):
        raise TypeError("expected %s node, got %s" % (root.__name__, type(source).__name__))
    prog = []
    _emit(source, "mod", prog)
    _validate_mod(source)
    if flags & PyCF_ONLY_AST:
        tree = _build(prog)
        return _optimize(tree, level) if optimized else tree
    if mode == "func_type":
        raise ValueError("compile() mode 'func_type' requires flag PyCF_ONLY_AST")
    _check_placement(source, filename, bool(flags & PyCF_ALLOW_TOP_LEVEL_AWAIT))
    return _native.ast_compile(prog, filename, mode)


def _string_spans(tree):
    """The byte spans of the string literals in `tree`, by each line they cover."""
    spans = {}
    stack = [tree]
    while stack:
        node = stack.pop()
        kind = type(node)
        if kind in (JoinedStr, TemplateStr) or (
                kind is Constant and type(node.value) in (str, bytes)):
            span = (node.lineno, node.col_offset, node.end_lineno, node.end_col_offset)
            for line in range(node.lineno, node.end_lineno + 1):
                spans.setdefault(line, []).append(span)
            continue
        for field in kind._fields:
            value = getattr(node, field, None)
            if isinstance(value, list):
                stack.extend(item for item in value if isinstance(item, AST))
            elif isinstance(value, AST):
                stack.append(value)
    return spans


def _comment_start(line, number, spans):
    """The byte offset of the comment on `line`, or -1 when it holds none."""
    col = line.find(b"#")
    while col >= 0:
        inside = False
        for start_line, start_col, end_line, end_col in spans.get(number, ()):
            if (start_line, start_col) <= (number, col) < (end_line, end_col):
                inside = True
        if not inside:
            return col
        col = line.find(b"#", col + 1)
    return -1


def _type_ignores(source, tree):
    """The `TypeIgnore` nodes CPython's tokenizer makes of `# type: ignore` comments."""
    if isinstance(source, str):
        source = source.encode("utf-8", "surrogatepass")
    source = bytes(source)
    spans = _string_spans(tree)
    out = []
    for number, raw in enumerate(source.splitlines(True), 1):
        line = raw.rstrip(b"\r\n")
        col = _comment_start(line, number, spans)
        if col < 0:
            continue
        rest = line[col + 1:].lstrip(b" \t")
        if not rest.startswith(b"type:"):
            continue
        rest = rest[5:].lstrip(b" \t")
        tail = rest[6:]
        if not rest.startswith(b"ignore") or (tail and (tail[0] >= 128 or chr(tail[0]).isalnum())):
            continue
        if not line[:col].strip(b" \t\x0c"):
            tail += raw[len(line):]
        out.append(TypeIgnore(lineno=number, tag=tail.decode("utf-8", "replace")))
    return out


def _optimize(tree, level):
    """The folds CPython 3.15 makes in an optimized tree: `__debug__` and literal patterns."""
    stack = [tree]
    while stack:
        node = stack.pop()
        for field in type(node)._fields:
            value = getattr(node, field, None)
            if isinstance(value, list):
                for j, item in enumerate(value):
                    if isinstance(item, AST):
                        value[j] = _fold(item, level)
                        stack.append(value[j])
            elif isinstance(value, AST):
                folded = _fold(value, level)
                if folded is not value:
                    setattr(node, field, folded)
                stack.append(folded)
    return tree


def _fold(node, level):
    kind = type(node)
    if kind is Name and node.id == "__debug__" and type(node.ctx) is Load:
        return _located(Constant(value=level == 0), node)
    if kind is BinOp and type(node.op) is Mod and type(node.left) is Constant:
        return _fold_format(node)
    if kind is MatchValue:
        node.value = _fold_literal(node.value)
    elif kind is MatchMapping:
        node.keys = [_fold_literal(key) for key in node.keys]
    elif level >= 2 and kind in (Module, FunctionDef, AsyncFunctionDef, ClassDef):
        _strip_docstring(node)
    return node


def _unlocated(node):
    node.lineno = node.col_offset = node.end_lineno = node.end_col_offset = -1
    return node


def _format_unit(fmt, pos, arg):
    """The `FormattedValue` of the `%` unit at `pos`, and the position after it, or None."""
    ljust = False
    width = prec = -1
    while pos < len(fmt) and fmt[pos] in "-+ #0":
        ljust = ljust or fmt[pos] == "-"
        pos += 1
    for which in ("width", "prec"):
        if which == "prec":
            if pos >= len(fmt) or fmt[pos] != ".":
                break
            pos += 1
            prec = 0
        digits = 0
        while pos < len(fmt) and "0" <= fmt[pos] <= "9":
            value = (width if which == "width" else prec)
            value = max(value, 0) * 10 + ord(fmt[pos]) - 48
            width, prec = (value, prec) if which == "width" else (width, value)
            pos += 1
            digits += 1
            if digits >= 3:
                return None
    if pos >= len(fmt) or fmt[pos] not in "sra":
        return None
    spec = ("" if ljust or width <= 0 else ">") + ("%d" % width if width >= 0 else "")
    spec += ".%d" % prec if prec >= 0 else ""
    value = FormattedValue(value=arg, conversion=ord(fmt[pos]),
                           format_spec=_unlocated(Constant(value=spec)) if spec else None)
    return _located(value, arg), pos + 1


def _fold_format(node):
    """CPython's fold of `'...' % (a, b)` into a `JoinedStr` of `%s`, `%r` and `%a` units."""
    fmt = node.left.value
    elts = node.right.elts if type(node.right) is Tuple else None
    if type(fmt) is not str or elts is None or any(type(e) is Starred for e in elts):
        return node
    values = []
    pos = count = 0
    while True:
        start = pos
        while pos < len(fmt) and (fmt[pos] != "%" or fmt[pos + 1:pos + 2] == "%"):
            pos += 2 if fmt[pos] == "%" else 1
        if pos > start:
            values.append(_unlocated(Constant(value=fmt[start:pos].replace("%%", "%"))))
        if pos >= len(fmt):
            break
        if count >= len(elts):
            return node
        unit = _format_unit(fmt, pos + 1, elts[count])
        count += 1
        if unit is None:
            return node
        values.append(unit[0])
        pos = unit[1]
    if count < len(elts):
        return node
    return _located(JoinedStr(values=values), node)


def _fold_literal(e):
    value = _literal(e)
    return e if value is _MISSING else _located(Constant(value=value), e)


def _strip_docstring(node):
    """Drops a docstring at `-OO`, leaving `pass` in a body that held only it."""
    body = node.body
    if not body or type(body[0]) is not Expr:
        return
    value = body[0].value
    if type(value) is not Constant or type(value.value) is not str:
        return
    if len(body) == 1:
        doc = body[0]
        body[0] = Pass(lineno=doc.lineno, col_offset=doc.col_offset, end_lineno=doc.lineno,
                       end_col_offset=doc.col_offset + 4)
    else:
        del body[0]


def _literal(e):
    """The value of a negative number or a complex sum in a pattern, or `_MISSING`."""
    if type(e) is UnaryOp and type(e.op) is USub and type(e.operand) is Constant:
        v = e.operand.value
        if type(v) in (int, float, complex):
            return -v
    if type(e) is BinOp and type(e.op) in (Add, Sub) and type(e.right) is Constant:
        left = _literal(e.left) if type(e.left) is UnaryOp else _MISSING
        if type(e.left) is Constant and type(e.left.value) in (int, float):
            left = e.left.value
        right = e.right.value
        if left is not _MISSING and type(right) is complex:
            return left + right if type(e.op) is Add else left - right
    return _MISSING


def _located(new, old):
    for name in ("lineno", "col_offset", "end_lineno", "end_col_offset"):
        setattr(new, name, getattr(old, name, None))
    return new


_PRODUCTS = ("arguments", "arg", "keyword", "alias", "withitem", "match_case", "comprehension")


def _int(value):
    if not isinstance(value, int):
        raise ValueError("invalid integer value: %r" % (value,))
    if not -2147483648 <= value <= 2147483647:
        raise OverflowError("Python int too large to convert to C int")
    return int(value)


def _location(obj, tname):
    out = []
    for name in ("lineno", "col_offset"):
        value = getattr(obj, name, _MISSING)
        if value is _MISSING:
            raise TypeError('required field "%s" missing from %s' % (name, tname))
        out.append(_int(value))
    for name, default in (("end_lineno", out[0]), ("end_col_offset", out[1])):
        value = getattr(obj, name, None)
        out.append(default if value is None else _int(value))
    return out


def _wire_class(obj, base):
    """The node class of the machine's table that `obj` is an instance of, under `base`."""
    if not isinstance(obj, base):
        return None
    for cls in type(obj).__mro__:
        if cls in _INDEX:
            return cls if issubclass(cls, base) else None
    return None


def _emit(obj, tname, prog):
    """Checks `obj` as CPython's `obj2ast` does and appends its program to `prog`."""
    g = globals()
    if tname in _PRODUCTS:
        cls = g[tname]
    else:
        cls = _wire_class(obj, g[tname])
        if cls is None:
            raise TypeError("expected some sort of %s, but got %r" % (tname, obj))
    index = _INDEX[cls]
    loc = _location(obj, tname) if _LOCATED[index] else None
    required = None
    for name, kind, qual in cls._spec:
        value = getattr(obj, name, _MISSING)
        if "*" in qual:
            if value is _MISSING:
                value = []
            if not isinstance(value, list):
                raise TypeError('%s field "%s" must be a list, not a %s'
                                % (cls.__name__, name, type(value).__name__))
            count = len(value)
            for item in value:
                _emit_field(item, kind, prog)
                if len(value) != count:
                    raise RuntimeError('%s field "%s" changed size during iteration'
                                       % (cls.__name__, name))
            prog.append(-2)
            prog.append(count)
            continue
        if value is _MISSING:
            if qual != "?":
                raise TypeError('required field "%s" missing from %s' % (name, cls.__name__))
            value = None
        if value is None and qual != "?" and kind not in ("int", "constant", "string"):
            required = required or name
        if value is None and qual == "?" and kind == "int":
            value = 0
        _emit_field(value, kind, prog)
    if required is not None:
        raise ValueError("field '%s' is required for %s" % (required, cls.__name__))
    prog.append(index)
    if loc is not None:
        prog.extend(loc)


def _emit_field(value, kind, prog):
    if kind == "int":
        prog.append(-1)
        prog.append(_int(value))
    elif kind == "constant":
        _emit_constant(value, prog)
    elif value is None:
        prog.append(None)
    elif kind == "identifier":
        if type(value) is not str:
            raise TypeError("AST identifier must be of type str")
        prog.append(value)
    elif kind == "string":
        if type(value) is not str and type(value) is not bytes:
            raise TypeError("AST string must be of type str")
        prog.append(None)
    else:
        _emit(value, kind, prog)


def _emit_constant(value, prog):
    t = type(value)
    if value is None or value is Ellipsis or t in (bool, str, bytes, float):
        prog.append(value)
    elif t is int:
        prog.append(-3)
        prog.append(str(value) if -10 ** 1000 < value < 10 ** 1000 else hex(value))
    elif t is complex:
        prog.extend((-4, value.real, value.imag))
    elif t is tuple or t is frozenset:
        for item in value:
            _emit_constant(item, prog)
        prog.append(-5 if t is tuple else -6)
        prog.append(len(value))
    else:
        # The validator refuses the type, so the placeholder never compiles.
        prog.append(None)


def _kind(node):
    """The name of the node's class in the machine's table, for dispatch."""
    for cls in type(node).__mro__:
        if cls in _INDEX:
            return cls.__name__
    return ""


def _end(node, name, default):
    value = getattr(node, name, None)
    return default if value is None else value


def _validate_positions(node):
    line = node.lineno
    col = node.col_offset
    end_line = _end(node, "end_lineno", line)
    end_col = _end(node, "end_col_offset", col)
    if line > end_line:
        raise ValueError("AST node line range (%d, %d) is not valid" % (line, end_line))
    if (line < 0 and end_line != line) or (col < 0 and col != end_col):
        raise ValueError("AST node column range (%d, %d) for line range (%d, %d) is not valid"
                         % (col, end_col, line, end_line))
    if line == end_line and col > end_col:
        raise ValueError("line %d, column %d-%d is not a valid range" % (line, col, end_col))


def _validate_name(name):
    if name in ("None", "True", "False"):
        raise ValueError("identifier field can't represent '%s' constant" % name)


def _validate_constant(value):
    t = type(value)
    if value is None or value is Ellipsis or t in (int, float, complex, bool, str, bytes):
        return
    if t is tuple or t is frozenset:
        for item in value:
            _validate_constant(item)
        return
    raise TypeError("got an invalid type in Constant: %s" % t.__name__)


def _validate_exprs(items, ctx, null_ok=False):
    for e in items:
        if e is not None:
            _validate_expr(e, ctx)
        elif not null_ok:
            raise ValueError("None disallowed in expression list")


def _validate_stmts(items):
    for s in items:
        if s is None:
            raise ValueError("None disallowed in statement list")
        _validate_stmt(s)


def _nonempty(items, what, owner):
    if not items:
        raise ValueError("empty %s on %s" % (what, owner))


def _validate_body(body, owner):
    _nonempty(body, "body", owner)
    _validate_stmts(body)


def _validate_args(args):
    for a in args:
        _validate_positions(a)
        if a.annotation is not None:
            _validate_expr(a.annotation, "Load")


def _validate_arguments(args):
    _validate_args(args.posonlyargs)
    _validate_args(args.args)
    if args.vararg is not None and args.vararg.annotation is not None:
        _validate_expr(args.vararg.annotation, "Load")
    _validate_args(args.kwonlyargs)
    if args.kwarg is not None and args.kwarg.annotation is not None:
        _validate_expr(args.kwarg.annotation, "Load")
    if len(args.defaults) > len(args.posonlyargs) + len(args.args):
        raise ValueError("more positional defaults than args on arguments")
    if len(args.kw_defaults) != len(args.kwonlyargs):
        raise ValueError("length of kwonlyargs is not the same as kw_defaults on arguments")
    _validate_exprs(args.defaults, "Load")
    _validate_exprs(args.kw_defaults, "Load", True)


def _validate_comprehension(gens):
    if not gens:
        raise ValueError("comprehension with no generators")
    for comp in gens:
        _validate_expr(comp.target, "Store")
        _validate_expr(comp.iter, "Load")
        _validate_exprs(comp.ifs, "Load")


_CTX_KINDS = ("Attribute", "Subscript", "Starred", "Name", "List", "Tuple")


def _validate_expr(e, ctx):
    _validate_positions(e)
    kind = _kind(e)
    if kind in _CTX_KINDS:
        if kind == "Name":
            _validate_name(e.id)
        actual = _kind(e.ctx)
        if actual != ctx:
            raise ValueError("expression must have %s context but has %s instead" % (ctx, actual))
    elif ctx != "Load":
        raise ValueError("expression which can't be assigned to in %s context" % ctx)
    check = _EXPR_CHECKS.get(kind)
    if check is not None:
        check(e, ctx)


def _check_dict(e, ctx):
    if len(e.keys) != len(e.values):
        raise ValueError("Dict doesn't have the same number of keys as values")
    _validate_exprs(e.keys, "Load", True)
    _validate_exprs(e.values, "Load")


def _check_boolop(e, ctx):
    if len(e.values) < 2:
        raise ValueError("BoolOp with less than 2 values")
    _validate_exprs(e.values, "Load")


def _check_compare(e, ctx):
    if not e.comparators:
        raise ValueError("Compare with no comparators")
    if len(e.comparators) != len(e.ops):
        raise ValueError("Compare has a different number of comparators and operands")
    _validate_exprs(e.comparators, "Load")
    _validate_expr(e.left, "Load")


def _check_comp(e, ctx):
    _validate_comprehension(e.generators)
    if _kind(e) == "DictComp":
        _validate_expr(e.key, "Load")
        if e.value is not None:
            _validate_expr(e.value, "Load")
    else:
        _validate_expr(e.elt, "Load")


def _check_formatted(e, ctx):
    _validate_expr(e.value, "Load")
    if e.format_spec is not None:
        _validate_expr(e.format_spec, "Load")


def _check_named(e, ctx):
    if _kind(e.target) != "Name":
        raise TypeError("NamedExpr target must be a Name")
    _validate_expr(e.value, "Load")


def _loads(*names):
    """A check that validates each named field as a loaded expression, if it is set."""
    def check(e, ctx):
        for name in names:
            value = getattr(e, name)
            if value is not None:
                _validate_expr(value, "Load")
    return check


_EXPR_CHECKS = {
    "BoolOp": _check_boolop,
    "BinOp": _loads("left", "right"),
    "UnaryOp": _loads("operand"),
    "Lambda": lambda e, ctx: (_validate_arguments(e.args), _validate_expr(e.body, "Load")),
    "IfExp": _loads("test", "body", "orelse"),
    "Dict": _check_dict,
    "Set": lambda e, ctx: _validate_exprs(e.elts, "Load"),
    "ListComp": _check_comp,
    "SetComp": _check_comp,
    "GeneratorExp": _check_comp,
    "DictComp": _check_comp,
    "Yield": _loads("value"),
    "YieldFrom": _loads("value"),
    "Await": _loads("value"),
    "Compare": _check_compare,
    "Call": lambda e, ctx: (_validate_expr(e.func, "Load"), _validate_exprs(e.args, "Load"),
                            [_validate_expr(k.value, "Load") for k in e.keywords]),
    "Constant": lambda e, ctx: _validate_constant(e.value),
    "JoinedStr": lambda e, ctx: _validate_exprs(e.values, "Load"),
    "TemplateStr": lambda e, ctx: _validate_exprs(e.values, "Load"),
    "FormattedValue": _check_formatted,
    "Interpolation": _check_formatted,
    "Attribute": _loads("value"),
    "Subscript": _loads("slice", "value"),
    "Starred": lambda e, ctx: _validate_expr(e.value, ctx),
    "Slice": _loads("lower", "upper", "step"),
    "List": lambda e, ctx: _validate_exprs(e.elts, ctx),
    "Tuple": lambda e, ctx: _validate_exprs(e.elts, ctx),
    "NamedExpr": _check_named,
}


def _validate_type_params(params):
    for tp in params:
        if tp is None:
            continue
        _validate_positions(tp)
        _validate_name(tp.name)
        if _kind(tp) == "TypeVar" and tp.bound is not None:
            _validate_expr(tp.bound, "Load")
        if tp.default_value is not None:
            _validate_expr(tp.default_value, "Load")


def _validate_function(s, owner):
    _validate_body(s.body, owner)
    _validate_name(s.name)
    _validate_type_params(s.type_params)
    _validate_arguments(s.args)
    _validate_exprs(s.decorator_list, "Load")
    if s.returns is not None:
        _validate_expr(s.returns, "Load")


def _validate_class(s, owner):
    _validate_body(s.body, owner)
    _validate_name(s.name)
    _validate_type_params(s.type_params)
    _validate_exprs(s.bases, "Load")
    for k in s.keywords:
        _validate_expr(k.value, "Load")
    _validate_exprs(s.decorator_list, "Load")


def _validate_assign(s, owner):
    if owner == "Delete":
        _nonempty(s.targets, "targets", "Delete")
        _validate_exprs(s.targets, "Del")
        return
    _nonempty(s.targets, "targets", "Assign")
    _validate_exprs(s.targets, "Store")
    _validate_expr(s.value, "Load")


def _validate_annassign(s, owner):
    if _kind(s.target) != "Name" and s.simple:
        raise TypeError("AnnAssign with simple non-Name target")
    _validate_expr(s.target, "Store")
    if s.value is not None:
        _validate_expr(s.value, "Load")
    _validate_expr(s.annotation, "Load")


def _validate_typealias(s, owner):
    if _kind(s.name) != "Name":
        raise TypeError("TypeAlias with non-Name name")
    _validate_expr(s.name, "Store")
    _validate_type_params(s.type_params)
    _validate_expr(s.value, "Load")


def _validate_loop(s, owner):
    if owner in ("For", "AsyncFor"):
        _validate_expr(s.target, "Store")
        _validate_expr(s.iter, "Load")
    else:
        _validate_expr(s.test, "Load")
    _validate_body(s.body, owner)
    _validate_stmts(s.orelse)


def _validate_with(s, owner):
    _nonempty(s.items, "items", owner)
    for item in s.items:
        _validate_expr(item.context_expr, "Load")
        if item.optional_vars is not None:
            _validate_expr(item.optional_vars, "Store")
    _validate_body(s.body, owner)


def _validate_match(s, owner):
    _validate_expr(s.subject, "Load")
    _nonempty(s.cases, "cases", "Match")
    for case in s.cases:
        _validate_pattern(case.pattern, False)
        if case.guard is not None:
            _validate_expr(case.guard, "Load")
        _validate_body(case.body, "match_case")


def _validate_raise(s, owner):
    if s.exc is not None:
        _validate_expr(s.exc, "Load")
        if s.cause is not None:
            _validate_expr(s.cause, "Load")
    elif s.cause is not None:
        raise ValueError("Raise with cause but no exception")


def _validate_try(s, owner):
    _validate_body(s.body, owner)
    if not s.handlers and not s.finalbody:
        raise ValueError("%s has neither except handlers nor finalbody" % owner)
    if not s.handlers and s.orelse:
        raise ValueError("%s has orelse but no except handlers" % owner)
    for h in s.handlers:
        if owner == "Try":
            _validate_positions(h)
        if h.type is not None:
            _validate_expr(h.type, "Load")
        if owner == "Try" and h.name is not None:
            _validate_name(h.name)
        _validate_body(h.body, "ExceptHandler")
    _validate_stmts(s.finalbody)
    _validate_stmts(s.orelse)


def _validate_import(s, owner):
    if owner == "ImportFrom" and s.level is not None and s.level < 0:
        raise ValueError("Negative ImportFrom level")
    _nonempty(s.names, "names", owner)
    for alias in s.names:
        _validate_name(alias.name)
        if alias.asname is not None:
            _validate_name(alias.asname)


_STMT_CHECKS = {
    "FunctionDef": _validate_function,
    "AsyncFunctionDef": _validate_function,
    "ClassDef": _validate_class,
    "Return": lambda s, owner: s.value is None or _validate_expr(s.value, "Load"),
    "Delete": _validate_assign,
    "Assign": _validate_assign,
    "AugAssign": lambda s, owner: (_validate_expr(s.target, "Store"),
                                   _validate_expr(s.value, "Load")),
    "AnnAssign": _validate_annassign,
    "TypeAlias": _validate_typealias,
    "For": _validate_loop,
    "AsyncFor": _validate_loop,
    "While": _validate_loop,
    "If": _validate_loop,
    "With": _validate_with,
    "AsyncWith": _validate_with,
    "Match": _validate_match,
    "Raise": _validate_raise,
    "Try": _validate_try,
    "TryStar": _validate_try,
    "Assert": lambda s, owner: (_validate_expr(s.test, "Load"),
                                s.msg is None or _validate_expr(s.msg, "Load")),
    "Import": _validate_import,
    "ImportFrom": _validate_import,
    "Global": lambda s, owner: _nonempty(s.names, "names", owner),
    "Nonlocal": lambda s, owner: _nonempty(s.names, "names", owner),
    "Expr": lambda s, owner: _validate_expr(s.value, "Load"),
}


def _validate_stmt(s):
    _validate_positions(s)
    kind = _kind(s)
    check = _STMT_CHECKS.get(kind)
    if check is not None:
        check(s, kind)


def _literal_number(e, real, imaginary):
    t = type(e.value)
    return (real and t in (int, float)) or (imaginary and t is complex)


def _literal_negative(e, real, imaginary):
    if _kind(e.op) != "USub" or _kind(e.operand) != "Constant":
        return False
    return _literal_number(e.operand, real, imaginary)


def _literal_complex(e):
    if _kind(e.op) not in ("Add", "Sub"):
        return False
    left = _kind(e.left)
    if left == "Constant":
        ok = _literal_number(e.left, True, False)
    else:
        ok = left == "UnaryOp" and _literal_negative(e.left, True, False)
    return ok and _kind(e.right) == "Constant" and _literal_number(e.right, False, True)


def _validate_match_value(e):
    _validate_expr(e, "Load")
    kind = _kind(e)
    if kind == "Constant":
        if type(e.value) in (int, float, bytes, complex, str):
            return
        raise ValueError("unexpected constant inside of a literal pattern")
    if kind in ("Attribute", "JoinedStr", "TemplateStr"):
        return
    if kind == "UnaryOp" and _literal_negative(e, True, True):
        return
    if kind == "BinOp" and _literal_complex(e):
        return
    raise ValueError("patterns may only match literals and attribute lookups")


def _validate_capture(name):
    if name == "_":
        raise ValueError("can't capture name '_' in patterns")
    _validate_name(name)


def _validate_patterns(patterns, star_ok):
    for p in patterns:
        _validate_pattern(p, star_ok)


def _validate_pattern(p, star_ok):
    _validate_positions(p)
    kind = _kind(p)
    if kind == "MatchValue":
        _validate_match_value(p.value)
    elif kind == "MatchSingleton":
        if p.value is not None and type(p.value) is not bool:
            raise ValueError("MatchSingleton can only contain True, False and None")
    elif kind == "MatchSequence":
        _validate_patterns(p.patterns, True)
    elif kind == "MatchMapping":
        _validate_mapping(p)
    elif kind == "MatchClass":
        _validate_class_pattern(p)
    elif kind == "MatchStar":
        if not star_ok:
            raise ValueError("can't use MatchStar here")
        if p.name is not None:
            _validate_capture(p.name)
    elif kind == "MatchAs":
        if p.name is not None:
            _validate_capture(p.name)
        if p.pattern is not None:
            if p.name is None:
                raise ValueError("MatchAs must specify a target name if a pattern is given")
            _validate_pattern(p.pattern, False)
    elif kind == "MatchOr":
        if len(p.patterns) < 2:
            raise ValueError("MatchOr requires at least 2 patterns")
        _validate_patterns(p.patterns, False)


def _validate_mapping(p):
    if len(p.keys) != len(p.patterns):
        raise ValueError("MatchMapping doesn't have the same number of keys as patterns")
    if p.rest is not None:
        _validate_capture(p.rest)
    for key in p.keys:
        if _kind(key) == "Constant" and (key.value is None or type(key.value) is bool):
            continue
        _validate_match_value(key)
    _validate_patterns(p.patterns, False)


def _validate_class_pattern(p):
    if len(p.kwd_attrs) != len(p.kwd_patterns):
        raise ValueError("MatchClass doesn't have the same number of keyword attributes as patterns")
    _validate_expr(p.cls, "Load")
    cls = p.cls
    while _kind(cls) != "Name":
        if _kind(cls) != "Attribute":
            raise ValueError("MatchClass cls field can only contain Name or Attribute nodes.")
        cls = cls.value
    for name in p.kwd_attrs:
        _validate_name(name)
    _validate_patterns(p.patterns, False)
    _validate_patterns(p.kwd_patterns, False)


def _validate_mod(mod):
    kind = _kind(mod)
    if kind in ("Module", "Interactive"):
        _validate_stmts(mod.body)
    elif kind == "Expression":
        _validate_expr(mod.body, "Load")
    else:
        _validate_exprs(mod.argtypes, "Load")
        _validate_expr(mod.returns, "Load")


_OUT_OF_PLACE = {
    "Break": "'break' outside loop",
    "Continue": "'continue' not properly in loop",
    "Return": "'return' outside function",
    "Yield": "'yield' outside function",
    "YieldFrom": "'yield' outside function",
    "Await": "'await' outside function",
}

# The fields of a scope or a loop that run inside it. Other fields run outside.
_INNER = {
    "FunctionDef": ("body",),
    "AsyncFunctionDef": ("body",),
    "Lambda": ("body",),
    "ClassDef": ("body",),
    "For": ("body",),
    "AsyncFor": ("body",),
    "While": ("body",),
}


def _check_placement(tree, filename, top_level_await=False):
    """Raises the SyntaxError that CPython's compiler raises for a statement out of place."""
    stack = [(tree, False, False, False)]
    while stack:
        node, func, loop, coroutine = stack.pop()
        kind = _kind(node)
        message = None
        if kind in ("Break", "Continue"):
            message = None if loop else _OUT_OF_PLACE[kind]
        elif kind in ("Return", "Yield", "YieldFrom"):
            message = None if func else _OUT_OF_PLACE[kind]
        elif kind == "Await" and not coroutine and not (top_level_await and not func):
            message = "'await' outside async function" if func else _OUT_OF_PLACE[kind]
        if message is not None:
            end_col = _end(node, "end_col_offset", node.col_offset)
            raise SyntaxError(message, (filename, node.lineno, node.col_offset + 1, None,
                                        _end(node, "end_lineno", node.lineno), end_col + 1))
        inner = _INNER.get(kind, ())
        for field in type(node)._fields:
            value = getattr(node, field, None)
            state = (func, loop, coroutine)
            if field in inner:
                if kind in ("For", "AsyncFor", "While"):
                    state = (func, True, coroutine)
                elif kind == "ClassDef":
                    state = (False, False, False)
                else:
                    state = (True, False, kind == "AsyncFunctionDef")
            items = value if isinstance(value, list) else (value,)
            for item in items:
                if isinstance(item, AST):
                    stack.append((item,) + state)


_FEATURES = (
    ("NamedExpr", 8, "Assignment expressions are"),
    ("Match", 10, "Pattern matching is"),
    ("TryStar", 11, "Exception groups are"),
    ("TypeAlias", 12, "Type statement is"),
    ("TemplateStr", 14, "t-strings are"),
)


def _check_feature(tree, minor, filename):
    """Raises the SyntaxError of the first construct newer than Python 3.`minor`."""
    stack = [(tree, None)]
    while stack:
        node, where = stack.pop()
        if hasattr(node, "lineno"):
            where = node
        message = None
        kind = type(node).__name__
        for name, since, what in _FEATURES:
            if kind == name and minor < since:
                message = "%s only supported in Python 3.%d and greater" % (what, since)
        if kind == "arguments" and node.posonlyargs and minor < 8:
            message = "Positional-only parameters are only supported in Python 3.8 and greater"
        params = getattr(node, "type_params", None)
        if params and minor < 12:
            message = "Type parameter lists are only supported in Python 3.12 and greater"
        if kind in ("TypeVar", "ParamSpec", "TypeVarTuple") and node.default_value is not None \
                and minor < 13:
            message = "Type parameter defaults are only supported in Python 3.13 and greater"
        if kind == "ExceptHandler" and minor < 14 and type(node.type) is Tuple \
                and node.type.elts and node.type.col_offset == node.type.elts[0].col_offset:
            message = "multiple exception types must be parenthesized"
        if message is not None:
            raise SyntaxError(message, (filename, where.lineno, where.col_offset + 1, None,
                                        where.end_lineno, where.end_col_offset + 1))
        for field in type(node)._fields:
            value = getattr(node, field, None)
            for item in value if isinstance(value, list) else (value,):
                if isinstance(item, AST):
                    stack.append((item, where))


_native.prelude["_ast_impl"] = _compile
