"""The machine's side of `importlib`, as CPython's `_imp` module.

Library modules built into the machine count as built-in modules, so `importlib`'s
`BuiltinImporter` loads them. There are no frozen modules and no extension modules.

`marshal` signs code under a key drawn per run, so a `.pyc` from another run cannot load. The
magic number's low half comes from the host's entropy too, so `importlib` rejects such a file
by its magic number and compiles the source instead. Without entropy it stays CPython's 3666.
"""
import _native
import sys

check_hash_based_pycs = "default"
pyc_magic_number_token = 0x0A0D0000 | int.from_bytes(_native.urandom(2) or b"\x52\x0e", "little")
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
    if name in ("sys", "builtins", "_imp"):
        return -1
    return 1 if _native.is_library(name) else 0


def create_builtin(spec):
    name = spec.name
    if not isinstance(name, str):
        raise TypeError("name must be string, not %s" % type(name).__name__)
    if not name:
        raise ValueError("name must not be empty")
    if name in sys.modules:
        return sys.modules[name]
    if name == "_imp":
        return sys.modules[__name__]
    code = _native.library_code(name)
    if code is None:
        raise ModuleNotFoundError("%s module not found" % name, name=name)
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
    # Data that a caller supplies stands for the frozen module's marshalled code.
    if data is None:
        raise ImportError("No such frozen object named %r" % (name,), name=name)
    import marshal
    try:
        return marshal.loads(data)
    except (EOFError, ValueError, TypeError):
        raise ImportError("Frozen object named %r is invalid" % (name,), name=name) from None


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
    # The hash is SHA-256 under the key, where CPython uses SipHash-1-3. Both return 8 bytes.
    # The natives hash it without an import, as CPython's C function does, so it works while a
    # program blocks imports. 3 names SHA-256 (`Algo` in `nat_hash.zig`).
    state = _native.hash_new(3)
    _native.hash_update(state, key.to_bytes(8, "little") + bytes(source))
    return _native.hash_digest(state, 0)[:8]
