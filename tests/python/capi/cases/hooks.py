# The C runtime's host hooks: a callback of fewer parameters, files, stdout and the clock.
import os
import _capi_test as t

print(t.noargs_one())
print(t.file_round_trip("capi-hooks.txt"))
with open("capi-hooks.txt") as f:
    print(repr(f.read()))
print(os.path.getsize("capi-hooks.txt"))
os.remove("capi-hooks.txt")
print("before C", flush=True)
t.c_print("héllo")
print("after C")
print(t.c_clock())
