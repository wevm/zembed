"""The machine's side of `importlib`, as CPython's `_imp` module.

Library modules built into the machine count as built-in modules, so `importlib`'s
`BuiltinImporter` loads them. There are no frozen modules and no extension modules.
"""
import _native
import sys

check_hash_based_pycs = "default"
pyc_magic_number_token = 168627794
_lock_depth = 0


def lock_held():
    return _lock_depth > 0


def acquire_lock():
    global _lock_depth
    _lock_depth += 1


def release_lock():
    global _lock_depth
    if _lock_depth == 0:
        raise RuntimeError("not holding the import lock")
    _lock_depth -= 1


def is_builtin(name):
    if name in ("sys", "builtins", "_imp", "_native"):
        return -1
    return 1 if _native.is_library(name) else 0


def create_builtin(spec):
    name = spec.name
    if name in sys.modules:
        return sys.modules[name]
    if name == "_imp":
        return sys.modules[__name__]
    code = _native.library_code(name)
    if code is None:
        raise ImportError("no built-in module named " + name, name=name)
    module = type(sys)(name)
    module.__spec__ = spec
    sys.modules[name] = module
    try:
        exec(code, module.__dict__)
    except BaseException:
        sys.modules.pop(name, None)
        raise
    return module


def exec_builtin(mod):
    return 0


def is_frozen(name):
    return False


def is_frozen_package(name):
    raise ImportError("No such frozen object named %r" % (name,), name=name)


def find_frozen(name, *, withdata=False):
    return None


def get_frozen_object(name, data=None):
    raise ImportError("No such frozen object named %r" % (name,), name=name)


def init_frozen(name):
    return None


def _frozen_module_names():
    return ()


def _override_frozen_modules_for_tests(override):
    return None


def _override_multi_interp_extensions_check(override):
    return -1


def _fix_co_filename(code, path):
    return None


def _set_lazy_attributes(module, attrs):
    return None


def extension_suffixes():
    return []


def create_dynamic(spec, file=None):
    raise ImportError("extension modules are not supported", name=spec.name)


def exec_dynamic(mod):
    return 0


def source_hash(key, source):
    raise NotImplementedError("hash-based .pyc files are not supported")
