"""Runs numpy's and pandas' pytest suites without pytest, for `tools/pyext.zig`.

Usage: runner.py SITE MODULE...

Each MODULE is a test file's path under SITE, such as `numpy/fft/tests/test_helper.py`. The
runner installs a small `pytest` module and a stub `hypothesis`, imports each test module with
the conftest files above it, collects its tests as pytest does (functions and methods named
`test*`, `parametrize` marks and fixtures by argument name), runs them, and prints one line per
test: a record separator, then PASS, FAIL, ERROR, SKIP, XFAIL or XPASS and the test's id. Ids
name parameters as pytest's default ids do, so they stay the same from run to run.

The same file runs under CPython with the same numpy and pandas, which records the tests that
pass there (`cpython-passing.txt`).
"""

import os
import sys
import types
import warnings

# Zembed loads numpy's extension wrongly once `importlib` is imported, so `main` imports
# numpy and pandas before these modules.
contextlib = importlib = inspect = math = re = None

try:
    import _native
except ImportError:
    _native = None

# Each test's fuel when the interpreter offers an alarm, so one test that never ends fails
# alone, and the module goes on to the next.
test_fuel = 400_000_000


class Skipped(BaseException):
    pass


class XFailed(BaseException):
    pass


class Failed(AssertionError):
    pass


class TestFuelExceeded(BaseException):
    pass


def skip(reason="", allow_module_level=False):
    raise Skipped(reason)


def xfail(reason=""):
    raise XFailed(reason)


def fail(reason="", pytrace=True):
    raise Failed(reason)


def importorskip(modname, minversion=None, reason=None, exc_type=None):
    try:
        module = importlib.import_module(modname)
    except ImportError:
        raise Skipped(reason or "could not import %r" % modname)
    return module


class ExceptionInfo:
    def __init__(self):
        self.value = None
        self.type = None
        self.tb = None

    def match(self, pattern):
        if not re.search(pattern, str(self.value)):
            raise AssertionError("pattern %r does not match %r" % (pattern, str(self.value)))
        return True

    def errisinstance(self, exc):
        return isinstance(self.value, exc)


class RaisesContext:
    def __init__(self, expected, match):
        self.expected = expected
        self.match_expr = match
        self.info = ExceptionInfo()

    def __enter__(self):
        return self.info

    def __exit__(self, kind, value, tb):
        if kind is None:
            raise Failed("DID NOT RAISE %r" % (self.expected,))
        if not issubclass(kind, self.expected):
            return False
        self.info.value, self.info.type, self.info.tb = value, kind, tb
        if self.match_expr is not None:
            self.info.match(self.match_expr)
        return True


def raises(expected, *args, match=None, **kwargs):
    ctx = RaisesContext(expected, match)
    if not args:
        return ctx
    with ctx:
        args[0](*args[1:], **kwargs)
    return ctx.info


class WarningsChecker(warnings.catch_warnings):
    def __init__(self, expected, match):
        super().__init__(record=True)
        self.expected = expected
        self.match_expr = match

    def __enter__(self):
        self.list = super().__enter__()
        warnings.simplefilter("always")
        return self

    def __exit__(self, kind, value, tb):
        super().__exit__(kind, value, tb)
        if kind is not None or self.expected is None:
            return False
        for w in self.list:
            if issubclass(w.category, self.expected):
                if self.match_expr is None or re.search(self.match_expr, str(w.message)):
                    return False
        raise Failed("DID NOT WARN %r" % (self.expected,))

    def __len__(self):
        return len(self.list)

    def __getitem__(self, i):
        return self.list[i]

    def __iter__(self):
        return iter(self.list)

    def pop(self, cls=Warning):
        for i, w in enumerate(self.list):
            if issubclass(w.category, cls):
                return self.list.pop(i)
        raise AssertionError("no %r warning" % (cls,))

    def clear(self):
        self.list[:] = []


def warns(expected=Warning, *args, match=None, **kwargs):
    checker = WarningsChecker(expected, match)
    if not args:
        return checker
    with checker:
        return args[0](*args[1:], **kwargs)


def deprecated_call(*args, **kwargs):
    return warns((DeprecationWarning, PendingDeprecationWarning, FutureWarning), *args, **kwargs)


class ApproxScalar:
    def __init__(self, expected, rel, abs_, nan_ok):
        self.expected, self.rel, self.abs, self.nan_ok = expected, rel, abs_, nan_ok

    def __eq__(self, actual):
        try:
            if self.nan_ok and math.isnan(self.expected) and math.isnan(actual):
                return True
        except TypeError:
            pass
        if actual == self.expected:
            return True
        rel = 1e-6 if self.rel is None else self.rel
        tolerance = max(rel * abs(self.expected), 1e-12 if self.abs is None else self.abs)
        try:
            return abs(actual - self.expected) <= tolerance
        except TypeError:
            return False

    def __repr__(self):
        return "approx(%r)" % (self.expected,)


def approx(expected, rel=None, abs=None, nan_ok=False):
    if isinstance(expected, dict):
        return {k: ApproxScalar(v, rel, abs, nan_ok) for k, v in expected.items()}
    if isinstance(expected, (list, tuple)):
        return type(expected)(ApproxScalar(v, rel, abs, nan_ok) for v in expected)
    if hasattr(expected, "__array__") and getattr(expected, "ndim", 0) > 0:
        import numpy

        return _ApproxArray(numpy.asarray(expected), rel, abs, nan_ok)
    return ApproxScalar(expected, rel, abs, nan_ok)


class _ApproxArray:
    def __init__(self, expected, rel, abs_, nan_ok):
        self.expected, self.rel, self.abs, self.nan_ok = expected, rel, abs_, nan_ok

    def __eq__(self, actual):
        import numpy

        return bool(numpy.allclose(actual, self.expected, rtol=1e-6 if self.rel is None
                                   else self.rel, atol=1e-12 if self.abs is None else self.abs,
                                   equal_nan=self.nan_ok))


class Mark:
    def __init__(self, name, args, kwargs):
        self.name, self.args, self.kwargs = name, args, kwargs


class MarkDecorator:
    def __init__(self, name, args=(), kwargs=None):
        self.mark = Mark(name, args, kwargs or {})
        self.name = name

    @property
    def args(self):
        return self.mark.args

    @property
    def kwargs(self):
        return self.mark.kwargs

    def __call__(self, *args, **kwargs):
        if len(args) == 1 and not kwargs and (inspect.isfunction(args[0]) or inspect.isclass(args[0])):
            target = args[0]
            marks = list(getattr(target, "pytestmark", []))
            target.pytestmark = marks + [self.mark]
            return target
        return MarkDecorator(self.name, self.mark.args + args, {**self.mark.kwargs, **kwargs})

    def with_args(self, *args, **kwargs):
        return MarkDecorator(self.name, self.mark.args + args, {**self.mark.kwargs, **kwargs})


class MarkGenerator:
    def __getattr__(self, name):
        if name.startswith("__"):
            raise AttributeError(name)
        return MarkDecorator(name)


mark = MarkGenerator()


class ParameterSet:
    def __init__(self, values, marks, id):
        self.values, self.id = values, id
        self.marks = [m.mark if isinstance(m, MarkDecorator) else m
                      for m in (marks if isinstance(marks, (list, tuple)) else [marks])]


def param(*values, marks=(), id=None):
    return ParameterSet(values, marks, id)


class FixtureDef:
    def __init__(self, func, params, ids, autouse, name):
        self.func, self.params, self.ids, self.autouse = func, params, ids, autouse
        self.name = name or func.__name__


def fixture(fixture_function=None, *, scope="function", params=None, autouse=False, ids=None,
            name=None):
    def wrap(func):
        func._fixture = FixtureDef(func, None if params is None else list(params), ids,
                                   autouse, name)
        return func

    if fixture_function is not None:
        return wrap(fixture_function)
    return wrap


yield_fixture = fixture


class FixtureRequest:
    def __init__(self, node_name, module, cls, values):
        self.node = types.SimpleNamespace(name=node_name, add_marker=lambda m: None,
                                          get_closest_marker=lambda n: None)
        self.module, self.cls, self._values = module, cls, values
        self.param = None
        self.function = None
        self.config = types.SimpleNamespace(getoption=lambda *a, **k: None)
        self.applymarker = lambda m: None

    def getfixturevalue(self, name):
        if name in self._values:
            return self._values[name]
        raise LookupError("fixture %r is not available here" % name)


class MonkeyPatch:
    def __init__(self):
        self._undo = []

    @classmethod
    def context(cls):
        return _Undoing(cls())

    def setattr(self, target, name, value=None, raising=True):
        if isinstance(target, str):
            module, _, attr = target.rpartition(".")
            target, value, name = importlib.import_module(module), name, attr
        old = getattr(target, name, _missing)
        self._undo.append(lambda: delattr(target, name) if old is _missing
                          else setattr(target, name, old))
        setattr(target, name, value)

    def delattr(self, target, name, raising=True):
        old = getattr(target, name, _missing)
        if old is _missing:
            if raising:
                raise AttributeError(name)
            return
        self._undo.append(lambda: setattr(target, name, old))
        delattr(target, name)

    def setitem(self, d, key, value):
        old = d.get(key, _missing)
        self._undo.append(lambda: d.pop(key, None) if old is _missing else d.__setitem__(key, old))
        d[key] = value

    def delitem(self, d, key, raising=True):
        if key not in d:
            if raising:
                raise KeyError(key)
            return
        old = d[key]
        self._undo.append(lambda: d.__setitem__(key, old))
        del d[key]

    def setenv(self, name, value, prepend=None):
        self.setitem(os.environ, name, str(value))

    def delenv(self, name, raising=True):
        self.delitem(os.environ, name, raising)

    def syspath_prepend(self, path):
        old = list(sys.path)
        self._undo.append(lambda: sys.path.__setitem__(slice(None), old))
        sys.path.insert(0, str(path))

    def chdir(self, path):
        old = os.getcwd()
        self._undo.append(lambda: os.chdir(old))
        os.chdir(path)

    def undo(self):
        while self._undo:
            self._undo.pop()()


_missing = object()


class _Undoing:
    def __init__(self, patch):
        self.patch = patch

    def __enter__(self):
        return self.patch

    def __exit__(self, *exc):
        self.patch.undo()
        return False


class _Anything:
    """A stand-in for an optional package: every attribute, call and decoration works."""

    def __init__(self, name="stub"):
        self.__name__ = name
        self.__path__ = []

    def __getattr__(self, name):
        if name.startswith("__") and name.endswith("__"):
            raise AttributeError(name)
        return _Anything(self.__name__ + "." + name)

    def __call__(self, *args, **kwargs):
        if len(args) == 1 and callable(args[0]) and not kwargs:
            return args[0]
        return _Anything(self.__name__ + "()")

    def __iter__(self):
        return iter(())

    def __or__(self, other):
        return self

    __ror__ = __and__ = __rand__ = __add__ = __radd__ = __or__

    def __mro_entries__(self, bases):
        return (object,)


def _hypothesis_given(*args, **kwargs):
    def wrap(func):
        def skipped(*a, **k):
            raise Skipped("hypothesis is not available")

        skipped.__name__ = func.__name__
        skipped.pytestmark = getattr(func, "pytestmark", [])
        return skipped

    return wrap


class _StubFinder:
    """Serves `hypothesis` and its submodules as stand-ins."""

    def find_spec(self, name, path=None, target=None):
        if name == "hypothesis" or name.startswith("hypothesis."):
            import importlib.machinery

            return importlib.machinery.ModuleSpec(name, self)
        return None

    def create_module(self, spec):
        module = _Anything(spec.name)
        if spec.name == "hypothesis":
            module.given = _hypothesis_given
        return module

    def exec_module(self, module):
        pass


def _install():
    module = types.ModuleType("pytest")
    for name in ("skip", "xfail", "fail", "importorskip", "raises", "warns", "deprecated_call",
                 "approx", "mark", "param", "fixture", "yield_fixture", "MonkeyPatch",
                 "FixtureRequest", "ExceptionInfo"):
        setattr(module, name, globals()[name])
    module.skip.Exception = Skipped
    module.fail.Exception = Failed
    module.xfail.Exception = XFailed
    module.PytestUnraisableExceptionWarning = type("PytestUnraisableExceptionWarning",
                                                   (Warning,), {})
    module.TempPathFactory = object
    module.Config = object
    module.Parser = object
    module.Item = object
    module.Session = object
    # Hooks and other plugin interfaces of conftest files do nothing here.
    module.__getattr__ = lambda name: _Anything("pytest." + name)
    sys.modules["pytest"] = module
    sys.meta_path.insert(0, _StubFinder())


def _conftests(site, path):
    """The dotted names of the conftest modules above `path`, outermost first."""
    parts = path.split("/")[:-1]
    names = []
    for i in range(1, len(parts) + 1):
        if os.path.exists(os.path.join(site, *parts[:i], "conftest.py")):
            names.append(".".join(parts[:i] + ["conftest"]))
    return names


def _fixtures_of(namespace, bind=None):
    out = {}
    for key, value in list(namespace.items()):
        f = getattr(value, "_fixture", None)
        if isinstance(f, FixtureDef):
            if bind is not None:
                f = FixtureDef(getattr(bind, value.__name__), f.params, f.ids, f.autouse, f.name)
            out[f.name] = f
            # A fixture assigned to a second name answers to it too.
            if key != value.__name__:
                out[key] = f
    return out


def _marks(*owners):
    out = []
    for owner in owners:
        marks = getattr(owner, "pytestmark", [])
        out.extend(marks if isinstance(marks, list) else [marks])
    return [m.mark if isinstance(m, MarkDecorator) else m for m in out]


def _idval(value, argname, index):
    if isinstance(value, str):
        return value.encode("unicode_escape").decode("ascii") or argname + str(index)
    if value is None or isinstance(value, (bool, int, float, complex)):
        return str(value)
    if inspect.isclass(value) or inspect.isfunction(value):
        return getattr(value, "__name__", argname + str(index))
    return argname + str(index)


def _param_sets(m):
    """The (values, marks, id) cases of one parametrize mark."""
    names = m.args[0]
    names = [n.strip() for n in names.split(",") if n.strip()] if isinstance(names, str) else list(names)
    argvalues = m.args[1] if len(m.args) > 1 else m.kwargs.get("argvalues", [])
    ids = m.kwargs.get("ids")
    cases = []
    for i, v in enumerate(argvalues):
        marks, given = [], None
        if isinstance(v, ParameterSet):
            values, marks, given = v.values, v.marks, v.id
        elif len(names) == 1:
            values = (v,)
        else:
            values = tuple(v)
        if given is None and ids is not None:
            given = ids(v) if callable(ids) else (ids[i] if i < len(ids) else None)
            given = None if given is None else str(given)
        if given is None:
            given = "-".join(_idval(x, n, i) for x, n in zip(values, names))
        cases.append((dict(zip(names, values)), marks, given))
    return names, cases, m.kwargs.get("indirect", False)


class Case:
    def __init__(self, tid, func, cls, params, indirect, marks):
        self.tid, self.func, self.cls = tid, func, cls
        self.params, self.indirect, self.marks = params, indirect, marks


def _expand(tid, func, cls, marks, fixtures):
    """The cases of one test function: each parametrize mark and parametrized fixture."""
    cases = [({}, {}, [], [])]
    for m in reversed([m for m in marks if m.name == "parametrize"]):
        names, sets, indirect = _param_sets(m)
        ind = set(names) if indirect is True else set(indirect or ())
        grown = []
        for params, ind_params, extra, ids in cases:
            for values, set_marks, given in sets:
                p, q = dict(params), dict(ind_params)
                for k, v in values.items():
                    (q if k in ind else p)[k] = v
                grown.append((p, q, extra + set_marks, ids + [given]))
        cases = grown
    needed = _closure(func, cls, fixtures, set(cases[0][0]) if cases else set())
    for name in needed:
        f = fixtures.get(name)
        if f is None or f.params is None or (cases and name in cases[0][1]):
            continue
        grown = []
        for params, ind_params, extra, ids in cases:
            for i, v in enumerate(f.params):
                values, set_marks, given = v, [], None
                if isinstance(v, ParameterSet):
                    values, set_marks, given = v.values[0], v.marks, v.id
                if given is None and f.ids is not None:
                    given = str(f.ids(values) if callable(f.ids) else f.ids[i])
                q = dict(ind_params)
                q[name] = values
                grown.append((params, q, extra + set_marks,
                              ids + [given or _idval(values, name, i)]))
        cases = grown
    out = []
    seen = {}
    for params, ind_params, extra, ids in cases:
        full = tid + ("[" + "-".join(ids) + "]" if ids else "")
        n = seen.get(full, 0)
        seen[full] = n + 1
        if n:
            full = full[:-1] + str(n) + "]"
        out.append(Case(full, func, cls, params, ind_params, marks + extra))
    return out


builtin_fixtures = ("request", "monkeypatch", "tmp_path", "tmpdir", "capsys", "recwarn",
                    "tmp_path_factory", "doctest_namespace", "pytestconfig")


def _args(func):
    try:
        names = list(inspect.signature(func).parameters)
    except (TypeError, ValueError):
        return []
    return [n for n in names if n != "self"]


def _closure(func, cls, fixtures, direct):
    order, todo = [], [n for n in _args(func) if n not in direct]
    todo += [n for n, f in fixtures.items() if f.autouse]
    seen = set()
    limit = 10_000
    while todo and limit:
        limit -= 1
        name = todo.pop(0)
        if name in seen or name in direct:
            continue
        seen.add(name)
        order.append(name)
        f = fixtures.get(name)
        if f is not None:
            todo += _args(f.func)
    return order


class _Capsys:
    def __init__(self):
        import io

        self._out, self._err = io.StringIO(), io.StringIO()
        self._saved = sys.stdout, sys.stderr
        sys.stdout, sys.stderr = self._out, self._err

    def readouterr(self):
        out, err = self._out.getvalue(), self._err.getvalue()
        self._out.seek(0)
        self._out.truncate()
        self._err.seek(0)
        self._err.truncate()
        return types.SimpleNamespace(out=out, err=err)

    def close(self):
        sys.stdout, sys.stderr = self._saved


class _Run:
    """The fixture values and teardowns of one case."""

    def __init__(self, case, module, instance, fixtures):
        self.case, self.module, self.instance, self.fixtures = case, module, instance, fixtures
        self.values = dict(case.params)
        self.finalizers = []

    def builtin(self, name):
        import pathlib
        import tempfile

        if name == "request":
            r = FixtureRequest(self.case.tid, self.module, self.case.cls, self.values)
            r.function = self.case.func
            r.instance = self.instance
            r.addfinalizer = self.finalizers.append
            return r
        if name == "monkeypatch":
            m = MonkeyPatch()
            self.finalizers.append(m.undo)
            return m
        if name in ("tmp_path", "tmpdir"):
            return pathlib.Path(tempfile.mkdtemp())
        if name == "tmp_path_factory":
            return types.SimpleNamespace(mktemp=lambda n, numbered=True:
                                         pathlib.Path(tempfile.mkdtemp(prefix=n)))
        if name == "doctest_namespace":
            return {}
        if name == "pytestconfig":
            return types.SimpleNamespace(getoption=lambda *a, **k: None,
                                         getini=lambda *a, **k: None)
        if name == "capsys":
            c = _Capsys()
            self.finalizers.append(c.close)
            return c
        w = WarningsChecker(None, None)
        w.__enter__()
        self.finalizers.append(lambda: w.__exit__(None, None, None))
        return w

    def value(self, name, depth=0):
        if name in self.values:
            return self.values[name]
        if depth > 64:
            raise RecursionError("fixture %r nests too deep" % name)
        f = self.fixtures.get(name)
        if f is None:
            if name not in builtin_fixtures:
                raise LookupError("fixture %r not found" % name)
            v = self.builtin(name)
        else:
            kwargs = {}
            for arg in _args(f.func):
                if arg == "request":
                    r = self.builtin("request")
                    r.param = self.case.indirect.get(name)
                    kwargs[arg] = r
                else:
                    kwargs[arg] = self.value(arg, depth + 1)
            v = f.func(**kwargs)
            if inspect.isgenerator(v):
                gen = v
                v = next(gen)
                self.finalizers.append(lambda: next(gen, None))
        self.values[name] = v
        return v

    def teardown(self):
        while self.finalizers:
            try:
                self.finalizers.pop()()
            except BaseException:
                pass


def _ring():
    raise TestFuelExceeded("the test ran past %d units of fuel" % test_fuel)


def _say(kind, tid, err=None):
    if _native is not None and hasattr(_native, "fuel_alarm"):
        _native.fuel_alarm(0, None)
    why = ""
    if err is not None:
        try:
            why = "\t%s: %s" % (type(err).__name__, err)
        except BaseException:
            why = "\t%s" % type(err).__name__
    why = why.replace("\n", " ").replace("\x1e", " ")
    if len(why) > 320:
        why = why[:100] + " ... " + why[-200:]
    sys.__stdout__.write("\n\x1e%s %s%s\n" % (kind, tid, why))
    sys.__stdout__.flush()


def _skip_reason(case, module):
    for m in case.marks:
        if m.name == "skip":
            return m.kwargs.get("reason", m.args[0] if m.args else "skip")
        if m.name == "skipif":
            cond = m.args[0] if m.args else m.kwargs.get("condition", True)
            if isinstance(cond, str):
                cond = eval(cond, vars(module))
            if cond:
                return m.kwargs.get("reason", "skipif")
    return None


def _xfail(case, module):
    for m in case.marks:
        if m.name == "xfail":
            cond = m.args[0] if m.args else m.kwargs.get("condition", True)
            if isinstance(cond, str):
                cond = eval(cond, vars(module))
            if cond:
                return m
    return None


def _unittest_skip():
    import unittest

    return unittest.SkipTest


def _run_case(case, module, fixtures):
    reason = _skip_reason(case, module)
    if reason is not None:
        return _say("SKIP", case.tid)
    xmark = _xfail(case, module)
    if xmark is not None and not xmark.kwargs.get("run", True):
        return _say("XFAIL", case.tid)
    instance = case.cls() if case.cls is not None else None
    func = getattr(instance, case.func.__name__) if instance is not None else case.func
    scope = dict(fixtures)
    if instance is not None:
        scope.update(_fixtures_of(vars(type(instance)), bind=instance))
    run = _Run(case, module, instance, scope)
    if _native is not None and hasattr(_native, "fuel_alarm"):
        _native.fuel_alarm(test_fuel, _ring, 5_000_000)
    outcome, err = "PASS", None
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            if instance is not None and hasattr(instance, "setup_method"):
                instance.setup_method(func)
            kwargs = {}
            for name in _closure(case.func, case.cls, scope, set(case.params)):
                v = run.value(name)
                if name in _args(case.func):
                    kwargs[name] = v
            for name in _args(case.func):
                if name in case.params:
                    kwargs[name] = case.params[name]
            func(**kwargs)
            if instance is not None and hasattr(instance, "teardown_method"):
                instance.teardown_method(func)
    except (Skipped, _unittest_skip()):
        outcome = "SKIP"
    except XFailed:
        outcome = "XFAIL"
    except (Exception, Failed, TestFuelExceeded) as e:
        outcome, err = ("ERROR" if isinstance(e, LookupError) and "fixture" in str(e) else
                        "FAIL"), e
    finally:
        run.teardown()
    if xmark is not None:
        expected = xmark.kwargs.get("raises")
        if outcome == "FAIL" and (expected is None or isinstance(err, expected)):
            outcome, err = "XFAIL", None
        elif outcome == "PASS":
            outcome = "FAIL" if xmark.kwargs.get("strict") else "XPASS"
    _say(outcome, case.tid, err)


def _collect(path, module):
    tests = []
    base = path
    for name, value in list(vars(module).items()):
        if name.startswith("test") and inspect.isfunction(value) and not hasattr(value, "_fixture"):
            tests.append((base + "::" + name, value, None, _marks(module, value)))
        elif name.startswith("Test") and inspect.isclass(value) and "__init__" not in vars(value):
            for attr in dir(value):
                fn = getattr(value, attr, None)
                if attr.startswith("test") and inspect.isfunction(fn):
                    tests.append((base + "::" + name + "::" + attr, fn, value,
                                  _marks(module, value, fn)))
    return tests


def run_module(site, path, base_fixtures):
    dotted = path[:-3].replace("/", ".")
    fixtures = dict(base_fixtures)
    try:
        for name in _conftests(site, path):
            fixtures.update(_fixtures_of(vars(importlib.import_module(name))))
        module = importlib.import_module(dotted)
    except Skipped:
        return _say("SKIP", path + "::<module>")
    except BaseException as e:
        return _say("ERROR", path + "::<module>", e)
    fixtures.update(_fixtures_of(vars(module)))
    for tid, func, cls, marks in _collect(path, module):
        try:
            cases = _expand(tid, func, cls, marks, fixtures)
        except BaseException as e:
            _say("ERROR", tid, e)
            continue
        for case in cases:
            _run_case(case, module, fixtures)


def _gaps():
    # Zembed has no ctypes FFI, and pandas.errors imports ctypes only for WinError.
    try:
        import ctypes
    except ImportError:
        stub = types.ModuleType("ctypes")
        stub.WinError = lambda code=None: OSError(code)
        sys.modules["ctypes"] = stub
    # Zembed's ChainMap lacks __class_getitem__, which pandas' scope module subscripts.
    import collections
    if "__class_getitem__" not in vars(collections.ChainMap):
        collections.ChainMap.__class_getitem__ = classmethod(types.GenericAlias)


def main(argv):
    global contextlib, importlib, inspect, math, re
    site = argv[1]
    sys.path.insert(0, site)
    _gaps()
    import numpy
    if any(path.startswith("pandas/") for path in argv[2:]):
        import pandas
    # Zembed's unittest is one module, and numpy.testing imports SkipTest from unittest.case.
    import unittest
    if not hasattr(unittest, "__path__"):
        sys.modules.setdefault("unittest.case", unittest)
    import contextlib
    import importlib
    import inspect
    import math
    import re
    _install()
    for path in argv[2:]:
        run_module(site, path, {})


if __name__ == "__main__":
    main(sys.argv)
