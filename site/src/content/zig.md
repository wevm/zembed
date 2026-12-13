# Embedding with Zig

Install Zig 0.17.1. In a consuming Zig project, fetch the package and expose its `sdk` module to the application’s root module.

```sh
# Add the dependency to a Zig project.
zig fetch --save git+https://github.com/wevm/zembed.git
```

Create the runtime with the application allocator. `runtime.run` takes an `Io` for host work. `runtime.start` leaves the application in charge of tools and timers. Deinitialize each result, cell and runtime after its last use.

The [SDK example](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/examples/sdk.zig) writes a snapshot into an allocating writer, closes the first cell and resolves the original lookup in a second cell. The following lines come from its `main` function.

```zig
var restored = try runtime.restore(bytes.written());
defer restored.deinit();
const call = restored.state().pending[0];
if (!std.mem.eql(u8, call.tool, "lookup")) return error.Unexpected;
if (!call.omitted) return error.Unexpected;
try restored.resolve(.{ .id = call.id, .value = "42" });
if (restored.state().status != .done) return error.Unexpected;
```

The Zig SDK takes JSON bytes for the answer. The string literal `"42"` in Zig contains the two bytes of a JSON number. The restored cell emits the text `42`.

```sh
# Run the examples in the zembed checkout.
zig build examples
```

> **Expected output**
>
> The SDK example prints `lookup: 42, sum: 42`. Use `restoreScoped` to supply fresh grants. [Zig SDK](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/src/sdk/root.zig)
