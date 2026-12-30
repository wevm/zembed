import _native, sys
print(_native.library_names())
print(sys.builtin_module_names)
print([n for n in ("hashlib", "json", "enum", "_socket", "nope") if _native.is_library(n)])
