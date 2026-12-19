//! Trusted setup scripts that a realm image records. `tools/jsimage.zig` runs them on a fresh
//! realm at build time, and a cell runs them on a restored realm for a runtime image. Each
//! script runs once as source 3, which has no text at runtime. Setup must stay deterministic:
//! it fails on a clock read, a random draw or a queued job, which every cell would repeat.
//! At build time, a script that starts with `// Realm initializer.` also runs for each realm
//! the image creates, and `tools/jsimage.zig` takes `globalThis.__zembedImport` as the realm's
//! module loader.
const std = @import("std");
const assert = std.debug.assert;
const execution = @import("execution.zig");
const heap = @import("heap.zig");
const vm_mod = @import("vm.zig");

const Value = heap.Value;
const Vm = vm_mod.Vm;

pub const Error = error{
    OutOfMemory,
    InvalidScript,
    ScriptFailed,
    SetupFuelExhausted,
    ClockDuringSetup,
    RandomDuringSetup,
    PendingJobs,
};

/// The source id of setup scripts. Stack frames and Function.toString treat it as native.
pub const source_id = 3;

/// The fuel all scripts of one setup share. Warming the English date patterns of the Intl
/// image takes more than 10 million units.
pub const fuel: u64 = 2_000_000_000;

/// The fuel all scripts of one runtime image build share. It bounds the time a host spends on
/// a script that never ends, about one second in Wasm.
pub const runtime_fuel: u64 = 100_000_000;

/// The reads a setup made through `sources`, which replaces the clocks and `Math.random`.
pub const Probe = struct {
    clock: bool = false,
    random: bool = false,

    fn time(context: ?*anyopaque) callconv(.c) f64 {
        const probe: *Probe = @ptrCast(@alignCast(context.?));
        probe.clock = true;
        return 0;
    }

    fn draw(context: ?*anyopaque) callconv(.c) f64 {
        const probe: *Probe = @ptrCast(@alignCast(context.?));
        probe.random = true;
        return 0;
    }

    /// Journal sources that record each read in `probe` instead of reading the system.
    pub fn sources(probe: *Probe) vm_mod.Sources {
        return .{ .context = probe, .wall = time, .monotonic = time, .number = draw };
    }
};

/// The stage a setup runs in. Only a build-time image keeps `// Realm initializer.` scripts
/// for every cell, which the Intl image needs. A runtime image runs them as plain scripts.
pub const Stage = enum { build, runtime };

/// Compiles and runs one script as source 3 on `engine`, whose journal is `probe.sources()`.
/// Prints nothing. `message` receives the syntax error or exception text when it has room.
pub fn run(
    engine: *Vm,
    gpa: std.mem.Allocator,
    script: []const u8,
    probe: *const Probe,
    message: *std.Io.Writer,
    comptime stage: Stage,
) Error!void {
    assert(engine.realm.host != 0);
    assert(engine.journal != null);
    const seed = engine.random_state;
    const compiled = execution.compile(engine, gpa, script, .script, source_id);
    if (stage == .build and compiled == .value and std.mem.startsWith(u8, script, "// Realm initializer.\n")) {
        if (engine.realm.initializers == 0)
            engine.realm.initializers = (engine.newArray(0) catch return error.OutOfMemory).payload();
        engine.arrayPush(.object(engine.realm.initializers), compiled.value) catch return error.OutOfMemory;
    }
    const outcome = if (compiled == .value)
        execution.call(engine, compiled.value, .object(engine.realm.global), &.{})
    else
        compiled;
    switch (outcome) {
        .value => {},
        .syntax => |diag| {
            message.writeAll(diag.message) catch {};
            return error.InvalidScript;
        },
        .out_of_memory => return error.OutOfMemory,
        .out_of_fuel => return error.SetupFuelExhausted,
        .threw => |value| {
            const text = if (value.isObject())
                vm_mod.getProp(engine, value, engine.key("message") catch return error.OutOfMemory) catch .undefined
            else
                value;
            if (text.isString()) engine.heap.writeUtf8(text.payload(), message) catch {};
            return error.ScriptFailed;
        },
        else => return error.ScriptFailed,
    }
    if (engine.job_len != engine.job_head) return error.PendingJobs;
    if (probe.clock) return error.ClockDuringSetup;
    if (probe.random or engine.random_state != seed) return error.RandomDuringSetup;
}

/// Drops the source positions of setup code, since source 3 has no text at runtime. Keeps the
/// prelude, engine specializations and dynamically compiled sources intact.
pub fn strip(engine: *Vm) Error!void {
    const h = &engine.heap;
    const empty = h.rawCell(.bytes, 0) catch return error.OutOfMemory;
    assert(h.header(empty).len == 0);
    var at: u32 = @sizeOf(heap.Header);
    while (at < h.top) : (at += h.header(at).size) {
        if (h.header(at).kind != .code) continue;
        const code = h.codeMut(at);
        if (code.source != source_id or code.text != 0) continue;
        code.pos = 0;
        code.text_start = 0;
        code.text_end = 0;
        code.lines = empty;
    }
    assert(at == h.top);
}
