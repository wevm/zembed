# Capsules: C pointers with names, contexts and destructors that pass through Python code.
import gc
import _capi_test as t

c = t.capsule(0)
print(type(c).__name__, type(t.CAPSULE).__name__)
print(repr(c).startswith('<capsule object "_capi_test.value" at 0x'))
print(t.capsule_read(c))
print(t.capsule_read(t.capsule(1)))
print(t.capsule_rename(c))
for bad in (c, 42, t.CAPSULE):
    try:
        t.capsule_read(bad)
    except ValueError as e:
        print("ValueError", e)
print(t.capsule_import())
held = [t.capsule(i) for i in range(50)]
t.hold(held[3])
print(t.capsule_read(t.held()))
del held, c
gc.collect()
print(t.freed())
t.release()
gc.collect()
print(t.freed())
