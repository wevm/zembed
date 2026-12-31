# Changelog

## 0.46.2

### Fixes

- Refused a dash among the options of complete and compgen.
- Refused and, or and xor in awk with fewer than two arguments.
- Kept a restored cell's root node on the cell its owner holds.

## 0.46.1

### Fixes

- Hashed a source in _imp without importing _sha2.

## 0.46.0

### Features

- Indexed Maps and sorted natively in a growing Wasm heap.

### Fixes

- Charged an instruction the same bytes on every path and heap.
- Took the digits of %e from the shortest form.
- Printed each digit of a float in printf, awk and seq.
- Refused mv -l, cut -O and cut -C.
- Took an empty word in wait, xargs, fd, bind and diff.
- Took an empty name in declare -p and hash.
- Refused a locale file whose offsets lie outside it.
- Compiled a tree with any position and refused one without its lists.
- Charged natives for the text and items they pass over.
- Charged calls on huge ints for their size.
- Wrote zeros past the last decimal of a float.
- Ordered the marks of a long run in linear time in normalize.
- Stepped through text past ASCII once in a slice.
- Refused to swap bytes that are no whole number of items.
- Read the input of rg once with -B and -U.
- Bound a set of tr and looked its characters up in a map.
- Wrapped the index after the largest one of an array.
- Refused a redirection of a descriptor past the table.
- Ordered a NaN below every number in sort -g.
- Took a context longer than the files in diff.
- Took a range of any length in sed.
- Took the longest length in a substring.
- Bound the numbers of wait, pushd, shift and caller.
- Reported an empty operand of cat.
- Found no command, variable or tool with an empty name.
- Inspected a command with an empty name.
- Refused a time in touch that a file cannot hold.
- Failed a host call inside awk, sed or fd in a live run.
- Freed the arguments of a call once when its body has no room.
- Gave the shell its input back when a last pipeline command ends early.

### Breaking changes

- Raised the spec version to 11.

  ```diff
   // Finish saved checkpoints before upgrading. This release refuses older ones.
  -Runtime.specVersion // 10 in 0.45.0
  +Runtime.specVersion // 11
  ```

## 0.45.0

### Fixes

- Read long digits of int in linear time or charge for them.
- Repeated an empty bytes without a loop.
- Raised 0, 1 and -1 to a power without a loop.
- Ordered a NaN below every number in jq.
- Refused git work tree commands in a bare repository.
- Reported a git commit or stash without parents.
- Showed a line with two multiline matches once in rg.
- Parked a tool that the command hash finds.
- Counted the arguments of a property's methods.
- Refused GitHub replies that are no commit, page or tree.
- Mapped the realm of a shared object from its own file.

### Breaking changes

- Raised the spec version to 10.

  ```diff
   // Finish saved checkpoints before upgrading. This release refuses older ones.
  -Runtime.specVersion // 8 in 0.44.7, 9 in 0.44.8
  +Runtime.specVersion // 10
  ```

## 0.44.8

### Fixes

- Raised the spec version to 9.
- Checked the arguments of every _native function.
- Made the generator when eval runs a generator's code.
- Refused an int subclass where bytes are due.
- Read a cell without values at the heap's end.
- Reported async without for as a syntax error.
- Found each member of a set after it grows.
- Bound the nesting of native comparisons and hashes.
- Refused a _getframe depth that is no integer.
- Checked the type of what a guest assigns to a function.
- Refused jq dates out of range.
- Counted past 128 bits in seq.
- Refused a diff width of 0.
- Carried months past 1,200 and refused dates out of range.
- Encoded LZMA1 without literal context bits.
- Checked the slice an object names in a jq path.
- Took a huge gensub count and a NaN in awk.

## 0.44.7

### Fixes

- Kept awk's last record in memory until END has read it.
- Bound every match of an LZMA stream by its dictionary.

## 0.44.6

### Fixes

- Read the mode that mkfifo takes.

## 0.44.5

### Fixes

- Restored a named pipe from a store or a checkpoint.

## 0.44.4

### Fixes

- Dropped kept stats when a mount path follows another link.
- Kept the prototype of an array element traced in place.

## 0.44.3

### Fixes

- Skipped regular expressions whole inside patterns.
- Divided after a postfix update, a private name and a property name.
- Counted the exception under a catch block's hoisted functions.
- Read a symbol or bigint `Error.stackTraceLimit` as no number.
- Matched a repetition beside a group repeated zero times.
- Stopped the `for` head scan at an unmatched closing bracket.

## 0.44.2

### Features

- Added a reference Hand adapter for git checkouts.

## 0.44.1

### Features

- Added `history` to GitHub mounts.

  ```ts
  const repo = github({ owner: 'wevm', repo: 'viem', history: 50 })
  await using runtime = await Runtime.create({
    cwd: '/repo',
    tools: [fs({ mounts: { '/repo': repo } }), sh()],
  })
  await runtime.sh.exec('git log --oneline -5')
  ```

## 0.44.0

### Breaking changes

- Added `hostCommands` to `sh.inspect`.

  ```ts
  const report = await runtime.sh.inspect('grep -r TODO src | wc -l', {
    hostCommands: ['grep'],
  })
  report.commands.map((command) => command.kind) // ['unknown', 'utility']
  ```

  ```diff
   // Rust: fill the new field of `Inspect`.
  -Inspect { exec: true }
  +Inspect { exec: true, ..Inspect::default() }
   // C: pass options as JSON.
  -zembed_runtime_sh_inspect(view, source, 1, &out);
  +zembed_runtime_sh_inspect(view, source, options, &out); // {"exec":true}
  ```

## 0.43.0

### Features

- Added `hostCommands` to `sh.spawn`.

  ```ts
  using script = runtime.sh.spawn('grep -r TODO src | wc -l', {
    hostCommands: ['grep'],
  })
  ```

### Breaking changes

- Shared tools and network across JavaScript, Python and the shell.

  ```ts
  await runtime.sh.exec('market.price tea > total.txt')
  await runtime.py.exec(`
  total = int(open("total.txt").read()) + tools.market.price("milk")
  open("total.txt", "w").write(str(total))
  `)
  ```

  ```diff
   // Finish saved checkpoints before upgrading. This release refuses older ones.
   // A tool the shell calls under `spawn`, as in `market.price tea`.
   tool({
     name: 'market',
     actions: {
  -    price: ({ argv }) => ({ status: 0, stdout: `${prices[argv[1]]}\n` }),
  +    price: (item) => prices[item],
     },
   })
  ```

## 0.42.0

### Breaking changes

- Renamed Sandbox to Runtime.

  ```diff
   // TypeScript
  -import { Sandbox } from 'zembed'
  +import { Runtime } from 'zembed'

  -await using sandbox = await Sandbox.create({ tools })
  +await using runtime = await Runtime.create({ tools })
  -if (error instanceof Sandbox.HostError) console.log(error.code)
  +if (error instanceof Runtime.HostError) console.log(error.code)

   // An action's second argument.
  -run: (input, { sandbox }) => sandbox.js.exec(source)
  +run: (input, { runtime }) => runtime.js.exec(source)
  ```

  ```diff
   // Zig
  -var sandbox = try sdk.Sandbox.create(gpa, io, .{});
  +var runtime = try sdk.Runtime.create(gpa, io, .{});

   // An action's `sdk.Invocation`.
  -var result = try call.sandbox.js.exec(source, .{});
  +var result = try call.runtime.js.exec(source, .{});
  ```

  ```diff
   // Rust
  -use zembed::{Sandbox, sandbox};
  +use zembed::{Runtime, runtime};

  -let sandbox = Sandbox::create(sandbox::Create::default())?;
  +let runtime = Runtime::create(runtime::Create::default())?;

   // An action's `Invocation`.
  -invocation.sandbox.js.exec(source).await?;
  +invocation.runtime.js.exec(source).await?;
  ```

  ```diff
   // Swift
  -let sandbox = try await Sandbox.create()
  +let runtime = try await Runtime.create()

   // An action's `Invocation`.
  -try await invocation.sandbox.js.exec(source)
  +try await invocation.runtime.js.exec(source)
  ```

  ```diff
   // C
  -zembed_sandbox *owner;
  -zembed_sandbox_create(options, &host, &owner);
  +zembed_runtime *owner;
  +zembed_runtime_create(options, &host, &owner);
  ```

## 0.41.22

- Raised the native cell budget to 2,520,000 bytes.

## 0.41.21

### Features

- Added guest search over the view's custom tool actions.

## 0.41.20

### Fixes

- Waited for promises in a tool call's input.

## 0.41.19

- Removed the shipped planned items from the sidebar.
- Listed only Zembed's benchmark wins on the site.

## 0.41.18

### Features

- Reused a tree walk's lstat when cp copies each file.
- Hid the backend below a directory the overlay makes.

## 0.41.17

- Failed the file bench when a small call crosses as JSON or a read copies twice.

## 0.41.16

- Zipped the xcframework reproducibly and reused it on resume.

## 0.41.15

- Updated the shell tables after lazy fixture reads.
- Let just-bash read through OverlayFs on Bun.

## 0.41.14

### Features

- Read a redirected volume file straight into its input.
- Inlined the step and expansion kinds again in native builds.

## 0.41.13

### Features

- Read, write, stat, list and seeded files through binary C ABI calls.

## 0.41.12

### Fixes

- Restored every stored overlay before any publishes its claim.

## 0.41.11

- Updated the python tables after small dicts, the global neighbor and set reads.

## 0.41.10

### Features

- Kept each step and expansion kind out of line in the Wasm core.
- Drew the machine identity on its first use.

## 0.41.9

### Features

- Bound sum's builtins to locals before its loop.
- Inlined the set field reads in the per-key set functions.
- Let a global site whose cache entry is taken use its neighbor.
- Kept dicts of up to five keys without an index table.
- Slid each run of adjacent live cells with one memmove.

## 0.41.8

- Updated the JavaScript tables for the collector and record changes.

## 0.41.7

### Features

- Wrote a record's table directly and its label digits unchecked.

## 0.41.6

### Fixes

- Let a host callback's call reach the core and refused as busy.

## 0.41.5

### Features

- Skipped runtime checks in the collector's mark and relocate paths.
- Inlined the allocation path and wrote record labels in place.

## 0.41.4

### Features

- Mounted the shell fixture through a read-only backend.
- Handed a shell run's output to its result without a copy.
- Read volume files in chunks and walked directories by their listed kinds.
- Served a backend tree without whole-file stats, rereads or full scans.

## 0.41.3

- Updated the python tables after the interpreter's cache, sort and case work.

## 0.41.2

### Features

- Traced an array's rows as marking reaches them.
- Grew fourfold only after two collections that keep most of the heap.
- Started an inline property table at byte 32 of its object.
- Picked a global site's entry by the top bits of its hash.

## 0.41.1

### Features

- Looked up global sites in one way with independent products.

## 0.41.0

### Breaking changes

- Read spawn, restore and snapshot errors from the contract's table.

  ```diff
   // Rust: spawn, restore and snapshot read the contract's errors table.
  -Err(Error::Open)        // spawn below the heap floor
  +Err(Error::Limit)
  -Err(Error::Restore)     // restore into a heap too small for the snapshot
  +Err(Error::Limit)
  -Err(Error::Snapshot)    // snapshot of a finished cell
  +Err(Error::NotPaused)
  -Err(Error::Snapshot)    // snapshot past 8 MiB
  +Err(Error::Limit)
  ```

## 0.40.3

### Features

- Mapped upper and lowered case of latin-1 text sixteen bytes at a time.

## 0.40.2

### Features

- Sorted str and tuple keys through order-preserving prefixes.
- Restored the embedded startup image without hashing it.

## 0.40.1

### Features

- Grew an array inside the record loop.
- Marked into a bitmap and slid live runs in one pass.

## 0.40.0

### Breaking changes

- Named every status's error from one table in the contract.

  ```diff
   // TypeScript: each sandbox call raises Sandbox.HostError, each cell call Errors.HostError.
  -Sandbox.HostError 'already-exists'  (an exclusive file operation found an entry)
  +Sandbox.HostError 'exists'
  -Errors.HostError 'invalid-snapshot'
  +Errors.HostError 'restore'
  -Errors.HostError 'invalid-image'    (create, Image.validate)
  +Sandbox.HostError 'invalid-image'   (a cell call reads 'restore')
  -Errors.HostError 'invalid-locale'
  +Sandbox.HostError 'invalid-locale'
  -Errors.HostError 'invalid-policy'
  +Sandbox.HostError 'unsupported'     (a cell call reads Errors.HostError 'invalid-json')
  -Errors.HostError 'invalid-limit'
  +Sandbox.HostError 'limit'           (a cell call reads Errors.HostError 'limit')
  -Errors.HostError 'out-of-memory'
  +Sandbox.HostError 'limit'           (a cell call reads Errors.HostError 'limit')
  -TypeError 'Invalid memoryBytes.'    (Image.build)
  +Sandbox.HostError 'limit'           (a fraction reads 'unsupported')
  -Sandbox.HostError 'unsupported'     (a limited or canceled status)
  +Sandbox.HostError 'limit', Errors.HostError 'canceled'
  -Sandbox.HostError 'denied' | 'limit' | 'unsupported' | 'storage' | 'corrupt'  (cell calls)
  +Errors.HostError  'denied' | 'limit' | 'unsupported' | 'storage' | 'corrupt'
  -Errors.Code 'unsupported-language'  (never raised)
  ```

  ```diff
   // Swift: HostError holds the names of both columns.
  -HostError.failed, .other
  +HostError.unsupported
  -HostError.limited, .outOfMemory, .invalidLimit
  +HostError.limit
  -HostError.capabilityDenied
  +HostError.denied
  -HostError.invalidSnapshot
  +HostError.restore
  -HostError.invalidPolicy
  +HostError.unsupported               (a cell call: .invalidJson)
  -HostError.invalidJson               (a sandbox call)
  +HostError.unsupported
  -HostError.invalidImage              (a cell call, such as restore)
  +HostError.restore
  ```

## 0.39.1

### Features

- Sorted natively with a run merge sort and compared checked tuple keys directly.
- Mapped ascii case sixteen bytes at a time and filtered short searches by two bytes.
- Spread site caches over their slots and added quick paths for common instructions.

## 0.39.0

### Features

- Canceled an exec run in the core with zembed_job_cancel.

### Fixes

- Kept Image.build's memoryBytes and every bit of a seed.

### Breaking changes

- Lent a session to one turn and refused reentrant calls in the core.

  ```diff
   drop(turn) // a paused or waiting turn
  -assert_eq!(session.spawn(""), Err(Error::SessionUnavailable));
  +assert_eq!(session.spawn(""), Err(Error::Closed));
  ```

  ```diff
   // A second Swift turn while one waits or runs.
  -} catch HostError.sessionUnavailable {
  +} catch HostError.busy {
  ```

- Refused unknown sandbox options and out-of-range values in the core.

  ```diff
  -await sandbox.fs.utimes('a', Number.NaN, 0) // threw unsupported
  +await sandbox.fs.utimes('a', Number.NaN, 0) // throws invalid-range, as Rust does
  ```

- Refused a cell's unknown option and out-of-range limit in the core.

  ```diff
  -} catch HostError.limit {
  +} catch HostError.invalidLimit {
     // A cell's spawn, restore or session refused its limits.
   }
  ```

- Left cell limits, storage and the image heap to the core.

  ```diff
  -let limits = Limits { memory_bytes: 32 << 20, ..Limits::default() };
  +let limits = Limits { memory_bytes: Some(32 << 20), ..Limits::default() };
  -SpawnOptions { storage_bytes: 64, ..Default::default() }
  +SpawnOptions { storage_bytes: Some(64), ..Default::default() }
  -image::BuildOptions { scripts, memory_bytes: 8 << 20 }
  +image::BuildOptions { scripts, memory_bytes: Some(8 << 20) }
  ```

## 0.38.13

### Fixes

- Created no context while _thread loads.
- Let a module take any ModuleType class back.
- Handed a released lock to its waiter and collected before a deadlock.
- Kept one current context for each thread.
- Rejected an async frame's promise after a collection its jobs need.

## 0.38.12

### Fixes

- Restored the file bridge's speed in the TypeScript and Rust SDKs.

## 0.38.11

- Rewrote the benchmarks as one section per tool.
- Added Python and filed system comparisons and repaired the file drivers.

## 0.38.10

- Labeled the why diagram's return edge output.

## 0.38.9

- Labeled the manual's diagrams by role instead of example values.

## 0.38.8

- Shortened the manual to one idea per page and drew each flow.
- Rendered the manual's mermaid fences with Ondine at build time.

## 0.38.7

### Fixes

- Hid C API helper frames and named C types by tp_name in errors.
- Keyed an extension's init before the bridge starts.
- Kept a held C instance's twin and cleared a queued twin's weak references.
- Gave a C instance a new twin when its old one awaits finalization.

## 0.38.6

### Fixes

- Added a ctypes stand-in with the simple C types and sizeof.
- Shipped CPython's unittest package in place of the one-module stand-in.
- Subscripted ChainMap, deque and other library classes to generic aliases.
- Consulted a ModuleType subclass's __getattr__ for missing attributes.
- Packed into and unpacked from any exported buffer in struct.
- Released a stored C result with the bridge current.
- Added the frame that PyTraceBack_Here receives to the traceback.
- Made a class's instances with its solid base's tp_new.
- Kept C types with mapping slots alone out of sequence iteration.
- Passed a tuple key to set and context variable methods whole.
- Collected for C heap growth between instructions.
- Left instances in a C type's freelist out of the cycle pass.
- Collected when the C heap grows through objects that twins keep.
- Read C types' protocol slots and built C subclasses of str.
- Released C results that no rerun can commit.
- Checked red zones around C heap blocks and laid classes on their C base.

## 0.38.5

### Features

- Scored numpy's and pandas' own tests in Nightly.
- Imported pandas through the C API bridge.
- Exported C buffers and linked numpy.random through the bridge.

### Fixes

- Copied datetime slots through the datetime class's own descriptors.
- Found dict and set keys with a Python hash by their hash.
- Freed garbage cycles through C API mirrors and C objects.
- Waited for a C call's rerun before a thread switch.

## 0.38.4

### Features

- Imported numpy through the C API bridge.
- Wired the C API bridge into cores built with -Dpy-ext.

## 0.38.3

### Fixes

- Shipped tools/pyimage.zig in the zig package.

## 0.38.2

### Features

- Simulated and fuzz the C API bridge and completed numpy's API.
- Bridged the CPython C API to the Python core.
- Added the C runtime and -Dpy-ext for C extensions.
- Added CPython 3.13 headers for C extensions.
- Ran python3 scripts, stdin and modules from the shell.
- Shipped CPython 3.15's pure-Python standard library in the core.

## 0.38.1

### Fixes

- Fixed the regressions Nightly found after the round two merge.

## 0.38.0

### Features

- Merged round two parity lane a.

- Merged round two parity lane c.

- Merged round two parity lane b.

- Added _queue's SimpleQueue and _uuid as CPython builds them without libuuid.

- Called unicodedata natively and cut the costs test_unicodedata and statistics hit.

- Derived XID_Start and XID_Continue for isidentifier and unicodedata.

- Indexed unicodedata names and passed characters straight to its natives.

- Passed each backend change its operation ID.

  ```ts
  const backend: Files.Backend = {
    // ...read, list and stat...
    write(path, data, { operationId }) {
      if (receipts.has(`${operationId} ${path}`)) return
      receipts.add(`${operationId} ${path}`)
      files.set(path, data)
    },
  }
  ```

- Added mmap over the machine's files and memory.

- Shared one budget across nested js, sh and py.

  ```ts
  const result = await sandbox.js.exec(
    `
    const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
    const lint = await tools.sh.exec('echo clean')
    text(build + ' ' + lint.stdout)
  `,
    { limits: { fuel: 2_000_000 } },
  )
  console.log(result.output) // [{ type: 'text', text: 'Limit clean\n' }]
  ```

- Added _hashlib with HMAC, PBKDF2 and scrypt over the builtin hashes.

- Showed and compared a synchronous call that waits in every SDK.

  ```ts
  const cell = sandbox.js.spawn(`text(tools.ledger.approve('coffee') ? 'paid' : 'declined')`)
  cell.resolve({ id: cell.state.pending[0]!.id, value: true })
  ```

- Paused a cell at a synchronous host call that waits.

- Formatted %a, %r and floats natively and cut unicodedata's call cost.

- Merged parity lane b.

- Merged parity lane a.

- Merged parity lane c.

- Merged the asyncio parity lane.

- Merged the argparse, pickle and functools parity lane.

- Read and wrote BytesIO through natives without its lock.

- Added the record types of _remote_debugging.

- Added select.epoll over the sandbox's descriptors.

- Added base32, base85 and Ascii85 to binascii.

- Compiled except* to split exception groups among its clauses.

- Found number constants in the constant map instead of scanning.

- Spliced bytearray slices natively and shortened BytesIO and struct paths.

- Added _interpreters and _interpqueues for a sandbox with one interpreter.

- Served _asyncio from asyncio's python code and chain thrown exceptions.

- Served DateTimeFormat from the native formatter.

- Served the built-in locales in native sandboxes without files.

- Coded the compressed realm image in a ReleaseSafe jsencode step.

- Served NumberFormat, PluralRules and Locale from the native formatter.

- Added a native formatter for numbers, plurals and locales.

### Fixes

- Repaired four behaviors the round two merge broke.
- Repaired the round two lane merges.
- Reported a fuel stop in the binding of the image's host.
- Let an out-of-memory error stay live in the heap's reserve.
- Reported a fuel stop that lands between a call's two records.
- Warned for a collected coroutine that never started and deleted function defaults.
- Bound method descriptors through __get__ and named posix path parameters path.
- Checked object.__new__, set subclass comparisons and called errors as CPython does.
- Stopped an entered script between slices of its pass.
- Named circular imports and shadowed modules in import errors.
- Refused a trailing slash in open on a path that names no directory.
- Repeated bytearray in place and parse bytes from __index__ items and hex.
- Charged an entered script's reply to the call tree.
- Read a proxy's __class__ in isinstance and bound special descriptors.
- Split from the right and checked arity in str and bytes methods.
- Named failed lookups for suggestions and normalized identifiers to NFKC.
- Raised TypeError from operator.index for a type without __index__.
- Let class annotation scopes read the class and reported syntax error offsets.
- Checked _socket's arguments and descriptors as CPython does.
- Looked up attributes named by a str subclass that hashes as str.
- Coded raw LZMA1, the legacy format and delta and BCJ chains in _lzma.
- Appended text to a file whose bytes do not decode.
- Passed descriptors and IPv6 ancillary data through sendmsg and recvmsg.
- Added pep 810 lazy imports, the recursion limit and cpython's target messages.
- Fired the real interval timer in waits and bound a stream's buffer.
- Ordered a set subclass's instance against a set by its keys.
- Matched class patterns, decode PEP 263 sources and gave classes CPython's dicts.
- Accepted a socket's descriptor in posix inheritance and blocking calls.
- Checked match patterns and lowered type aliases as CPython compiles them.
- Followed CPython's class protocol where enum relies on it.
- Kept _operator._compare_digest unbound on a class.
- Mangled private names in the symbol table.
- Joined non-daemon threads and ran atexit callbacks at exit.
- Read unlinked descriptors through their entries after the merge onto batch1.
- Passed str subclass keywords and gave functools.partial the C type's rules.
- Chained a thrown exception only to its generators' handled one.
- Stripped the common indentation of docstrings at compile time.
- Translated a text file's newline on write and checked open's newline.
- Checked a text file's chunk size and kept its newlines after close.
- Qualified a class declared global by its own name.
- Kept a bytes file name and extended on truncate.
- Read and wrote bzip2 streams.
- Added pread, pwrite and descriptor flags and checked posix arguments.
- Gave the standard streams newlines and let StringIO unpickle.
- Resolved posix paths against directory descriptors.
- Added the zipimport hook and kept codecs and marshalled past blocked imports.
- Cached bytecode under a per-run magic number and kept putenv off environ.
- Read and wrote xz streams and code base85.
- Modeled links, modes, owners and the umask on the host's files.
- Gave file objects a descriptor and kept unlinked descriptors.
- Ran a waited child after other threads write its stdin.
- Gave bytearray subclasses a dict and intern names as CPython does.
- Pickled sequence iterators, private methods and frozendict as CPython does.
- Read descriptor ranges, install zipimport and ran a directory or zip.
- Refused UDP datagrams past the IP payload limit with EMSGSIZE.
- Set a nested interpreter's sys.flags from its options and environment.
- Served _functools from functools and hid annotations of builtin types.
- Started each pyregr marker on its own line.
- Blocked select and polled on the thread scheduler until a descriptor is ready.
- Kept posix.environ as the startup snapshot and set file modes.
- Gave each pyregr run its own output directory.
- Served the native Collator in child realms and offered emoji and eor.
- Aligned host buffers and runtime images to the heap's 16 bytes.
- Reran a float and big int comparison after a collection.
- Copied a runtime image at the heap's alignment.
- Ended a MemoryError that cannot unwind and stamped pyregr's writes.
- Expected English for unsupplied locales and index the locale refusal safely.

### Breaking changes

- Served Intl.Collator and localeCompare from the native formatter.

- Served English and host-supplied locale files in every sandbox.

  ```ts
  const de = await Fs.readFile(new URL(import.meta.resolve('zembed/intl/de.zint')))
  await using sandbox = await Sandbox.create({
    tools: [javascript({ lib: ['esnext.intl'], locales: { de } })],
  })
  ```

  ```diff
   // Rust: a stale snapshot carries the core's refusal.
  -Err(Error::StaleSnapshot) => {}
  +Err(Error::StaleSnapshot(refusal)) => println!("{}", refusal.as_str()),
   // Swift: the case carries the same text, empty for causes other than locales.
  -} catch HostError.staleSnapshot {
  +} catch HostError.staleSnapshot(let refusal) {
  ```

## 0.37.5

### Fixes

- Kept natives rerun-safe and finalized past a full queue.
- Rejected a guest's nested script past its bound with Limit.
- Failed a git push to a URL remote as git without transports does.

## 0.37.4

### Fixes

- Built the sim check's realm image with its engine sum and skipped proofs without Lean.

## 0.37.3

### Fixes

- Red-anchor the drop_last and stuck_queue promise mutations.

## 0.37.2

- Checked tail's streaming window in the shell-bounds parity case.
- Ran the shell sim, takeover and mounts mutations nightly.

## 0.37.1

### Features

- Streamed tail through a pipeline's pipe.

### Fixes

- Ended the run when a pipeline stage meets its memory bound.

## 0.37.0

### Features

- Kept a recycled cell's rare teardown out of surrender.

- Kept small allocations and compiler scratch in the core.

- Settled a child cell's call out of line.

- Read the core's call list without serde's derive.

- Kept the rare paths of local and quoted out of line.

- Grew the wasm cell heap from a small first size.

  ```ts
  // In wasm, the heap grows on demand up to memoryBytes.
  const result = await sandbox.js.exec(source, { limits: { memoryBytes: 8 << 20 } })
  ```

- Grew a heap on demand through Heap.growth.

- Resolved Promise.all elements with a native element function.

- Compressed deferred image scripts with LZMA.

- Added Promise.all's reactions directly for native promises in an array.

- Copied the pending calls' bytes into events that repeat them.

- Compacted retired call slots when a new call arrives.

- Decoded a report whose events repeat its new calls in one pass.

- Declared the stringify fallback levels only in their own frame.

- Split heap accessors and copied back only written realm pages.

- Applied stored values after setup and read settle-only reports in one pass.

- Reused cells through the C ABI.

### Fixes

- Wrote snapshot fuzz bytes through rawMut.
- Recycled a cell that runs in a caller's block.
- Marked module natives' and test262's heap writes through Mut accessors.
- Retried an instruction that allocates twice on a grown heap.

### Breaking changes

- Formatted English by default and added locales through setup scripts.

  ```diff
  -const sandbox = await Sandbox.create({ tools: [javascript({ lib: ['esnext.intl'] })] })
  +const german = await Fs.readFile('src/lib/intl/locales/de.js', 'utf8')
  +const image = await Image.build({ lib: ['esnext.intl'], scripts: [german] })
  +const sandbox = await Sandbox.create({ tools: [javascript({ image })] })
   // new Intl.NumberFormat('de-DE').format(1234.5) returns '1.234,5' again, not '1,234.5'
  ```

## 0.36.5

### Fixes

- Ran a spawned stage's DEBUG trap once.

## 0.36.4

### Features

- Streamed wc, head and grep through a pipeline's pipe.

## 0.36.3

### Fixes

- Started the parser past a source's byte order mark.

## 0.36.2

### Features

- Parked seq, yes and catted mid-stream on a full or empty pipe.

## 0.36.1

### Features

- Ran a compound pipeline stage as a process that parks on a full pipe.

## 0.36.0

### Breaking changes

- Settled wide batches incrementally and replaced Rust's State.pending vector with Pending.

  ```diff
  -pending: vec![call("crash/1")],
  +pending: vec![call("crash/1")].into(),
  ```

## 0.35.0

### Features

- Returned a nested script's bound through Pass.stop and raised three core budgets.

### Fixes

- Failed a write past the volume's file cap with EFBIG.
- Exported the view's variables to shell and Python runs.

### Breaking changes

- Bound each pipe by the run's memory and failed a run past it with limit.

  ```diff
  -const result = await sandbox.sh.exec('cat big | sort | head -n 1') // a truncated sort
  +const result = await sandbox.sh.exec('cat big | sort | head -n 1') // throws with code 'limit'
  ```

## 0.34.5

- Bound every worker call in the SDK suite.

## 0.34.4

- Removed a stale xcframework before xcodebuild packs a new one.
- Stated the release Swift library's measured build time.

## 0.34.3

- Split the Swift job into tests, parity and iOS parts.
- Packed an xcframework from any subset of the Swift libraries.

## 0.34.2

### Features

- Added the tokenizer behind tokenize and shipped token and tokenize.

## 0.34.1

### Fixes

- Noted a backend request before the host sees it.

## 0.34.0

### Features

- Read a short decimal string in int() without a call.

- Parsed and wrote csv rows natively.

- Read text file lines natively over the file's bytes.

- Committed shell and Python edits to a store.

  ```ts
  const store = memory()
  const tools = [javascript(), sh(), python(), fs()]
  await using sandbox = await Sandbox.create({ store, tools })
  await sandbox.sh.exec('printf 120 > build')
  await using next = await Sandbox.restore({ store, tools })
  await next.fs.readFile('build', 'utf8') // '120'
  ```

- Linked a prebuilt core pinned in cores.sha256.

- Ran the native core on Windows.

- Added csv, warnings and linecache library modules.

- Surfaced py.command in the four SDKs with examples and a guide.

  ```ts
  using report = sandbox.py.spawn('import pandas as pd\nprint(pd.read_csv("sales.csv"))')
  const call = (await report.next())!.pending[0]! // py.command
  report.resolve({ id: call.id, value: { status: 0, stdout: '...' } })
  ```

- Yielded a Python script whose imports the machine lacks as py.command.

- Dropped co_lnotab and took help() texts from CPython 3.15.

- Added sh.inspect to the four SDKs.

  ```ts
  const report = await sandbox.sh.inspect('grep -c ERROR app.log && deploy --env prod')
  console.log(report.commands.map((command) => command.kind), report.runnable)
  // [ 'utility', 'unknown' ] false
  ```

- Inspected a script's commands before it runs.

### Fixes

- Kept code that reaches an object out of a runtime image's frozen region.

- Froze code and strings in runtime images.

- Kept the 2 MiB floor of a nested realm's loan.

- Reported python -c in sh.inspect as spawn and exec run it.

  ```ts
  const report = await sandbox.sh.inspect("python3 -c 'print(6 * 7)'", { exec: true })
  console.log(report.commands[0].kind) // 'unknown'
  ```

- Charged nested realms only for heap above the frozen image.

- Restored the v1 checkpoints under the fuel grant they ran with.

- Kept the inspect sim's argv alive through each run.

### Breaking changes

- Kept backend modes, times and links through the overlay and moved base directories.

  ```diff
  -Stat { kind: Kind::File, size: 3 }
  +Stat { kind: Kind::File, size: 3, ..Stat::default() }
  ```

- Lowered the default fuel to 100 million and kept a 10 billion ceiling.

  ```diff
  -const sandbox = await Sandbox.create({ tools: [sh()] }) // 10 billion fuel
  +const sandbox = await Sandbox.create({ limits: { fuel: 10_000_000_000 }, tools: [sh()] })
  ```

## 0.33.0

### Features

- Checked realm fields from a table and raised the budgets for thaw's checks.
- Entered dunder, hash, getter and generator frames without prelude helpers.
- Kept two keys in each slot pair of the static key cache.
- Inlined list, set and dict comprehensions into their frame.
- Added help() with pydoc text and CPython's builtin docstrings.
- Added weakref, traceback and unittest library modules.
- Added asyncio for the sandbox.
- Added cmath and kept math.hypot finite for subnormal inputs.
- Added a lean unittest stand-in and exited with status 0 on sys.exit(False).
- Added hashlib, random and platform, and read os.urandom from the host.
- Appended to comprehension lists in the loop and fused slices at its exit.
- Counted whitespace words 64 bytes at a time in str.split.
- Fused slices, cache static keys and reused returned frames.
- Stored integers in 64-bit limbs and divided without copies.
- Tried plain glob patterns directly and kept awk's error path out of line.
- Matched star patterns directly and looked each variable up once.
- Wrote captures in place and parse words without atomics.
- Ranked sort's tied runs by their next eight bytes.

### Fixes

- Ran shell and Python without a journal in slices that a close ends.
- Traced a pass line and reported the store line while a setter runs.
- Offered a thrown exception to a yield-from delegate that is not a generator.
- Refused thawed roots of the wrong kind.
- Charged a nested run's start to its parent and bound its heap.
- Charged fuel for big integer work and capped integers at 2^24 bits.
- Refused fetch URLs with a backslash, a space or a control byte.
- Cleared the cached variable entries after every lookup that can grow.
- Passed the recorded run id to the Rust Python checkpoint replay.
- Reported generator loop ends to trace functions and hid prelude frames.
- Matched CPython's exec, eval, round, sys.exit and standard streams.
- Honored overrides of __import__ and __build_class__ in builtins.
- Reported CPython's syntax errors for async, continuations and t-strings.
- Delivered throw through await chains and awaited __aexit__ on return.
- Added readinto, buffer fileno and os.uname, and buffered writes as CPython's C io.
- Matched CPython on bytes, list +=, zero fill, reprs and descriptor deletes.
- Returned CPython's math results for NaN fmod, zero to minus infinity and lgamma.
- Unwound async with, finally values and deep blocks as CPython compiles them.
- Read buffers of arrays and memoryviews in bytes, str and int.
- Shipped the re and json packages as library modules.
- Allowed an empty operation ID on a raw restore's call events.
- Kept a Hand's deletion, resume a stored checkpoint after its apply, keep raw runs unnamed.

### Breaking changes

- Refused another release's checkpoint by format, spec version or fingerprint.

  ```ts
  try {
    sandbox.js.restore({ checkpoint })
  } catch (error) {
    if (error instanceof Errors.IncompatibleError) console.log(error.reason) // 'format'
  }
  ```

- Added the engine fingerprint and bound runtime images to it.

  ```ts
  // Rebuild a stored runtime image with this release before creating sandboxes from it.
  const image = await Image.build({ scripts: ['globalThis.rate = 2'] })
  ```

- Required a replay's run id and refused / in caller run ids.

  ```diff
  -const again = sandbox.js.spawn(source, { answers, deterministic })
  +const again = sandbox.js.spawn(source, { answers, deterministic, id: 'release-1' })
  ```

## 0.32.6

### Features

- Matched plain case patterns directly and cached per-command variables.
- Restored the machine from a startup image instead of running the prelude.
- Called the heap natives first from the min-heap functions.
- Ran enumerate, Counter, tuple sorts and heaps, min, max and dunders natively.
- Printed integer digits without the formatter and recorded the core module size.
- Wrote str method results in one heap cell without scratch buffers.
- Appended repeated string concatenation to a shared buffer.
- Collected young cells in minor collections and promoted after two.
- Swept garbage once per collection and started the heap at 4 MB.
- Kept instance attributes inline under shared class keys.
- Bound cell slots and kept the Wasm build to one dispatch site.
- Called natives directly from call instructions.
- Instantiated plain classes on the quick call path.
- Compiled two- and three-name tuple assignments with a swap.
- Answered method loads from a per-site cache.
- Took defaults and cell variables on the quick call path.
- Bound locals to frame slots and read cells by word in the hot loop.
- Computed immediate arithmetic inline in the hot loop.
- Read cells without heap assertions in the hot loop.
- Decoded fixed-width instruction words with threaded dispatch.

### Fixes

- Stopped the % width sum before it overflows and checked buffer sizes.

## 0.32.5

### Features

- Read constant awk fields in one step and named small numbers without formatting.
- Split and printed awk records without per-record allocations.

## 0.32.4

### Features

- Mapped fixture files in the native shell host.
- Cut the per-command work of the parser and dispatch.

## 0.32.3

### Features

- Ran a guest's tools.sh.exec in automatic runs.

## 0.32.2

### Features

- Took utility buffers from the command's scratch.
- Skipped the parser's word tables and left scan stacks unfilled.
- Set $_ and BASH_COMMAND without the general paths.
- Reused a scalar variable's buffer when the new value fits.
- Skipped plain bytes in the construct scanner.
- Skipped brace expansion for words without a brace.
- Cached compiled arithmetic by expression text.
- Read awk input numbers in one pass with an exact fast path.
- Reused split's array entries and keyed one subscript without a copy.
- Split cut fields in one vector pass and read files in chunks.
- Selected inverted grep matches between vector hits.
- Counted up seq's integers in a decimal buffer.
- Radixed sort lines without keys on ranks computed once.
- Found captures of a straight-line regex without the VM.
- Counted and cut lines with vector scans and listed names from a sorted index.
- Searched whole inputs with SIMD scans and skipped copies of read files.
- Boxed compound command kinds and grew the root list in one buffer.

## 0.32.1

### Features

- Waited on lazy files in a guest's nested python.
- Wrote existing instance attributes through the attribute cache.
- Cached module names and kept the run loop's state in registers.
- Read instance attributes through a per-instruction cache.
- Followed only the probe sequence for keys that compare in Python.
- Took __index__ slice bounds, open /dev/null and descriptors, and add dup2.
- Cached globals, subscript lists in registers and sum natively.
- Ran threads, sockets, tracing, subprocess and XML.
- Ran CPython's regression suite on the interpreter.
- Kept frame state in registers and entered calls inline.

### Fixes

- Compared set keys through a Python __eq__ in every set operator.
- Opened the interpreter's own program and /dev/null without the standard library.
- Grew the heap on each retry of one instruction.

## 0.32.0

### Breaking changes

- Waited on unloaded lazy files in the shell and python.

## 0.31.2

- Skipped the core library build under DOCS_RS.

## 0.31.1

- Separated script replay from call scheduling.

## 0.31.0

### Features

- Compared the shell with just-bash, psh, bash and dash.
- Encoded seeded files with Uint8Array.toBase64 where it exists.
- Boxed saved frames, append in place and matched regexes in one pass.
- Reserved scratch buffers without filling them.
- Replayed shell and python answers in one pass.

### Fixes

- Bound a pipe that a compound command writes at 1 MiB.
- Raised the core module budget and named the runs that crash checks compare.

### Breaking changes

- Named every call with an operation ID and applied a hand's edits against its base.

  ```ts
  const base = await brain.fs.changes('/repo')
  const applied = await brain.fs.apply('/repo', await hand.fs.changes('/repo'), { base })
  // { status: 'committed', paths: ['/NOTES.md'], version: '<commit>' }
  ```

  ```diff
  -await sandbox.fs.apply('/repo', edits)
  +await sandbox.fs.apply('/repo', edits, { base })
  ```

## 0.30.0

### Features

- Made a live worker's binding and claim optional.

### Fixes

- Kept backend answers that land while the sandbox opens.

### Breaking changes

- Made a live mount's binding optional.

  ```diff
  -zembed::backends::live(binding, 1024, worker)
  +zembed::backends::live(1024, worker).binding(binding)
  ```

## 0.29.6

### Features

- Checkpointed manual JavaScript, shell and Python runs.

  ```ts
  const { id } = (await order.next())!.pending[0]!
  const checkpoint = await order.checkpoint()

  using resumed = sandbox.js.restore({ checkpoint, replies: [{ id, value: 7 }] })
  await resumed.next()
  ```

  ```ts
  using order = sandbox.sh.spawn(`
    python -c 'print(48 + int(tools.freight("Lisbon")))'`)

  for await (const state of order) {
    const call = state.pending[0]!
    if (call.type === 'tool' && call.name === 'freight' && call.input === 'Lisbon')
      order.resolve({ id: call.id, value: '7' })
    else order.reject({ id: call.id, message: 'No quote' })
  }
  ```

## 0.29.5

### Features

- Added live mounts with host claims and saved effect replies.

  ```ts
  const session = await sandbox.fs.claim('/notes')
  const reply = await session.execute({ bytes, id: 'note-1', op: 'append', path: '/notes/log' })
  ```

## 0.29.4

### Features

- Rejected tail -r as GNU tail does.
- Allowed a backslash in private volume names.

## 0.29.3

### Features

- Colored fd's results with LS_COLORS or fd's default theme.
- Wrote base64's output to the file -o names.
- Handed a script for another interpreter to the host.
- Printed fd's and ripgrep's own help texts.
- Opened a directory for reading and failed each read of it.
- Printed the help table and help's own long text.
- Warned of a missing locale that a program's assignment names.

## 0.29.2

### Features

- Parsed a $(( that ends in ) ) again as a command substitution.
- Ran <(cmd) beside the shell on a pipe that readers wait on.
- Ran sh -c as a process of its own beside the shell that waits.
- Reported a case as timed out when a stream holder outlives its limit.

## 0.29.1

### Features

- Followed a renamed working directory.
- Exited a forked stage with EX_BADASSIGN when export assigns an element.
- Closed a function substitution only at a reserved closing brace.
- Stripped read's last field as bash's strip_trailing_ifs_whitespace does.
- Served the recording host's /etc/passwd.
- Ended sed's text at a newline after a second backslash.
- Matched a regular expression in expr.
- Wrote a file at its own offset.
- Sent a group signal to every shell a subshell runs in and to later stages.
- Broke a pipe under its writer once head has its part.
- Broke a pipe whose reader ends before its writer writes.
- Broke a pipe whose reader leaves more than 64 KiB unread.
- Ended a forked program with SIGPIPE and read endless devices past a pipe.
- Served /proc/PID/stat and status for the shell's processes.
- Ran a filter that names a file without waiting on its input pipe.
- Left a moved descriptor closed after a builtin.
- Matched a fixed-length substitution pattern at its counted length.
- Joined a backslash-newline after a dollar sign.
- Failed a bad command substitution in a here-document.
- Refused an element of a nameref to an element.
- Reported an extra operand of base64 and base32.
- Listed the computed variables in declare -p.

## 0.29.0

### Breaking changes

- Mounted GitHub repositories and prepared them at an async create.

  ```ts
  await using sandbox = await Sandbox.create({
    tools: [fs({ mounts: { '/repo': github({ owner: 'wevm', repo: 'viem', preload: ['*.md'] }) } })],
  })
  ```

  ```diff
  -let sandbox = try Sandbox.create(Create(tools: [fs()]))
  +let sandbox = try await Sandbox.create(Create(tools: [fs()]))
  ```

## 0.28.0

### Features

- Kept late fs backend answers in the core.
- Reported a read-only mount's version from its backend.
- Mounted fs backends with read-only overlays and changes.
- Stored the edits of read-only fs mounts.
- Kept edits to read-only fs backends in the private tree.
- Awaited fs backends that return promises.
- Routed several fs backends by path with fs({ mounts }).

### Fixes

- Read the image stamp at the contract's heap offset.

### Breaking changes

- Awaited file calls and add AsyncBackend.

  ```diff
  -let text = try sandbox.fs.readFile("notes.txt", encoding: "utf8")
  -let result = try sandbox.sh.exec("wc -l notes.txt")
  -let run = try sandbox.py.exec("print(42)")
  +let text = try await sandbox.fs.readFile("notes.txt", encoding: "utf8")
  +let result = try await sandbox.sh.exec("wc -l notes.txt")
  +let run = try await sandbox.py.exec("print(42)")
  ```

- Awaited file calls and let backends answer later.

  ```diff
  -let text = sandbox.fs.read_file_utf8(b"notes.txt")?;
  -let result = sandbox.sh.exec("wc -l notes.txt")?;
  -let run = sandbox.py.exec("print(42)", &PythonOptions::default())?;
  +let text = sandbox.fs.read_file_utf8(b"notes.txt").await?;
  +let result = sandbox.sh.exec("wc -l notes.txt").await?;
  +let run = sandbox.py.exec("print(42)", &PythonOptions::default()).await?;
  ```

## 0.27.2

### Features

- Added the python() tool on the shared volume in every SDK.

  ```ts
  import { Sandbox } from 'zembed'
  import { python } from 'zembed/tools'

  await using sandbox = await Sandbox.create({ tools: [python()] })
  const result = await sandbox.py.exec('print(sum(n * n for n in range(1, 11)))')
  console.log(result.stdout) // '385\n'
  ```

### Fixes

- Refused a source that is not UTF-8.

## 0.27.1

### Features

- Stated /bin, /usr/bin and their utilities.
- Read slash dates in date and touch -d.
- Named the file in a syntax error of an interactive shell's source.
- Assigned compound operands for a function named as declare.
- Kept the last simple command's line for a failed redirect.
- Removed a subscript's quotes and refused a scalar element.
- Set PIPESTATUS when a blocked wait returns.
- Started a nested shell with underscore from its environment.
- Split a declaration's compound operand by the IFS before it.
- Gave the RETURN trap the status from before return.
- Counted function lines from the definition when interactive.
- Reported /bin and /usr/bin as directories when run.
- Sorted glob matches in en_US collation order.
- Refused an operator in a compound assignment and read on.
- Expanded aliases in the words of a for clause.
- Read no comments inside an extended pattern.
- Stepped over a double dollar inside a command substitution.

## 0.27.0

### Breaking changes

- Moved tool checks, cell state, busy snapshots and ids into the core.

  ```diff
  -let run = cell.result().unwrap(); // later reads returned None
  +let run = cell.result().unwrap(); // every read returns the outcome
  ```

- Reached parity with the Rust and TypeScript SDKs.

  ```diff
  -print(commit.rawValue) // committed
  -precondition(commit == .committed)
  +print(commit) // committed
  +precondition(commit.isCommitted)
  ```

## 0.26.0

### Breaking changes

- Kept JSON key order and JavaScript number text in the Swift and Rust SDKs.

  ```diff
  -case .object(let fields): fields["price"]  // [String: Json]
  +case .object(let fields): fields["price"]  // JsonObject, keys in insertion order
  -RunError::Failed { error, output, logs, stored: Stored::new() }
  +RunError::Failed { error, output, logs, stored: Box::default() }
  ```

## 0.25.14

### Features

- Found the shell itself where PATH names its directory.
- Ignored SIGQUIT in every shell and SIGTERM in a nested one.
- Delivered a group signal to the shell a subshell runs in.
- Ignored SIGTERM and SIGQUIT in an interactive shell.
- Passed a program's path as underscore in its environment.
- Kept a dollar before a quote in a compgen word list.
- Dropped the dollar of a quote in arithmetic text.
- Set HISTFILE and emacs in an interactive shell.
- Kept the command number across blank lines.
- Set login_shell for --login and -l.
- Expanded a declaration operand's subscript a second time.
- Reported a command path component past NAME_MAX.
- Found a special builtin before a function in POSIX mode.
- Dropped a printf %()T result of 128 bytes or more.
- Ran /bin/echo with GNU echo's options.
- Refused a second directory in pushd.
- Ended a substring offset after its conditional colons.
- Refused an element operand in readonly.
- Searched CDPATH for a relative cd operand.
- Kept command substitutions in brace-expanded words.
- Dropped imported prompts in a non-interactive shell.
- Refused a ( right after a complete command.
- Treated a lone [ as no pattern.
- Ended a double-quoted string at its quote inside $[.
- Listed a removed working directory as empty in ls.
- Exited after one command under set -t.
- Ended only the command on a fatal redirection error of a program.
- Refused a function named as a special builtin in POSIX mode.
- Failed pwd -P in a removed working directory.
- Passed declaration words through command in POSIX mode.
- Expanded compgen -W words with command substitutions.
- Matched patterns by bytes outside a UTF-8 locale.
- Gave the ERR trap the line of the failed command.
- Tested and read /dev/fd paths of open descriptors.

## 0.25.13

### Features

- Added a Python interpreter in src/python.

## 0.25.12

### Features

- Published Zembed.xcframework and resolved the Swift package by version.

  ```swift
  .package(url: "https://github.com/wevm/zembed", from: "0.25.1")
  ```

## 0.25.11

### Features

- Opened SQLite stores and settled lost network replies.
- Fenced store takeovers and settled lost network replies from evidence.

### Fixes

- Read the ZFS2 root offset in the store fuzz test.

## 0.25.10

### Features

- Kept the status from before a trap for a bare exit.
- Expanded a subscript read from a string at run time.
- Read $(( and (( closed by ) ) as a nested subshell.
- Refused a function name with an expansion or a quote.
- Reported glibc regcomp errors for a bad =~ repetition.
- Printed rg results as JSON lines with --json.
- Colored diff output with --color=always.
- Decoded a $'...' here-document delimiter.
- Took any word as a coprocess name and checked it when it runs.
- Unset a coprocess's variables when the shell reaps it.
- Gave the top shell pid 1 as its parent.
- Expanded "${u[@]@a}" of an unset name to no word.
- Changed the case of non-ASCII letters in ${x^} ${x,} and ${x~}.
- Refused a negative index past the start in unset.
- Ended a [[ =~ ]] regex at ; & < and > outside a group.
- Refused an unsubscripted element among subscripted ones in an assoc literal.
- Refused an empty subscript in an array assignment.
- Kept the low five bits of any character after \c in $'...'.
- Read a parameter name after backslash-newlines that follow $.
- Refused a hard link from a file to itself in ln.
- Read a meridian after a time as its own word in date -d.
- Refused a nameref with the integer attribute and a value.
- Put a nameref's target in a command's environment.
- Ran a lone ! as a negated null command and inverted once per .
- Read every set -o option in [[ -o ]] and test -o.
- Wrote a host program's stderr before its stdout.
- Wrote through a <> descriptor at the offset its reads reached.
- Split tac's records at a -s separator and before it with -b.
- Read signed decimal types and lined widths in od.
- Ran stream filters over each file operand.
- Refused a constant division by zero when awk compiles.

## 0.25.9

### Fixes

- Gave the unprinted timer in the timers test 60 s.

## 0.25.8

### Features

- Expanded DIRSTACK as the working directory and the directory stack.
- Skipped the current line in fc only when history holds it.
- Assigned an alias operand's compound value as an array.
- Unset @ and * subscripts as bash 5.3 does for each kind of variable.
- Printed NULL for a missing source file in caller without an operand.
- Checked read's names as it assigns them and each -u as it parses it.
- Matched bash's operand checks in suspend, times, enable, shopt and wait.

## 0.25.7

### Features

- Listed a hashed path first in type -P -a.
- Refused local outside a function before reading its options.
- Accepted -- in exit and refused logout outside a login shell.
- Kept a function that readonly -f marks.

## 0.25.6

### Features

- Refused an empty subscript and named the whole string in bad substitutions.
- Appended to an associative element with [k]+= in a compound assignment.
- Joined a backslash-newline between the parentheses of (( )).
- Listed a program's $"..." strings with bash -D.
- Listed emacs as on in bash -o at startup.
- Passed exported functions to a nested shell.
- Gave a subshell one status in PIPESTATUS.
- Read no echo options in POSIX mode with xpg_echo.
- Split on carriage return, vertical tab and formed feed as IFS whitespace.

## 0.25.5

### Features

- Exported only names that set -a assigns whole.
- Joined a backslash-newline inside an operator.
- Unset a function whose name is no variable name.
- Dropped the line after an extra operand to return and shift.
- Parsed command substitutions when the word that holds them is read.
- Let a command substitution's SIGINT end the shell that reads it.

## 0.25.4

### Features

- Read !( in [[ ]] as negation when extglob is off.
- Counted bytes in a length expansion under the C locale.
- Expanded tildes after colons in an assignment's operands.
- Refused a substring expansion with no offset.
- Refused break and continued with more than one argument.

## 0.25.3

### Features

- Matched one UTF-8 character with sed's dot in a UTF-8 locale.
- Took sed's separate in-place suffix after clustered switches.
- Honoured sed's M flag in addresses and substitutions.
- Matched back-references in grep, sed and the other regex users.
- Showed each file's modification time in diff headers.

## 0.25.2

### Features

- Ended tr's options at its first operand.
- Refused a second operand to sort -c.
- Refused tail's obsolete -N form beside other options.
- Read no more of a pipe than head -c prints.
- Reported unclosed expansions in a here-document as bash does.
- Made a nameref an array when declare assigns one of its elements.

## 0.25.1

### Features

- Expanded braces after an escaped dollar sign.
- Let an expanded backslash quote & and backslash in a replacement.
- Counted a computed scalar as one element under [@].
- Expanded directory stack tildes and ended a tilde prefix at a colon.
- Kept SHELLOPTS and BASHOPTS readonly and carried them to nested shells.

## 0.25.0

### Features

- Tested quoted star forms and indirect arrays for null as bash does.

- Started a nested shell with $? at zero.

- Ran each element of a PROMPT_COMMAND array in turn.

- Timed a pipeline with the time keyword and time -p.

- Kept symbolic links as their own entries in fd and rg walks.

- Stamped history entries with HISTTIMEFORMAT and dropped the line on extra arguments.

- Let quotes inside ${...} quote within double quotes.

- Made readonly -a NAME without a value a plain readonly name.

- Rejected an unknown name in shopt -o -p.

- Gave read's last variable one field without its delimiter.

- Expanded ** under globstar, match dangling links, and unescape pattern words.

- Showed /tmp's sticky bit and checked test -t's operand.

- Accepted a closing reserved word right after a compound command.

- Kept set -e from ending the shell on a compound command's ignored failure.

- Left FUNCNAME empty outside functions and expanded empty stacks to no fields.

- Passed file bytes through the core raw.

- Started suffix matches on a character boundary in UTF-8 text.

- Expanded the directory compgen lists and listed only executables in PATH.

- Opened a compound command's redirections before its words expand.

- Took a for loop's body in braces.

- Ended let's options at a first --.

- Read unset variables, conditionals and quoted keys in arithmetic as bash does.

- Answered help -s and NAME --help with bash's synopses.

- Found $BASH as a command and printed SHELLOPTS with declare -p.

- Enforced ulimit -n on redirections and refused raised hard limits.

- Dropped the line after exit with too many arguments.

- Stopped reading commands from standard input once it closes.

- Went on with the next line of eval and source text after a discard.

- Stepped a manual cell with next.

  ```ts
  const cell = sandbox.js.spawn(source)
  for (let state = await cell.next(); state; state = await cell.next())
    for (const call of state.pending) cell.resolve({ id: call.id, value: true })
  ```

- Provided pwd, test and [ in /bin and /usr/bin.

- Searched PATH for source files and rejected eval options.

- Ended eval and source after a discarded line, and exited on readonly under set -e.

- Scoped assignments before commands as bash's temporary environment.

- Ended a function's source before a case item's ;;.

- Called a function whose name holds a slash.

- Cleared set -e in command substitutions without inherit_errexit.

- Sent 1>&FILE to a file and opened descriptors up to 255.

- Refused export and readonly through a nameref to an element.

- Listed options for bash -o and -O and honoured -r at invocation.

- Expanded a tilde in arguments that read as assignments.

- Read builtin's own options and hid builtins enable -n turned off.

- Read getopts' own options and kept its scanner per process.

- Lexed extended patterns only under extglob and read a[ ] as index 0.

- Refused lists for array members and read /dev/zero as zeros.

- Printed local, readonly -p and declared -F as bash 5.3 does.

- Parsed for names, NAME=( words and ${x////c} as bash does.

- Ran the CHLD trap once for each child that ends.

- Stopped and continued jobs under job control.

- Ran nested shells from stdin, as bash names them, and exec -c, -l and paths.

- Split compgen -W words outside quotes and substitutions.

### Fixes

- Let a finished run's value spend the overdraft past its slice.
- Matched bash and GNU tools where differential runs disagreed.
- Kept the host adapter off a custom esnext image with a module loader.
- Reported a replay's held values at its first stop.

### Breaking changes

- Compiled each core module once and made prefetch warm the cache.

  ```diff
  -const module = await Sandbox.prefetch({ tools: [javascript({ lib: ['web'] })] })
  -await using sandbox = await Sandbox.create({ tools: [javascript({ lib: ['web'], module })] })
  +await Sandbox.prefetch({ tools: [javascript({ lib: ['web'] })] })
  +await using sandbox = await Sandbox.create({ tools: [javascript({ lib: ['web'] })] })
  ```

- Ran the TypeScript SDK on the sandbox core's wasm.

  ```diff
  -const module = await WebAssembly.compile(await readFile(resolve('zembed/zembed-cell-ts.wasm')))
  -await using sandbox = await Sandbox.create({ tools: [javascript({ module, typescript: true })] })
  +const module = await Sandbox.prefetch({ tools: [javascript()] })
  +await using sandbox = await Sandbox.create({ tools: [javascript({ module })] })
  ```

## 0.24.0

### Features

- Matched bash's well-known variables and --version/--help.
- Ran >(cmd) on what its command wrote and refused writes to a read end.
- Kept readline's keymaps for the bind builtin.
- Completed the C ABI for the Rust SDK.
- Saved the session's history lines as bash counts them.
- Ran the RETURN, ERR and DEBUG traps where bash runs them.
- Read kill's options as bash's kill.def reads them.
- Kept the here-documents of a function definition in its source.
- Set LINENO in an arithmetic for header and $_ after a compound declaration.
- Listed every match for type -a and preferred executable files in PATH.
- Toggled case with bash's ${x~} and ${x~~} expansions.
- Quoted the word of a double-quoted ${...} as bash's Q_DOLBRACE does.
- Ran break and continued in bash's order of checks.
- Assigned before redirecting a bare assignment and ran past readonly prefixes.
- Added file backends, keyed stores and imaged checks to the C ABI.
- Joined unquoted $@ and $* with a non-blank IFS character before splitting.
- Invoked an action through the C ABI and Swift.
- Kept the field of a quoted empty string where splitting finds it.
- Read a here-document body after the line of its command substitution.
- Read export's options and -n as bash's export.def does.
- Searched PATH and the hash table as bash's findcmd.c does.
- Expanded a simple command's words before its redirections.
- Gave local -I and -g bash's meanings and kept values under declare -i.
- Added BSD md5 as a tool with -c, -s, -q, -r and -p.
- Reported basename and dirname usage errors as GNU does.
- Counted with a wc tool that takes several files and a total.
- Searched PATH for executable files in which, with -a and -s.
- Removed directories with GNU rmdir's -p, -v and messages.
- Numbered lines with an nl tool as GNU nl does.
- Printed the names printenv finds and take -0.
- Ran uniq, head and tailed as tools with GNU's options.
- Added stores and capabilities to the C ABI and Swift.
- Moved rm to a tool with GNU's checks and messages.
- Translated with a tr tool as GNU tr does, on UTF-8 characters.
- Merged files with a paste tool as GNU paste does.
- Colored grep output and reported its pattern errors as GNU grep does.
- Read printf integers as bash's strtoimax and strtoumax do.
- Resolved indirect expansions under operators as bash does.
- Evaluated array subscripts and associative slices as bash does.
- Read blanks inside an assignment's subscript as bash does.
- Removed quotes from associative subscripts as bash does.
- Split default operands, multibyte IFS and null-IFS key lists as bash does.
- Matched bash 5.3's complete, compopt and compgen edge cases.
- Scoped the ERR trap to callers and honour BASH_XTRACEFD.
- Expanded @K, @k and @A of one value or a whole array as bash does.
- Ran bash 5.3's ${ cmd; } and ${| cmd; } in the shell itself.
- Read $(< FILE) and backquote escapes as bash does.
- Ran sed's escapes, e, R, F and -l as GNU sed does.
- Ran ERR and DEBUG traps and kept their state as bash does.
- Resolved cd and pwd logically or physically as bash does.
- Set a symbolic link's own times with lutimes and touch -h.
- Parsed alias options and expanded aliases where bash's parser does.
- Followed namerefs to elements and stopped at bash's depth as bash does.
- Parsed mapfile's options and ran its callback as bash does.
- Checked read's counts, timeouts and descriptors as bash does.
- Ported bash's getopts scanner.
- Refused writes to /dev/full as a full disk does.
- Ran pushd, popd and dirs as bash's directory stack.
- Showed /usr as a system directory with directory modes.
- Rejected an array value outside an assignment's place.
- Rejected contradicting declare options and assigned expanded operands.
- Ran compgen's -F function and -C command.
- Listed associative array keys in bash's hash order.
- Parsed set's options as bash does and added restricted mode.
- Set $_ when a command ends.
- Read modes, times and links in find.
- Ran seq and cut as shell commands with GNU's options and errors.
- Ended strings at a NUL byte and printed several od formats.
- Dropped GLOBIGNORE matches from pathname expansion.
- Took symbolic modes in umask and longed options in head and tail.
- Checked and wrote checksums for several files with md5sum, sha*sum and shasum.
- Counted array substrings by index and treated empty arrays as unset for + and -.

### Fixes

- Refused a null range and an enum index in guest file requests.
- Expanded ${name[@]} of a missing variable to no words.

### Breaking changes

- Recorded clock reads in a deterministic cell's answers.

  ```ts
  const first = sandbox.js.spawn(source, { deterministic })
  const note = first.resolve({ id: 1, value: '1.4.0' }).pending[0]?.input
  const answers = first.takeAnswers()
  ```

  ```diff
   match call {
       Call::Tool { .. } => tool(),
       Call::Timer { .. } => timer(),
  +    Call::Clock => (),
   }
  ```

- Drove the Rust SDK through the sandbox core's C ABI.

  ```diff
  -let read = owner.invoke("fs.readText", json!({ "path": "price" })).await?;
  +let read = owner.fs.read_text("price", None)?;
  ```

## 0.23.2

### Features

- Forwarded declarations through command and reported hashed paths in type.
- Ended a POSIX shell on special builtin errors and dropped lines on expansion errors.

## 0.23.1

### Features

- Skipped commands from the DEBUG trap under extdebug and fill BASH_ARGV.
- Checked each SDK's public surface against the contract.
- Kept a hash table of command paths and ran hashed names from it.
- Added the Swift SDK on the sandbox core's C ABI.
- Computed SHELLOPTS, BASHOPTS, SRANDOM and other well-known variables.
- Added date with GNU date strings, BSD adjustments and time zones.
- Ran PROMPT_COMMAND and counted commands for \# in prompts.
- Exported the sandbox core as a C ABI.
- Ran background jobs, coprocesses and named pipes in a process scheduler.

### Fixes

- Added fs.rmdir.

## 0.23.0

### Features

- Added the host ABI model.
- Generated shared codes and bounds from one contract.
- Added cp, mv, du and mktemp on the volume's metadata.
- Added file metadata utilities on the volume's modes, times and links.
- Added function attributes and declare's attribute filters.
- Added git with git's object names, index and refs.

### Fixes

- Traced the shell corpus on a Debug build and dropped the S1 selectors.

### Breaking changes

- Ran the sh tool on the interpreter the conformance suite scores.

## 0.22.0

### Features

- Reserved guest file reply buffers without filling them.

- Took TypeScript actions inline as { description, input, run } and drop action().

  ```ts
  await using sandbox = await Sandbox.create({
    tools: [
      tool({
        name: 'market',
        actions: {
          quote: {
            description: 'Returns the price of `units` units in cents.',
            input: z.object({ units: z.number().int() }),
            run: (input) => input.units * 21,
          },
        },
      }),
    ],
  })
  ```

- Stored modes, times, symlinks and links in the volume.

  ```ts
  await sandbox.fs.chmod('run.sh', 0o755)
  await sandbox.fs.symlink('run.sh', 'latest')
  console.log((await sandbox.fs.stat('latest')).mode.toString(8)) // 100755
  ```

- Added GNU sort and grep's binary, -P, -d and filter rules.

- Added rg, fd and catted flags over a shared ignore-aware walk.

- Added jq as jq 1.7.1 behaves.

- Added coproc, ${var@P} prompt expansion, egrep and fgrep.

- Added awk as gawk 5.3 behaves.

- Added diff and printed functions as declare -f shows them.

- Checked [[ ]] grammar, end case items at esac, and fixed here-docs and printf.

- Added find, xargs, timeout, env, tee, comm and cmp.

- Added grep, sed, and programmable completion tools.

- Added interactive input, the history list, fc, and bash's invocation options.

- Repaired arithmetic subscripts and ternaries, and added PATH search and namerefs.

- Ran functions, aliases, traps and the call stack like bash.

- Added an interpreter of frames and ran the conformance suite on it.

- Vendored the bash 5.3 conformance corpus and added the sh tool.

- Passed snapshot read errors through restore and mapped thaw's result without a branch.

### Fixes

- Gated the rust guest metadata test on the node feature.
- Repaired the file metadata change on bare wasm, ts clocks, store fuzz and coverage.
- Killed a stalled conformance worker's process group and gave each start its own file.
- Gave the shell chapter its margin note and bold section leads.
- Kept idle manual and restored cells waiting, and restored their stores.

### Breaking changes

- Returned script values and added console logs and Codex's output helpers.

- Declared a sandbox's tools in TypeScript from their schemas.

  ```ts
  const quote = action({
    description: 'Returns the price of `units` units in cents.',
    input: z.object({ units: z.number().int() }),
    run: (input) => input.units * 21,
  })
  await using sandbox = await Sandbox.create({ tools: [tool({ name: 'market', actions: { quote } })] })
  console.log(await sandbox.declarations())
  ```

  ```diff
  -tool({ name: 'declarations', actions: { list } })
  +tool({ name: 'catalog', actions: { list } })
  ```

## 0.21.5

### Features

- Fired timers in a fresh exec.

  ```ts
  const result = await sandbox.js.exec(`
    await new Promise((resolve) => setTimeout(resolve, 10))
    text('retrying')
  `)
  ```

## 0.21.4

### Fixes

- Recorded sync tool answers in deterministic replay.

## 0.21.3

- Opened the network receipts section with a bold sentence.
- Added the exec and spawned chapter as the second JavaScript page.

## 0.21.2

- Added cells and the exec and spawned comparison to the concepts page.
- Centered the readme on the sandbox and moved guides to the docs.

## 0.21.1

### Features

- Replayed a deterministic cell from its answers and named stale snapshots.

## 0.21.0

### Fixes

- Restored the djs sandbox.test.ts path in the TypeScript migration check.

### Breaking changes

- Removed the guest sandbox global and keep tools.

## 0.20.1

### Features

- Ran supplied tools in a cell's loop and returned only the host's calls.

## 0.20.0

### Features

- Added deterministic cells that repeat with the same answers.

### Breaking changes

- Replaced language with typescript and erased types by default in cells and turns.

## 0.19.1

### Features

- Kept network receipts in the store and never resend a lost reply.

  ```ts
  import { Sandbox } from 'zembed'
  import { memory } from 'zembed/stores'
  import { javascript, network } from 'zembed/tools'

  await using sandbox = await Sandbox.create({
    permissions: { net: ['api.example.org'] },
    store: memory(),
    tools: [javascript({ lib: ['web'] }), network({ transport: fetch })],
  })
  // A rerun under the same name reads saved replies and never resends a lost one.
  await sandbox.js.exec(`await fetch('https://api.example.org/price')`, { id: 'quote-1' })
  ```

### Fixes

- Kept a run's output when its step budget ends under a full heap.

## 0.19.0

### Breaking changes

- Required a registered transport for guest fetch.

  ```ts
  import { Sandbox } from 'zembed'
  import { javascript, network } from 'zembed/tools'

  await using sandbox = await Sandbox.create({
    permissions: { net: ['api.example.org'] },
    tools: [javascript({ lib: ['web'] }), network({ transport: fetch })],
  })
  await sandbox.js.exec(`text(await (await fetch('https://api.example.org/price')).text())`)
  ```

## 0.18.1

### Fixes

- Set bold text in IBM Plex Sans Medium.

## 0.18.0

### Fixes

- Agreed on output limits, heap limits, fuel-stop output and guest tool errors.

### Breaking changes

- Typed action inputs with Standard Schema, serde and std.json.

  ```ts
  import { Sandbox } from 'zembed'
  import { action, tool } from 'zembed/tools'
  import { z } from 'zod'

  const quote = action({ input: z.number().int(), run: (units) => units * 21 })
  await using sandbox = await Sandbox.create({ tools: [tool({ name: 'market', actions: { quote } })] })
  ```

- Drew Math.random from the random byte source when number is omitted.

  ```ts
  import { Sandbox } from 'zembed'

  await using sandbox = await Sandbox.create({
    random: { bytes: (length) => crypto.getRandomValues(new Uint8Array(length)) },
  })
  ```

## 0.17.1

### Features

- Built zembed:cell and the zembed namespace on first import.

  ```ts
  import { Sandbox } from 'zembed'

  await using sandbox = await Sandbox.create()
  const cell = sandbox.js.spawn(`import * as cell from 'zembed:cell'
    text(cell.context.root)`, { context: { root: '/' } })
  ```

## 0.17.0

### Breaking changes

- Built and validated runtime images in every SDK.

  ```ts
  const image = await Image.build({
    scripts: [`globalThis.money = (cents) => '$' + (cents / 100).toFixed(2)`],
  })
  await using sandbox = await Sandbox.create({ tools: [javascript({ image })] })
  ```

  ```diff
  -javascript({ image: customModule })
  +javascript({ module: customModule })
  ```

## 0.16.1

### Features

- Let guest js.exec pass bytes to its child.

  ```ts
  const result = await sandbox.js.exec(`
    const child = await sandbox.js.exec(
      "import * as cell from 'zembed:cell'; text(cell.bytes.take('data').length)",
      { bytes: { data: new Uint8Array([1, 2, 3]) } })
  `)
  ```

## 0.16.0

### Features

- Answered synchronous tool actions without await.

  ```ts
  import { Sandbox } from 'zembed'
  import { javascript, tool } from 'zembed/tools'

  const bytes = tool({ name: 'bytes', sync: true, actions: { put: () => 0 } })
  await using sandbox = await Sandbox.create({ tools: [javascript({ lib: ['web'] }), bytes] })
  await sandbox.js.exec(`text(sandbox.bytes.put('a'))`)
  ```

- Let guest js.exec pass context and forward child messages.

  ```ts
  const result = await sandbox.js.exec(`
    const child = await sandbox.js.exec(
      "import * as cell from 'zembed:cell'; cell.emit('child', cell.context)",
      { context: { k: 1 } })
  `, { onEvent: (event) => console.log(event) })
  ```

- Showed a storage backend at a chosen root with fs({ backend, root }).

  ```ts
  import { Sandbox } from 'zembed'
  import { fs, javascript } from 'zembed/tools'

  await using sandbox = await Sandbox.create({
    tools: [javascript({ lib: ['node'] }), fs({ backend: storage, root: '/project' })],
  })
  await sandbox.js.exec(`require('node:fs').writeFileSync('out', process.cwd())`)
  ```

- Passed context and bytes to fresh js.exec and observed its events.

  ```ts
  await sandbox.js.exec(`import * as cell from 'zembed:cell'
    cell.emit('progress', { length: cell.bytes.take('input').length })`, {
    bytes: { input: new Uint8Array([1, 2, 3]) },
    onEvent: (event) => console.log(event),
  })
  ```

- Passed bounded single-use bytes to one cell.

  ```ts
  const cell = sandbox.js.spawn(
    `import * as cell from 'zembed:cell'; text(cell.bytes.take('input').length)`,
    { bytes: { input: new Uint8Array([1, 2, 3]) } },
  )
  ```

- Loaded the Intl and Temporal image through javascript({ lib }).

- Sent ordered one-way messages with cell.emit.

  ```ts
  const cell = sandbox.js.spawn(`import * as cell from 'zembed:cell'
    cell.emit('progress', { step: 1 })`)
  console.log(cell.state.events) // [{ type: 'message', name: 'progress', data: { step: 1 } }]
  ```

- Entered untrapped proxy targets directly and shared tool action handlers (#16).

- Attached immutable JSON context to one cell through zembed:cell.

  ```ts
  const cell = sandbox.js.spawn(
    `import * as cell from 'zembed:cell'
    text(cell.context.user + ' has ' + cell.context.items.length + ' items')`,
    { context: { items: [1, 2], user: 'Ada' } },
  )
  ```

### Breaking changes

- Removed javascript sandbox providers, exchange and per-cell grants.

  ```ts
  import { Sandbox } from 'zembed'
  import { fs, javascript, tool } from 'zembed/tools'

  await using sandbox = await Sandbox.create({
    tools: [
      fs({ backend, root: '/project' }),
      javascript({ lib: ['node'] }),
      tool({ name: 'bytes', sync: true, actions: { put: (data) => store(data) } }),
    ],
  })
  ```

- Replaced the private tree with a host storage backend in fs.

  ```ts
  import { Sandbox } from 'zembed'
  import { fs, javascript } from 'zembed/tools'

  await using sandbox = await Sandbox.create({
    tools: [javascript({ lib: ['node'] }), fs({ backend: storage })],
  })
  await sandbox.js.exec(`require('node:fs').writeFileSync('total', '42')`)
  ```

- Moved net.allow to permissions.net and kept file roots on env or net scopes.

  ```ts
  await using box = await Sandbox.create({
    permissions: { net: ['api.example.org'] },
    tools: [javascript({ lib: ['web'] })],
  })
  const offline = box.scope({ permissions: { net: [] } })
  ```

## 0.15.0

### Breaking changes

- Took env values on Sandbox.create and narrowed them with permissions.env.

  ```ts
  await using box = await Sandbox.create({
    env: { HOME: '/home/agent', TOKEN: 'secret' },
    tools: [javascript({ lib: ['node'] })],
  })
  const view = box.scope({ permissions: { env: ['HOME'] } })
  await view.js.exec('text(process.env.TOKEN ?? "hidden")')
  ```

## 0.14.0

### Breaking changes

- Read clock and random sources in every run.

  ```ts
  const sandbox = await Sandbox.create({
    clock: { monotonic: () => 0, wall: () => 1234 },
    random: { bytes: (n) => new Uint8Array(n), number: () => 0.25 },
  })
  ```

## 0.13.1

### Features

- Built sim mutants Debug and reused the ReleaseSafe sim unpatched.

## 0.13.0

### Breaking changes

- Replaced Os with Sandbox, share one filesystem and unified run results (#15).

  ```ts
  const result = await sandbox.js.exec(`
    const child = await sandbox.js.exec('await sandbox.fs.writeFile("price.txt", "21")')
    if (child.status !== 'ok') throw new Error(child.status)
    text(2 * Number(await sandbox.fs.readFile('price.txt', 'utf8')))
  `)
  ```

  ```diff
  -if (result.status === 'exited') use(result.output)
  -if (result.status === 'failed') log(result.reason)
  +if (result.status === 'ok') use(result.output)
  +if (result.status === 'failed') log(result.error.message)
  +if (result.status === 'denied') log(result.tool)
  ```

  ```diff
  -await sandbox.fs.readText({ path: 'log' })
  -await sandbox.fs.writeText({ path: 'log', text: 'b' })
  +await sandbox.fs.readFile('log', 'utf8')
  +await sandbox.fs.writeFile('log', 'b')
  ```

## 0.12.1

- Included feature examples and migrations in release notes.

## 0.12.0

### Features

- Compiled tuple reports only for Rust hosts.
- Reused Rust Wasm modules and defered the guest decoder.

### Breaking changes

- Separated OS permissions from host providers.

## 0.11.1

### Features

- Defered optional image scripts until the cell calls them.

## 0.11.0

### Features

- Merged private file storage with the shared cell budgets.
- Skipped repeated prefix comparisons in Wasm file edits.

### Breaking changes

- Persisted private files and guarded edits across owners.

## 0.10.0

### Breaking changes

- Expanded script, realm and module support and added Intl and Temporal images.

## 0.9.1

### Features

- Registered tools with ordinary closures.

## 0.9.0

### Breaking changes

- Installed all programs by default, add lite and simplify Rust calls.

## 0.8.0

### Features

- Added named session event listeners across the SDKs.
- Replaced listen with named session subscriptions.
- Added session event listeners to the three SDKs.

### Breaking changes

- Added a private filesystem to Os in Zig, Rust and TypeScript.

## 0.7.5

- Added the searchable zembed user manual.
- Illustrated research and document rejected optimizations.

## 0.7.4

- Recovered register window experiments and researched for 24 chapters.
- Named the problems and results in 17 research papers.

## 0.7.3

- Ran Verify through native Zig test groups.

## 0.7.2

- Led each research paper with the design and its tradeoffs.

## 0.7.1

- Exercised Code Mode recovery across seeded process kills.
- Led the Code Mode overview with snapshot recovery.
- Separated the Code Mode script from harness setup.
- Removed the filesystem API comparison from the README.
- Defined the programs and compared the filesystem proposal with agentOS.
- Bound guarded edits to the file range and volume revision.

## 0.7.0

### Breaking changes

- Made Os the sole SDK entry point for JavaScript.

## 0.6.7

### Features

- Defined the Os contracts and ran scoped JavaScript in Zig, Rust and TypeScript (#12).

## 0.6.6

- Added prior art to the spec template.

## 0.6.5

### Features

- Set native and Wasm wall time and peak RSS targets (#11).

## 0.6.4

### Features

- Tracked peak RSS and walled time for every native and Wasm workload (#10).

## 0.6.3

- Separated PR source checks from Uphill timings (#9).

## 0.6.2

- Built Uphill tools for baseline x86-64 (#8).

## 0.6.1

### Features

- Tracked native and Wasm workloads and bundled sizes in Uphill (#7).

## 0.6.0

### Breaking changes

- Added persistent sessions and rename run and started to exec and spawn (#6).

## 0.5.1

### Fixes

- Validated Unicode hosts and kept Web iterators live.
- Encoded opaque path spaces and exposed POSIX imports and timer promises.

## 0.5.0

### Breaking changes

- Added web and node images and runtime sandbox grants.

## 0.4.3

### Features

- Exposed native SHA-256 to trusted setup scripts.
- Supported large host bundles and built-in imports.

## 0.4.2

### Features

- Built custom JavaScript images for native and Wasm cells.

## 0.4.1

### Features

- Accelerated numeric loops in freestanding Wasm cells.
- Supported bare Wasm in the Rust SDK.

## 0.4.0

### Features

- Reduced array writes and traced leaf cells without a stack entry.

### Fixes

- Trimmed macOS release I/O and exercised computed super in type parity.

### Breaking changes

- Passed the pinned Test262 active suite.

## 0.3.0

### Breaking changes

- Renamed remaining engine references to zembed.

## 0.2.1

- Canceled superseded main checks and serialize SDK releases (#3).

## 0.2.0

### Features

- Reused space before live typed array stores.
- Refreshed Code Mode measurements and overlaid engine comparisons.

### Breaking changes

- Reported omitted tool arguments directly to SDK hosts.

## 0.1.0

### Breaking changes

- Reused Rust cell buffers and streamline ordered SDK reports.

## 0.0.1

### Features

- Batched byte stores and reused the previous large buffer footprint.
- Fused strided byte sums within the current fuel slice.
- Added Zig, TypeScript and Rust cell SDKs.
- Kept numeric typed array access in fast dispatch.
- Collected before large buffers and limited growth for rotating objects.
- Skipped repeated type probes in comparison chains.
- Batched snapshot hash links in groups of eight.
- Folded exact series and accelerated byte and JSON array sums.
- Extended type erasure and gated compiler parity.
- Compiled erasable TypeScript in opt-in modules.
- Reused prepared modules across changes to session state.
- Reused compiled modules and accelerated loops and tool waits.

### Fixes

- Retained the adopted promise across await retries.

## Initial engine

- Added the JavaScript engine, its cell, and their verification suites.
- Removed quickjs-ng. jsdiff and jsmod check the engine against its frozen output, and jsfuzz is gone.
