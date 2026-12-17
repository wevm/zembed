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

pub const InitError = error{ OutOfMemory, PreludeFailed };

/// Fuel the prelude may spend at init.
const prelude_fuel: u64 = 50_000_000;

pub const Machine = struct {
    vm: vm_mod.Vm,

    /// Build a machine in place. The arena and mark stack must outlive it.
    pub fn init(m: *Machine, options: Options) InitError!void {
        m.vm = .{
            .heap = .init(options.memory),
            .marks = options.marks,
            .gpa = options.gpa,
            .fuel = prelude_fuel,
            .files = options.files,
            .tools = options.tools,
            .host = options.host,
            .stdin = options.stdin,
            .cwd = options.cwd,
            .argv = options.argv,
        };
        const vm = &m.vm;
        builtins.init(vm) catch return error.OutOfMemory;
        builtins.loadPrelude(vm) catch return error.PreludeFailed;
        switch (vm.run(prelude_fuel)) {
            .paused => return error.PreludeFailed,
            .done => |r| if (r.status != 0) return error.PreludeFailed,
        }
        vm.done = null;
        vm.depth = 0;
        vm.fuel = options.fuel;
        vm.collections = 0;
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

comptime {
    assert(prelude_fuel > 0);
}
