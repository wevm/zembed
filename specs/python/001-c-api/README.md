# PY-001. C API

**The Python core implements CPython 3.13's C API, so a consumer can link C extensions such as numpy into its own build of the core while the interpreter keeps its moving heap, fuel, limits and purity.**

## Motivation

Agents import numpy and pandas early. Both are C extensions written against CPython's C API, and neither runs without it. The interpreter cannot meet that API as CPython does, for four reasons.

- C holds `PyObject*` in its own statics, arrays and buffers. No collector can see or rewrite them, but Zembed's collector moves every cell of the arena.
- A native that allocates must change no state before its last allocation, because the instruction reruns after a collection. C code cannot follow that rule.
- The engine allocates nothing after init and reaches the host only through its callbacks. C code calls `malloc`, `fopen` and `time`.
- A run pauses between fuel slices and returns to the host. A C frame cannot pause, on Wasm or natively.

Zembed ships the bridge. Consumers ship the extensions and link them with `-Dpy-ext=DIR`. A build without that option contains none of this chapter's code.

## Design

### Two heaps

```text
 guest arena (moves)                  C heap (never moves)
+-------------------------+          +------------------------------+
| list cell  @0x4f10      |<-------+ | mirror  hdr{handle=3}        |
| int  cell  @0x5a08      |        | |   ob_refcnt=2 ob_type=&List  |
| C instance @0x6c40      |        | |   ob_item -> [m1, m2]        |
|   cptr=0x00a0 ----------+------+ | +------------------------------+
+-------------------------+      | |
 handle table (a root)           | | +------------------------------+
  [3] = ref 0x4f10 ---------------+ +-| ndarray hdr{handle=0}        |
  a collection rewrites entries     | |   ob_refcnt=1 data shape ... |
                                      +------------------------------+
```

The host supplies a second buffer at open, the C heap, beside the arena. A bounded allocator serves `malloc`, `PyMem_*` and every C-side object from it. Its size is a limit. Exhaustion returns NULL to C, which raises `MemoryError`.

A guest object that crosses into C gets a mirror: a struct with CPython 3.13's layout, behind a hidden 16-byte header. The header holds an index into the handle table. Each entry of the table is a `Value` that the collector treats as a root and rewrites when it moves the cell. C never holds an arena offset.

The mirror table maps a guest cell's identity (`Header.id`, which survives moves) to its mirror, so one guest object has one `PyObject*` while its mirror lives. A mirror lives while its C reference count is above zero. When the count reaches zero, the mirror and its handle are freed at once, as CPython frees an object. Mirrors of classes and modules never die.

Immutable values copy their state into the mirror: `str` as a compact string of its kind, `bytes`, `int` as 30-bit digits, `float` and `complex`, and `tuple` with mirrors of its items. `list` mirrors keep an item array that the bridge synchronizes at each crossing and on each `PyList_*` write. `dict` mirrors expose only `ma_used`.

A dict mirror holds a reference to each mirror that C stores in it with `PyDict_SetItem` or `PyDict_SetDefaultRef`. C may then keep a pointer the dict lends after its own reference ends, as numpy's caches do. The held mirrors live until the dict mirror dies.

An object that C creates, such as an ndarray, lives in the C heap. Its guest twin is an instance that holds the C pointer as a C-heap offset and owns one C reference. When the collector frees the twin, its finalizer drops that reference.

### Cycles

A list mirror holds references to its items' mirrors, and each mirror's handle roots its guest object. A list that holds itself keeps its own mirror alive once C has seen it, and so does any cycle through mirrors and C objects. Reference counts never free such a cycle.

```text
 guest arena                     C heap
+--------------+   handle    +---------------------+
| list  @0x4f10|<------------| mirror  ob_refcnt=1 |<-+
|  [0] -> self |             |   ob_item[0] -------+--+
+--------------+             +---------------------+
 C dropped its reference: the count of 1 is the list's own item
```

A full collection runs a cycle pass around its mark, as CPython's collector subtracts the references its containers hold. The pass tracks every mirror of a guest cell, every C instance and every container C builds. It subtracts each reference a tracked object holds on another: list, tuple and dict mirror items, `tp_traverse`, and a twin's reference to its instance. An object with a count left has a reference from outside and is reached.

The handle of an unreached mirror roots nothing during the mark. A mirror becomes reached when its guest cell is marked, an instance when its twin is marked, and any object when a reached object references it. A reached mirror roots its guest cell again, so reachability passes between the heaps until nothing changes.

The rest is garbage. Each garbage mirror loses its handle before the sweep, so its guest object dies in the same collection. After the cells move, the pass holds each garbage object, clears its references (`tp_clear` for an instance), and drops the holds, which frees them.

A twin's instance dies only through the twin's finalizer. When nothing else reaches an instance, the pass queues its twin's finalizer and keeps the instance for this collection, so a cycle through a twin frees over two collections. The pass takes two arrays of one pointer per tracked object from the C heap, and a collection that finds no room skips it.

A reached instance marks its twin, so the twin lives while C or a reached object holds the instance, and the object keeps its identity. A collection without the pass marks the twin of each instance whose count exceeds one.

A twin in the finalizer queue counts as dead. Its weak references clear in that collection, and the next crossing of its instance makes a new twin.

### Types

The 51 static builtin types (`PyLong_Type` and the others) are data symbols of the bridge, bound one to one to the guest's builtin classes or to classes of the bridge's helpers. `PyCapsule_Type` is a C type of the bridge instead, so the death of a capsule's twin runs its destructor.

Every guest class that C sees gets a type struct with the right `tp_flags`, since macros such as `PyLong_Check` read them. Its slots forward to the guest's special methods.

C reads some objects' fields without a call, so their mirrors carry them. A builtin function's mirror has `m_ml`, and a descriptor's mirror has `d_type` and its definition (`d_method`, `d_getset` or `d_member`). Each points at the definition the extension registered. The names, self and module stay NULL.

A C type, from `PyType_Ready` or `PyType_FromSpec`, becomes a guest class. Its `tp_methods`, `tp_members`, `tp_getset` and slots become guest attributes that call the C function through one trampoline. On Wasm, the trampoline reads each function's parameter count from the arity table, so a callback declared with fewer parameters does not trap. A C metatype in `ob_type` becomes the class's metaclass, and a type without one takes its base's. A C subclass of `float` or `complex` boxes the value its struct holds, and `PyFloat_Type.tp_new` builds that struct.

### Calls into C

An instruction that calls a C function runs it exactly once, even when the instruction reruns.

```text
CALL c_func(args)
  1. convert args to mirrors (may need a collection: rerun, nothing called yet)
  2. call C once; C may call back into Python (nested run) or collect in place
  3. store the result as a pending C pointer, keyed by frame id and pc
  4. convert the result to a guest value (may need a collection: rerun)
  5. on rerun, step 1 finds the pending result and skips to step 4
```

Inside C, an allocation in the arena that finds it full collects in place. That is safe because C holds only handles and mirrors. Any collection or nested run inside a C call makes the calling instruction rerun after C returns, so no Zig frame reads an offset that moved.

### The C runtime's hooks

C extensions call libc, and the C runtime under them reaches the host only through the hooks of `src/python/capi/rt/zembed_rt.h`. The bridge serves them from the machine's own host, so C sees what the guest's Python sees.

- **Files.** Descriptors 0 to 2 are the guest's stdin, stdout and stderr. An open names a path on the machine's `Files` host, under the view's grants, joined to the working directory. Each read and write goes to the host at once.
- **Clock.** Clock 0 reads the host's wall clock and clock 1 its monotonic clock, as the guest's `time` reads them.
- **Abort.** The bridge runs each call into C under a guard, a `setjmp` in `c/guard.c`. `abort`, `exit` and a failed C++ throw unwind C to the innermost guard with `longjmp`, and the call raises `SystemError`. The C frames past the guard never resume. The extension may hold half-built state, and the references those frames held leak.
- **Memory before a call.** C++ global constructors run as the module loads, and destructors run at exit, outside any call. Their `malloc` takes a 1 MiB process heap behind a spin lock. A block of a machine's C heap that C frees outside a call leaks.

### Imports

An extension that the build links imports through `importlib` once it loads. The import adds the name to `sys.builtin_module_names`, so the builtin importer finds it. `PyCapsule_Import("datetime.datetime_CAPI")` returns a struct that the bridge builds from the guest's `datetime` classes.

### Python inside C

C calls back into Python through `PyObject_Call` and its relatives. The bridge runs the callee in a nested run of the interpreter loop that stops when the callee's frame returns. A nested run never pauses, never switches threads and never waits for the host, and it charges fuel as usual. A thread switch that Python inside C asks for waits until the instruction that called C commits its result, since another thread would spend fuel and the rerun would call C again. A nested run that exhausts the fuel raises a fuel exception that C propagates as an error, and the outer instruction ends the run with a fuel stop. A tool call inside a nested run raises `RuntimeError`.

### Fuel, limits and cancellation

Every API call charges one unit of fuel and checks for cancellation. A loop that makes no API call charges through `Zembed_Charge(n)`, which Zembed's patches call every 4,096 elements in numpy's sorts and ufunc loops. An unpatched loop runs unmetered between API calls.

### Snapshots

A cell refuses to snapshot once any C extension has loaded. The C heap holds absolute pointers into itself and into the binary's static data, so it has no relocatable form.

### Threads

A cell runs on one thread. The GIL functions do nothing, and `PyGILState_Check` returns 1.

## Laws and invariants

The prefix `X` names this chapter's laws. X1 to X3 are state invariants of the heaps, X3 after each full collection, X4 and X5 are transition rules of calls, and X6 and X7 are bounds.

- **X1. A guest object stays alive while C holds a reference to its mirror.** Inv `Alive`. Mutation `spec:unrooted`, `code:unrooted`. Test `sim:capi`, `blood:pyext/pyext_tests#an object that C holds keeps its identity over collections that move it`, `blood:pyext/run_tests#a collection that C does not drive keeps the guest object of an instance that C holds`.
- **X2. Every live mirror's handle names its guest object's current cell, after any collection.** Inv `Current`. Mutation `spec:stale`, `code:stale_roots`. Test `sim:capi`, `blood:pyext/pyext_tests#an object that C holds keeps its identity over collections that move it`.
- **X3. No mirror outlives its last reference from outside a garbage cycle.** Inv `NoIdleMirror`. Mutation `spec:leak`, `spec:cycle`, `code:leak`, `code:cycle`. Test `sim:capi`, `blood:pyext/laws_tests#X1 to X7 hold for drawn scripts under drawn schedules`.
- **X4. An instruction calls its C function at most once, however often it reruns.** Inv `ExactlyOnce`. Mutation `spec:recall`, `spec:switch`, `code:recall`, `code:switch_rerun`. Test `sim:capi`, `blood:pyext/run_tests#C runs once when its result needs a collection`, `blood:pyext/run_tests#C runs once when a thread switch is due inside it`.
- **X5. A run never pauses, switches threads or waits for the host while a C frame is on its stack.** Inv `NoPauseInC`. Mutation `spec:pause`, `code:nested_runs_on`. Test `sim:capi`, `blood:pyext/run_tests#the fuel ends a run inside Python that C calls, past any except`.
- **X6. No cell takes a snapshot after a C extension loads.** Inv `NoSnapshotLoaded`. Mutation `spec:snap`, `code:snapshot_loaded`. Test `sim:capi`, `blood:pyext/run_tests#a machine that loaded an extension writes no image`.
- **X7. The C heap never holds more bytes than its buffer.** Inv `Bounded`. Mutation `spec:overrun`, `code:overrun`. Test `sim:capi`, `blood:pyext/run_tests#a full C heap refuses the next block and keeps the blocks before it`.

## Alternatives

- **Pin guest cells that cross into C.** A pinned cell would let C hold an arena pointer directly. The compacting collector would then need a free-list path around pinned cells, and a long-lived ndarray base would fragment the arena forever. Mirrors cost a copy per crossing instead.
- **HPy handles everywhere.** HPy gives C opaque handles and fits a moving collector exactly. numpy and pandas do not build against HPy, so it would not run the extensions agents use.
- **Rerun the C call after a collection.** This would match the other natives. C has side effects, such as filling an array or printing, so a second call is wrong.
- **Run C on its own stack and pause it.** A pausable C stack needs stack switching. Wasm lacks it in the targets Zembed supports, and native coroutines would break the engine's purity.

## Verification

- `Capi.tla` model-checks X1 to X7 with two objects, three collections and a C heap that holds two mirrors, which may reference each other. Each law has a mutation config that TLC must reject by its invariant.
- `tests/sim/capi.zig` runs the test extension under drawn fuel slices, forced collections, allocation failures, a full C heap and preemption slices, and checks each law as a property. Its scripts build garbage cycles through lists and C nodes, and let other threads run inside C.
- `zig build test:zig:capi` runs the test extension's cases through the Zig SDK. `test:zig:capi-core` runs them through a native core library's C ABI, and `test:ts:capi` through a wasm core and the TypeScript SDK. Each compares the output with CPython 3.15's.
- The conformance corpus is CPython's `Lib/test/test_capi`, run against CPython's `_testcapi` built into a test-only core, with an expected-failures ratchet.
- Nightly builds pinned numpy and pandas sources into a core and scores part of their test suites.

## References

- The bridge: `src/python/capi/`. The C runtime: `src/python/capi/rt/`.
- [PY-000 · Python interpreter](../000-overview/README.md).

### Prior art

- [CPython 3.13 C API](https://docs.python.org/3.13/c-api/index.html) defines the functions, macros and layouts the bridge implements.
- [Nanocode's python-capi](https://github.com/nanocodexyz/nanocode/tree/5bfbc0e87ba0d6c3ff497194c800f8f28afd32bd/crates/core/python-capi) bridges the same API to RustPython with mirrors and a C heap, which this design adapts to a moving collector.
- [PyPy's cpyext](https://doc.pypy.org/en/latest/discussion/rawrefcount.html) pairs a moving collector with C objects through raw reference counts, the model for the handle table.
- [HPy](https://hpyproject.org/) shows the handle discipline a moving collector needs, which the mirrors apply inside the bridge.
