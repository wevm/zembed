//! The Python machine's surface. `Machine.init` builds the builtins and runs the prelude in a
//! caller-supplied arena, `start` compiles a source as `__main__`, and `run` executes up to a
//! slice of fuel and reports whether the run paused or ended. The machine performs no I/O:
//! files go through the host's `Files`, and output collects in `stdout` and `stderr`.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const builtins = @import("builtins.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const gc = @import("gc.zig");
const image = @import("image.zig");
const imports = @import("imports.zig");
const capi = @import("capi/capi.zig");

pub const Options = vm_mod.Options;
pub const Stop = vm_mod.Stop;
pub const Result = vm_mod.Result;
pub const Limit = vm_mod.Limit;
pub const Files = vm_mod.Files;
pub const FileError = vm_mod.FileError;
pub const Stat = vm_mod.Stat;
pub const Host = vm_mod.Host;
pub const Clock = vm_mod.Clock;
pub const compiler = @import("compiler.zig");

pub const InitError = image.StartError;
/// Why `writeImage` failed: its writer failed, or a C extension loaded (PY-001, law X6).
pub const ImageError = if (capi.enabled) std.Io.Writer.Error || error{ExtensionLoaded} else std.Io.Writer.Error;
/// Whether the core links the C API bridge, which `Options.c_heap` feeds.
pub const capi_enabled = capi.enabled;
/// The C API bridge of a machine's `vm`, which the simulation verifies.
pub const capiBridge = capi.bridgeOf;

pub const Machine = struct {
    vm: vm_mod.Vm,

    /// Build a machine in place. The arena and mark stack must outlive it. The machine starts
    /// from the build's startup image (`image.zig`), so the prelude spends none of `fuel`.
    pub fn init(m: *Machine, options: Options) InitError!void {
        m.setup(options);
        try image.start(&m.vm);
        m.vm.fuel = options.fuel;
        assert(m.vm.roots.frame == 0);
    }

    /// Build a machine in place by running the prelude, without the startup image or the
    /// host's bindings, as `tools/pyimage.zig` records it.
    pub fn boot(m: *Machine, options: Options) InitError!void {
        m.setup(options);
        try image.boot(&m.vm);
        m.vm.fuel = options.fuel;
        assert(m.vm.roots.frame == 0);
    }

    /// Build a machine in place from `bytes`, an image `writeImage` wrote, without the host's
    /// bindings.
    pub fn restore(m: *Machine, options: Options, bytes: []const u8) image.Error!void {
        m.setup(options);
        try image.restore(&m.vm, bytes);
        m.vm.fuel = options.fuel;
        assert(m.vm.roots.frame == 0);
    }

    /// Bind a machine that `boot` or `restore` built to its host, as `init` does.
    pub fn bind(m: *Machine) vm_mod.Err!void {
        assert(m.vm.roots.frame == 0);
        try image.bind(&m.vm);
    }

    /// Write the machine's startup image. The machine must not have started a source.
    pub fn writeImage(m: *const Machine, out: *std.Io.Writer) ImageError!void {
        assert(m.vm.roots.frame == 0);
        // Law X6: the C heap holds absolute pointers, so a machine that loaded an extension
        // has no relocatable form.
        if (capi.enabled and capi.loaded(&m.vm)) return error.ExtensionLoaded;
        try image.write(&m.vm, out);
    }

    fn setup(m: *Machine, options: Options) void {
        m.vm = .{
            .heap = .init(options.memory),
            .marks = options.marks,
            .gpa = options.gpa,
            .fuel = options.fuel,
            .files = options.files,
            .tools = options.tools,
            .host = options.host,
            .stdin = options.stdin,
            .cwd = options.cwd,
            .argv = options.argv,
            .env = options.env,
        };
        if (capi.enabled) capi.attach(&m.vm, options.c_heap);
        assert(m.vm.heap.top == @import("heap.zig").Heap.first);
    }

    pub fn deinit(m: *Machine) void {
        m.vm.stdout.deinit(m.vm.gpa);
        m.vm.stderr.deinit(m.vm.gpa);
        if (m.vm.ucd_table) |t| t.free(&m.vm);
    }

    /// Compile `source` as the `__main__` module. A syntax error reports when the run starts.
    pub fn start(m: *Machine, source: []const u8, filename: []const u8) error{OutOfMemory}!void {
        const vm = &m.vm;
        var tries: u32 = 0;
        while (tries < 2) : (tries += 1) {
            m.setSys(filename) catch |err| switch (err) {
                error.NeedGc => {
                    gc.collect(vm);
                    continue;
                },
                else => return error.OutOfMemory,
            };
            vm.start(source, filename) catch |err| switch (err) {
                error.NeedGc => {
                    gc.collect(vm);
                    continue;
                },
                else => return error.OutOfMemory,
            };
            return;
        }
        return error.OutOfMemory;
    }

    fn setSys(m: *Machine, filename: []const u8) vm_mod.Err!void {
        const vm = &m.vm;
        const argv = try coll.newList(vm, &.{});
        for (vm.argv) |arg| try coll.listAppend(vm, argv.asRef(), try text.newStr(vm, arg));
        try coll.dictSet(vm, vm.roots.sys, try text.intern(vm, "argv"), argv);
        const dir = std.fs.path.dirnamePosix(filename) orelse "";
        const path = try coll.newList(vm, &.{try text.newStr(vm, if (dir.len == 0) vm.cwd else dir)});
        try coll.dictSet(vm, vm.roots.sys, try text.intern(vm, "path"), path);
    }

    /// The top-level modules that the import statements of `source` name and the machine
    /// cannot import, as `imports.imported` and `imports.importable` decide, in `arena`. Call
    /// it after `start`, which sets `sys.path`, and before `run`.
    pub fn missingModules(
        m: *Machine,
        arena: std.mem.Allocator,
        source: []const u8,
    ) error{OutOfMemory}![]const []const u8 {
        const names = try imports.imported(arena, source);
        var missing: std.ArrayList([]const u8) = .empty;
        for (names) |name| if (!m.importable(name)) try missing.append(arena, name);
        assert(missing.items.len <= names.len);
        assert(m.vm.roots.exc == .none);
        return missing.items;
    }

    // A lookup that raises counts as importable, so the run reports the failure itself.
    fn importable(m: *Machine, name: []const u8) bool {
        const vm = &m.vm;
        var tries: u32 = 0;
        while (tries < 2) : (tries += 1) {
            return imports.importable(vm, name) catch |err| switch (err) {
                error.NeedGc => {
                    gc.collect(vm);
                    continue;
                },
                error.Raise => {
                    vm.roots.exc = .none;
                    return true;
                },
                else => return true,
            };
        }
        assert(tries == 2);
        return true;
    }

    /// Run up to `slice` units of fuel.
    pub fn run(m: *Machine, slice: u64) Stop {
        return m.vm.run(slice);
    }

    /// A running frame, for a sampling profiler that reads the stack between slices.
    pub const Site = struct { file: []const u8, name: []const u8, line: u32 };

    /// Fill `out` with the running frames, innermost first, and return how many it holds.
    /// The slices point into the heap and stay valid until the next `run`.
    pub fn frames(m: *const Machine, out: []Site) usize {
        var f = m.vm.roots.frame;
        var n: usize = 0;
        while (f != 0 and n < out.len) : (n += 1) {
            const c = m.vm.codeOf(f);
            out[n] = .{
                .file = text.slice(&m.vm, m.vm.heap.field(c, vm_mod.C.filename).*),
                .name = text.slice(&m.vm, m.vm.heap.field(c, vm_mod.C.qualname).*),
                .line = m.vm.lineOf(f),
            };
            const back = m.vm.heap.field(f, vm_mod.F.back).*;
            f = if (back == .none) 0 else back.asRef();
        }
        assert(n <= out.len);
        return n;
    }

    pub fn stdout(m: *const Machine) []const u8 {
        return m.vm.stdout.items;
    }

    pub fn stderr(m: *const Machine) []const u8 {
        return m.vm.stderr.items;
    }

    /// Check the heap's structure, for the simulation.
    pub fn verify(m: *Machine) bool {
        return gc.verify(&m.vm);
    }

    pub fn collect(m: *Machine) void {
        gc.collect(&m.vm);
    }
};
