# Cycles through mirrors and C objects, which a collection frees once C drops them, and
# cycles that C or the program still holds, which stay.
import gc
import weakref
import _capi_test as t


class Probe:
    pass


def collect():
    for _ in range(3):
        gc.collect()


# A list that holds itself, which C held and dropped.
probe = Probe()
loop = [probe, "x" * 100]
loop.append(loop)
t.hold(loop)
t.release()
ref = weakref.ref(probe)
del probe, loop
collect()
print("list freed", ref() is None)

# A tuple and a list that hold each other.
probe = Probe()
pair = [probe]
box = (pair, 1.5)
pair.append(box)
print(t.describe(box)[:7])
ref = weakref.ref(probe)
del probe, pair, box
collect()
print("pair freed", ref() is None)

# Two C nodes that hold each other and a list that holds one of them.
probe = Probe()
a = t.Node()
b = t.Node(a)
a.value = [b, probe]
ref = weakref.ref(probe)
del a, b, probe
collect()
print("nodes freed", ref() is None)

# A node that holds itself.
probe = Probe()
node = t.Node()
node.value = (node, probe)
ref = weakref.ref(probe)
del node, probe
collect()
print("node freed", ref() is None)

# A cycle C still holds, and one the program holds after C dropped it.
held = [Probe()]
held.append(held)
t.hold(held)
kept = [Probe(), t.Node()]
kept[1].value = kept
kept.append(kept)
del held
collect()
print("held", t.held()[1] is t.held(), type(t.held()[0]).__name__)
print("kept", kept[2] is kept, kept[1].value is kept, type(kept[0]).__name__)
t.release()
ref = weakref.ref(kept[0])
del kept
collect()
print("kept freed", ref() is None)

# Instances a C type keeps in its freelist have a count of zero, so a full collection never
# frees one again, as CPython's collector never sees an untracked object.
total = t.Pooled(1).value + t.Pooled(2).value
collect()
pooled = [t.Pooled(v) for v in (10, 20, 30, 40)]
print("pooled", total, [p.value for p in pooled], len({id(p) for p in pooled}))

# A collection inside a C call finds a twin unreachable while C still holds its instance,
# and the call returns that instance before the twin's finalizer runs. The instance keeps
# its state after the finalizer, as the object CPython returns does.
holder = t.Node(t.Counter(count=5, step=2))


def grab(node):
    collect()
    return node.value


counter = t.call_with(grab, holder)
collect()
counter.incr(times=3)
print("returned", counter.count, counter.step, counter is holder.value)
del counter
collect()
print("held", holder.value.count)

# An instance that C still holds keeps its twin through every collection, so the object
# keeps its identity, as CPython's one object does.
first = id(holder.value)
collect()
print("same twin", id(holder.value) == first)
fresh = t.Node(t.Counter(count=3))
first = id(fresh.value)
junk = [str(i) * 3 for i in range(200000)]
print("young twin", id(fresh.value) == first, len(junk))

# A weak reference to an instance dies with it, before the next collection, so C never
# reads a twin whose finalizer released its instance.
node = t.Node(5)
ref = weakref.ref(node)
collect()
del node
gc.collect()
print("weak", ref() is None)
