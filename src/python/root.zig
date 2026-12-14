//! A bounded Python machine. Only the closed PY-011 subset admits portable checkpoints.
//! The supported subset uses signed 64-bit integers and finite text streams.
const std = @import("std");
const v = @import("value.zig");
const bc = @import("code.zig");
const compiler = @import("compiler.zig");
const collect = @import("collect.zig");
const ops = @import("ops.zig");
const calls = @import("calls.zig");
const stream = @import("stream.zig");
const delivery = @import("delivery.zig");
pub const continuation = @import("continuation.zig");
const Value = v.Value;
const Bytes = []const u8;
pub const Error = v.Error;
pub const Options = struct {
    argv: []const Bytes,
    stdin: Bytes = "",
    fuel: u64 = 10_000_000,
    packages: []const Bytes = &.{},
};
pub const Request = struct {
    id: u32,
    kind: enum { read, write, append },
    path: Bytes,
    data: Bytes = "",
};
pub const Reply = union(enum) { ok: Bytes, missing, denied, uncertain };
pub const Result = struct { stdout: Bytes, stderr: Bytes, code: u8 };
pub const Stop = union(enum) { paused, request: Request, done: Result };
const Wait = union(enum) { script, source: Bytes, read: *v.File, exists, result: Value };
const Names = struct {
    items: [128]v.Entry = undefined,
    len: u32 = 0,

    fn get(self: *const Names, key: Bytes) ?Value {
        for (self.items[0..self.len]) |entry| if (eq(entry.key, key)) return entry.value;
        return null;
    }

    fn put(self: *Names, key: Bytes, value: Value) Error!void {
        for (self.items[0..self.len]) |*entry| {
            if (eq(entry.key, key)) {
                entry.value = value;
                return;
            }
        }
        if (self.len == self.items.len) return error.LimitExceeded;
        self.items[self.len] = .{ .key = key, .value = value };
        self.len += 1;
    }
};
const Frame = struct {
    pc: u32,
    base: u32,
    handlers: u32,
    files: u32,
    globals: u32,
    function: bool = false,
    targets: u32 = 0,
    projection: ?enum { str, repr } = null,
    builder: collect.Builder = .{},
    local: Names = .{},
};
const Handler = struct { pc: u32, depth: u32, sp: u32, files: u32 };
const Module = struct { name: Bytes, names: Names = .{}, ready: bool = false };
const Reduction = struct { input: Value, pos: i64, len: i64, total: Value };
const Stream = struct {
    buf: [65536]u8 = undefined,
    len: u32 = 0,

    pub fn write(self: *Stream, data: Bytes) Error!void {
        if (data.len > self.buf.len - self.len) return error.LimitExceeded;
        @memcpy(self.buf[self.len..][0..data.len], data);
        self.len += @intCast(data.len);
    }
};

pub fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

pub const Machine = struct {
    heap: [2 << 20]u8 = undefined,
    arena: std.heap.FixedBufferAllocator = undefined,
    alloc: std.mem.Allocator = undefined,
    fuel: u64,
    code: bc.Code = .{},
    pc: u32 = 0,
    stack: [1024]Value = undefined,
    sp: u32 = 0,
    frames: [64]Frame = undefined,
    depth: u32 = 0,
    handlers: [128]Handler = undefined,
    hp: u32 = 0,
    files: [128]*v.File = undefined,
    fp: u32 = 0,
    modules: [32]Module = undefined,
    count: u32 = 1,
    owners: [16384]u32 = undefined,
    argv: []Value = &.{},
    stdin: Bytes = "",
    packages: []const Bytes = &.{},
    plot: ?[]const Value = null,
    stdout: Stream = .{},
    stderr: Stream = .{},
    status: ?u8 = null,
    ticket: delivery.State = .{},
    request: Request = undefined,
    wait: Wait = undefined,
    reduction: ?Reduction = null,

    /// Keep the machine at a stable address. All returned slices expire at the next init.
    pub fn init(self: *Machine, options: Options) Error!void {
        // Reset every live prefix without faulting in untouched heap and stack pages.
        self.fuel = options.fuel;
        self.pc = 0;
        self.code.len = 0;
        self.sp = 0;
        self.depth = 0;
        self.hp = 0;
        self.fp = 0;
        self.count = 1;
        self.argv = &.{};
        self.stdin = "";
        self.packages = &.{};
        self.plot = null;
        self.stdout.len = 0;
        self.stderr.len = 0;
        self.status = null;
        self.ticket = .{};
        self.reduction = null;
        self.arena = .init(&self.heap);
        self.alloc = self.arena.allocator();
        self.modules[0] = .{ .name = "__main__" };
        self.frames[0] = .{ .pc = 0, .base = 0, .handlers = 0, .files = 0, .globals = 0 };
        self.start(options) catch |err| self.fail(err);
    }

    fn start(self: *Machine, options: Options) Error!void {
        const args = options.argv;
        if (args.len == 0 or (!eq(args[0], "python") and !eq(args[0], "python3")))
            return error.PermissionError;
        const packages = try self.alloc.alloc(Bytes, options.packages.len);
        for (packages, options.packages) |*package, name| package.* = try self.alloc.dupe(u8, name);
        self.packages = packages;
        const arg = if (args.len > 1) args[1] else "";
        const command = eq(arg, "-c");
        const module = eq(arg, "-m");
        const skip: u32 = if (command or module) 3 else @min(2, @as(u32, @intCast(args.len)));
        if (args.len < skip or (!command and !module and arg.len > 1 and arg[0] == '-')) {
            try self.stderr.write("invalid Python invocation\n");
            self.status = 2;
            return;
        }
        const path = if (module) try self.modulePath(args[2]) else try self.alloc.dupe(u8, arg);
        self.argv = try self.alloc.alloc(Value, args.len - skip + 1);
        self.argv[0] = .{ .str = path };
        for (args[skip..], self.argv[1..]) |a, *out| out.* = .{ .str = try self.alloc.dupe(u8, a) };
        try self.modules[0].names.put("__name__", .{ .str = "__main__" });
        if (command or module or (path.len != 0 and !eq(path, "-"))) {
            self.stdin = try self.alloc.dupe(u8, options.stdin);
            if (!command) {
                try self.modules[0].names.put("__file__", .{ .str = path });
                return self.issue(.read, path, "", .script);
            }
        }
        try self.compile(if (command) args[2] else options.stdin, 0);
    }

    fn modulePath(self: *Machine, name: Bytes) Error!Bytes {
        if (name.len == 0 or name.len > 255) return error.ImportError;
        const path = try self.alloc.print("{s}.py", .{name});
        for (path[0..name.len], 0..) |*c, i| {
            if (c.* == '.') {
                if (i == 0 or path[i - 1] == '/' or i + 1 == name.len) return error.ImportError;
                c.* = '/';
            } else if (!std.ascii.isAlphanumeric(c.*) and c.* != '_') return error.ImportError;
        }
        return path;
    }

    fn compile(self: *Machine, text: Bytes, owner: u32) Error!void {
        if (text.len > 65536) return error.LimitExceeded;
        try self.charge(text.len);
        const start_pc = self.code.len;
        errdefer self.code.len = start_pc;
        try compiler.compile(self.alloc, try self.alloc.dupe(u8, text), &self.code);
        @memset(self.owners[start_pc..self.code.len], owner);
        self.pc = start_pc;
    }

    pub fn charge(self: *Machine, n: u64) Error!void {
        if (n > self.fuel) {
            self.fuel = 0;
            return error.LimitExceeded;
        }
        self.fuel -= n;
    }

    pub fn issue(self: *Machine, kind: @FieldType(Request, "kind"), path: Bytes, data: Bytes, wait: Wait) Error!void {
        if (path.len == 0 or path.len > 4096 or data.len > 65536) return error.LimitExceeded;
        try self.charge(path.len + data.len);
        self.request = .{ .id = try self.ticket.issue(), .kind = kind, .path = path, .data = data };
        self.wait = wait;
    }

    pub fn @"resume"(self: *Machine, id: u32, reply: Reply) Error!void {
        try self.ticket.accept(id);
        self.finish(reply) catch |err| self.fail(err);
    }

    fn finish(self: *Machine, reply: Reply) Error!void {
        if (self.wait == .exists and reply == .missing) return self.push(.{ .boolean = false });
        const bytes = switch (reply) {
            .denied => return error.PermissionError,
            .missing => return if (self.wait == .source) error.ModuleNotFoundError else error.FileNotFoundError,
            .uncertain => return error.Uncertain,
            .ok => |data| data,
        };
        switch (self.wait) {
            .exists => try self.push(.{ .boolean = true }),
            .script => try self.compile(bytes, 0),
            .source => |name| {
                if (self.count == self.modules.len) return error.LimitExceeded;
                const index = self.count;
                self.modules[index] = .{ .name = name };
                try self.modules[index].names.put("__name__", .{ .str = name });
                try self.modules[index].names.put("__file__", .{ .str = self.request.path });
                try self.enter(index);
                self.count += 1;
                try self.compile(bytes, index);
            },
            .read => |file| {
                if (bytes.len > 65536) return error.LimitExceeded;
                try self.charge(bytes.len);
                file.data = try self.fileText(bytes);
                try self.push(.{ .file = file });
            },
            .result => |value| try self.push(value),
        }
    }

    // Text files use universal newlines. A pipe on Unix keeps carriage returns.
    fn fileText(self: *Machine, bytes: Bytes) Error!Bytes {
        const text = try self.alloc.dupe(u8, bytes);
        var end = std.mem.indexOfScalar(u8, text, '\r') orelse return text;
        var cr = false;
        for (text[end..]) |c| {
            if (!cr or c != '\n') {
                text[end] = if (c == '\r') '\n' else c;
                end += 1;
            }
            cr = c == '\r';
        }
        return text[0..end];
    }

    fn enter(self: *Machine, owner: u32) Error!void {
        if (self.depth + 1 == self.frames.len) return error.LimitExceeded;
        self.depth += 1;
        self.frames[self.depth] = .{ .pc = self.pc, .base = self.sp, .handlers = self.hp, .files = self.fp, .globals = owner };
    }

    fn closeTo(self: *Machine, n: u32) void {
        while (self.fp > n) {
            self.fp -= 1;
            self.files[self.fp].closed = true;
        }
    }

    fn leave(self: *Machine) void {
        const frame = &self.frames[self.depth];
        self.pc = frame.pc;
        self.sp = frame.base;
        self.hp = frame.handlers;
        self.closeTo(frame.files);
        self.depth -= 1;
    }

    fn fail(self: *Machine, err: Error) void {
        self.reduction = null;
        if (self.hp > 0 and err != error.LimitExceeded and err != error.Uncertain and err != error.OutOfMemory) {
            const handler = self.handlers[self.hp - 1];
            while (self.depth > handler.depth) self.leave();
            self.hp -= 1;
            self.closeTo(handler.files);
            self.pc = handler.pc;
            self.sp = handler.sp;
            self.stack[self.sp] = .{ .exception = err };
            self.sp += 1;
            return;
        }
        self.stderr.write(@errorName(err)) catch {};
        self.stderr.write("\n") catch {};
        self.status = 1;
    }

    pub fn run(self: *Machine, slice: u64) Stop {
        const floor = self.fuel -| slice;
        while (self.status == null and !self.ticket.pending) {
            if (self.fuel == 0) {
                self.fail(error.LimitExceeded);
                break;
            }
            if (self.fuel <= floor) return .paused;
            self.fuel -= 1;
            if (self.reduction) |*sum| {
                self.reduce(sum, floor) catch |err| self.fail(err);
            } else self.step(floor) catch |err| self.fail(err);
        }
        if (self.ticket.pending) return .{ .request = self.request };
        return .{ .done = .{ .stdout = self.stdout.buf[0..self.stdout.len], .stderr = self.stderr.buf[0..self.stderr.len], .code = self.status.? } };
    }

    fn reduce(self: *Machine, sum: *Reduction, floor: u64) Error!void {
        if (sum.pos == sum.len) {
            const total = sum.total;
            self.reduction = null;
            return self.push(total);
        }
        if (sum.input == .range and sum.total == .int) {
            const n = @min(self.fuel - floor + 1, @as(u64, @intCast(sum.len - sum.pos)));
            var item = (try ops.index(sum.input, .{ .int = sum.pos })).int;
            // The final step can cross i64 only after the last item has been consumed.
            for (0..@as(u32, @intCast(@min(n, 65536)))) |i| {
                if (i != 0) self.fuel -= 1;
                sum.total.int = std.math.add(i64, sum.total.int, item) catch return error.OverflowError;
                sum.pos += 1;
                item +%= sum.input.range.step;
            }
            return;
        }
        if (sum.input == .list and sum.total == .int) {
            const initial = sum.pos;
            while (sum.pos < sum.len) {
                const item = sum.input.list[@intCast(sum.pos)];
                if (item != .int) break;
                if (sum.pos != initial) self.fuel -= 1;
                sum.total.int = std.math.add(i64, sum.total.int, item.int) catch return error.OverflowError;
                sum.pos += 1;
                if (self.fuel == floor) break;
            }
            if (sum.pos != initial) return;
        }
        const item = try ops.index(sum.input, .{ .int = sum.pos });
        sum.total = try ops.binary(self, "+", sum.total, item);
        sum.pos += 1;
    }

    pub fn push(self: *Machine, value: Value) Error!void {
        if (self.sp == self.stack.len) return error.LimitExceeded;
        self.stack[self.sp] = value;
        self.sp += 1;
    }

    fn take(self: *Machine, n: u32) Error![]Value {
        if (n > self.sp - self.frames[self.depth].base) return error.RuntimeError;
        self.sp -= n;
        return self.stack[self.sp..][0..n];
    }

    fn pop(self: *Machine) Error!Value {
        return (try self.take(1))[0];
    }

    // V8 tiers whole functions, including unvisited branches. Keep opcode handlers
    // behind a wasm table so a short script compiles only the operations it uses.
    const wasm = @import("builtin").cpu.arch.isWasm();
    const dispatch = blk: {
        const names = @typeInfo(bc.Op).@"enum".field_names;
        var table: [names.len]*const fn (*Machine, bc.Instruction, u64) Error!void = undefined;
        for (names, 0..) |name, i| {
            table[i] = struct {
                fn handle(self: *Machine, ins: bc.Instruction, floor: u64) Error!void {
                    var known = ins;
                    known.op = @field(bc.Op, name);
                    return @call(.always_inline, execute, .{ self, known, floor });
                }
            }.handle;
        }
        break :blk table;
    };

    fn step(self: *Machine, floor: u64) Error!void {
        if (self.pc >= self.code.len) return error.RuntimeError;
        const ins = self.code.instructions[self.pc];
        self.pc += 1;
        if (wasm) return dispatch[@backingInt(ins.op)](self, ins, floor);
        return self.execute(ins, floor);
    }

    fn execute(self: *Machine, ins: bc.Instruction, floor: u64) Error!void {
        const arg = ins.arg;
        const text = ins.text;
        switch (ins.op) {
            .none => try self.push(.none),
            .integer => try self.push(.{ .int = std.fmt.parseInt(i64, text, 10) catch return error.OverflowError }),
            .float => try self.push(.{ .float = std.fmt.parseFloat(f64, text) catch return error.ValueError }),
            .boolean => try self.push(.{ .boolean = arg != 0 }),
            .string => try self.push(.{ .str = text }),
            .pop => _ = try self.pop(),
            .dup => {
                const top = try self.pop();
                try self.push(top);
                try self.push(top);
            },
            .list => {
                const values = try self.alloc.alloc(Value, @max(1, arg));
                @memcpy(values[0..arg], try self.take(arg));
                try self.push(.{ .list = values[0..arg] });
            },
            .dict => {
                const items = try self.take(arg * 2);
                var builder: collect.Builder = .{};
                try builder.entries.ensureTotalCapacityPrecise(self.alloc, arg);
                for (0..arg) |i| try builder.put(self, items[i * 2], items[i * 2 + 1]);
                try self.push(try builder.finish(self.alloc, true));
            },
            .binary => {
                const b = try self.pop();
                try self.push(try ops.binary(self, text, try self.pop(), b));
            },
            .unary => try self.push(try ops.unary(text, try self.pop())),
            .index => {
                const key = try self.pop();
                try self.push(try ops.index(try self.pop(), key));
            },
            .set_index => return error.TypeError,
            .jump => self.pc = arg,
            .jump_false => if (!ops.truth(try self.pop())) {
                self.pc = arg;
            },
            .iter => {
                const value = try self.pop();
                // Text streams are their own iterators. Aliases must share one cursor.
                if (value == .file or value == .stream) return self.push(value);
                const iter = try self.alloc.create(v.Iterator);
                iter.* = .{ .input = value, .len = try ops.len(value) };
                try self.push(.{ .iterator = iter });
            },
            .next => {
                const top = try self.pop();
                const cursor = if (top == .iterator) null else try stream.cursor(self, top);
                const done = if (cursor) |rest| rest.len == 0 else top.iterator.pos == top.iterator.len;
                if (done) {
                    self.pc = arg;
                    return;
                }
                if (self.fuel - floor >= 6 and try self.accumulate(top, cursor, floor)) {
                    try self.push(top);
                    self.pc -= 1;
                    return;
                }
                try self.push(top);
                if (cursor) |rest| return self.push(.{ .str = try stream.line(self, rest) });
                const it = top.iterator;
                switch (it.input) {
                    .list => |items| try self.push(items[@intCast(it.pos)]),
                    .dict => |entries| try self.push(.{ .str = entries[@intCast(it.pos)].key }),
                    .str => |s| {
                        // Retain the UTF-8 suffix instead of rescanning all previous scalars.
                        var chars = std.unicode.Utf8View.initUnchecked(s).iterator();
                        const char = chars.nextCodepointSlice().?;
                        try self.push(.{ .str = char });
                        it.input.str = s[char.len..];
                    },
                    else => try self.push(try ops.index(it.input, .{ .int = it.pos })),
                }
                it.pos += 1;
            },
            else => try @call(if (wasm) .always_inline else .auto, control, .{ self, ins }),
        }
    }

    // As in array_loop.zig, check the callable itself, not its source spelling. A pure
    // conversion cannot rebind the name or observe the intermediate target bindings.
    fn selectProjection(self: *Machine) bool {
        const code = self.code.instructions[0..self.code.len];
        const pc = self.pc + 1;
        if (pc + 2 > code.len or self.sp + 2 > self.stack.len) return false;
        if (code[pc].op != .bind_comp or code[pc + 1].op != .jump) return false;
        const body = code[pc + 1].arg;
        if (body + 5 > pc or code[body + 4].op != .collect_dict or code[body + 4].arg != pc - 1)
            return false;
        const target = code[pc].text;
        const load = code[body];
        const call = code[body + 2];
        if (load.op != .load and load.op != .load_local) return false;
        if (eq(load.text, target) or !collect.reads(code[body + 1], target) or
            !collect.reads(code[body + 3], target)) return false;
        if (call.op != .call or call.arg != 1 or call.text.len != 0) return false;
        const convert = self.lookup(load) catch return false;
        if (convert != .builtin) return false;
        const frame = &self.frames[self.depth];
        if (eq(convert.builtin, "str")) {
            frame.projection = .str;
        } else if (eq(convert.builtin, "repr")) {
            frame.projection = .repr;
        } else return false;
        return true;
    }

    fn indexItems(self: *Machine, it: *v.Iterator, floor: u64) Error!bool {
        const builder = &self.frames[self.depth].builder;
        const initial = it.pos;
        // Next already cost one. Allow twenty decimal bytes before the final put,
        // which charges the same probes and can cross the slice as in dispatch.
        while (it.pos < it.len and self.fuel -| floor >= 28) : (it.pos += 1) {
            const item: Value = switch (it.input) {
                .range => |r| .{ .int = @intCast(r.start + @as(i128, it.pos) * r.step) },
                .list => |items| items[@intCast(it.pos)],
                else => unreachable,
            };
            // Only str returns a string unchanged. Repr must quote and escape it.
            if (item != .int and !(item == .str and self.frames[self.depth].projection == .str)) break;
            self.fuel -= if (it.pos == initial) @as(u64, 7) else 8;
            const key = try ops.format(self, item, false);
            try builder.put(self, .{ .str = key }, item);
        }
        return it.pos != initial;
    }

    // A list fold may append the item or a dictionary projection, then a literal.
    // No guest call can observe the deferred stores. Keep both allocations in order.
    fn appendText(self: *Machine, it: *v.Iterator, floor: u64) Error!bool {
        const body = self.code.instructions[self.pc..self.code.len];
        const frame = &self.frames[self.depth];
        if (frame.function or self.sp + 5 > self.stack.len or body.len < 6) return false;
        if (body[0].op != .store or body[1].op != .load or body[2].op != .load) return false;
        const key = body[0].text;
        const total = body[1].text;
        const names = &self.modules[frame.globals].names;
        if (eq(key, total) or names.len == names.items.len) return false;
        const initial = names.get(total) orelse return false;
        if (initial != .str) return false;
        var dict: ?Value = null;
        var add: u32 = 3;
        if (body[3].op == .attribute) {
            if (body.len < 10 or !eq(body[3].text, "get") or eq(body[2].text, key) or
                body[4].op != .load or !eq(body[4].text, key) or body[5].op != .string or
                body[6].op != .call or body[6].arg != 2 or body[6].text.len != 0) return false;
            const source = names.get(body[2].text) orelse return false;
            if (source != .dict) return false;
            dict = source;
            add = 7;
        } else if (!eq(body[2].text, key)) return false;
        if (body[add].op != .binary or !eq(body[add].text, "+") or
            body[add + 1].op != .store or !eq(body[add + 1].text, total)) return false;
        const tail = body[add + 2 ..];
        const suffix = tail[0].op == .load;
        if (suffix and (tail.len < 5 or !eq(tail[0].text, total) or tail[1].op != .string or
            tail[2].op != .binary or !eq(tail[2].text, "+") or tail[3].op != .store or
            !eq(tail[3].text, total))) return false;
        const back = tail[if (suffix) @as(u32, 4) else 0];
        if (back.op != .jump or back.arg != self.pc - 1) return false;

        var text = initial.str;
        const start_pos = it.pos;
        const lookup_cost = if (dict) |d| d.dict.len else 0;
        while (it.pos < it.len) : (it.pos += 1) {
            // The dispatch loop already paid for the first next instruction.
            const before = add + 1 + lookup_cost + @as(u32, @intFromBool(it.pos != start_pos));
            if (self.fuel - floor < before) break;
            const item = it.input.list[@intCast(it.pos)];
            const part = if (dict) |d| ops.index(d, item) catch |err| switch (err) {
                error.KeyError => Value{ .str = body[5].text },
                else => break,
            } else item;
            if (part != .str) break;
            const len = text.len + part.str.len;
            const extra = if (suffix) 4 + len + tail[1].text.len else 0;
            if (self.fuel - floor < before + len + extra + 2) break;
            self.fuel -= before;
            text = try ops.sequence(self, u8, text, part.str, 1);
            if (suffix) {
                self.fuel -= 4;
                text = try ops.sequence(self, u8, text, tail[1].text, 1);
            }
            self.fuel -= 2;
        }
        if (it.pos == start_pos) return false;
        try names.put(key, it.input.list[@intCast(it.pos - 1)]);
        try names.put(total, .{ .str = text });
        return true;
    }

    // Fuse complete integer additions only. Fall back before the first overflowing add
    // so an exception observes the exact loop variable, stack and fuel of the slow path.
    fn accumulate(self: *Machine, top: Value, cursor: ?*Bytes, floor: u64) Error!bool {
        if (cursor == null and self.frames[self.depth].targets != 0) {
            if (self.frames[self.depth].projection != null) return self.indexItems(top.iterator, floor);
            return collect.batch(self, top.iterator, floor);
        }
        if (cursor == null and top.iterator.input != .range and top.iterator.input != .list) return false;
        if (cursor == null and top.iterator.input == .list and self.pc + 3 < self.code.len and
            self.code.instructions[self.pc + 3].op != .load) return self.appendText(top.iterator, floor);
        const convert = cursor != null or top.iterator.input == .list;
        const add: u32 = if (convert) 5 else 3;
        if (self.pc + add + 3 > self.code.len or self.sp + 4 > self.stack.len) return false;
        const body = self.code.instructions[self.pc..self.code.len];
        if (body[0].op != .store or body[1].op != .load or body[2].op != .load or
            body[add].op != .binary or !eq(body[add].text, "+") or body[add + 1].op != .store or
            body[add + 2].op != .jump or body[add + 2].arg != self.pc - 1) return false;
        const key = body[0].text;
        const total = body[1].text;
        if (!eq(body[add + 1].text, total) or eq(key, total)) return false;
        const frame = &self.frames[self.depth];
        if (frame.function) return false;
        const names = &self.modules[frame.globals].names;
        const initial = names.get(total) orelse return false;
        if (initial != .int) return false;
        if (convert) {
            if (!eq(body[2].text, "int") or eq(key, "int") or names.get("int") != null or
                body[3].op != .load or !eq(body[3].text, key) or body[4].op != .call or
                body[4].arg != 1 or body[4].text.len != 0) return false;
            var sum = initial.int;
            var left = self.fuel - floor + 1;
            var last: ?Value = null;
            while (left >= 9) {
                const value: Value = if (cursor) |rest|
                    stream.peekNumericLine(rest.*, left - 9) orelse break
                else blk: {
                    const it = top.iterator;
                    if (it.pos == it.len) break;
                    const item = it.input.list[@intCast(it.pos)];
                    if (item != .str or item.str.len + 9 > left) break;
                    break :blk item;
                };
                const n = ops.toInt(value) catch break;
                sum = std.math.add(i64, sum, n) catch break;
                if (cursor) |rest| {
                    rest.* = rest.*[value.str.len..];
                    left -= value.str.len;
                } else top.iterator.pos += 1;
                last = value;
                left -= value.str.len + 9;
            }
            try names.put(key, last orelse return false);
            try names.put(total, .{ .int = sum });
            self.fuel = floor + left;
            return true;
        }
        if (!eq(body[2].text, key)) return false;
        const it = top.iterator;
        const budget = (self.fuel - floor + 1) / 7;
        const end = it.pos + @as(i64, @intCast(@min(budget, @as(u64, @intCast(it.len - it.pos)), 65536)));
        var item = (try ops.index(it.input, .{ .int = it.pos })).int;
        var sum = initial.int;
        const start_pos = it.pos;
        while (it.pos < end) : (it.pos += 1) {
            sum = std.math.add(i64, sum, item) catch break;
            item +%= it.input.range.step;
        }
        if (it.pos == start_pos) return false;
        try names.put(key, .{ .int = item -% it.input.range.step });
        try names.put(total, .{ .int = sum });
        self.fuel -= @as(u64, @intCast(it.pos - start_pos)) * 7 - 1;
        return true;
    }

    // Only comprehension frames inherit locals. A called function starts a new scope.
    fn lookup(self: *Machine, ins: bc.Instruction) Error!Value {
        var depth = self.depth;
        while (true) {
            const frame = &self.frames[depth];
            if (frame.local.get(ins.text)) |value| return value;
            if (frame.targets == 0) {
                if (ins.op == .load_local) return error.UnboundLocalError;
                const globals = &self.modules[frame.globals].names;
                return globals.get(ins.text) orelse try calls.lookup(ins.text);
            }
            // A later clause shadows the enclosing binding even before its first item.
            var target = frame.targets;
            while (target != 0) {
                const bind = self.code.instructions[target];
                std.debug.assert(bind.arg < target);
                if (eq(bind.text, ins.text)) return error.UnboundLocalError;
                target = bind.arg;
            }
            std.debug.assert(depth > 0);
            depth -= 1;
        }
    }

    fn control(self: *Machine, ins: bc.Instruction) Error!void {
        const frame = &self.frames[self.depth];
        const globals = &self.modules[frame.globals].names;
        const names = if (frame.function) &frame.local else globals;
        const text = ins.text;
        switch (ins.op) {
            .store => try names.put(text, try self.pop()),
            .load_local, .load => try self.push(try self.lookup(ins)),
            .begin_comp => {
                try self.enter(frame.globals);
                const scope = &self.frames[self.depth];
                scope.base -= 1;
                scope.targets = ins.arg;
                const top = self.stack[scope.base];
                if (top == .iterator and top.iterator.len != 0 and
                    (top.iterator.input == .range or top.iterator.input == .list) and self.selectProjection())
                {
                    if (top.iterator.input == .range) try scope.builder.reserveRange(self, top.iterator.len);
                }
            },
            .bind_comp => try frame.local.put(text, try self.pop()),
            .collect_list, .collect_dict => {
                const value = try self.pop();
                if (ins.op == .collect_list) {
                    try frame.builder.append(self, value);
                } else try frame.builder.put(self, try self.pop(), value);
                self.pc = ins.arg;
            },
            .end_comp => {
                std.debug.assert(self.sp == frame.base);
                std.debug.assert(frame.targets != 0);
                self.depth -= 1;
                try self.push(try frame.builder.finish(self.alloc, ins.arg != 0));
            },
            .attribute => try self.attribute(try self.pop(), text),
            .function => {
                try self.push(.{ .function = self.pc });
                self.pc = ins.arg;
            },
            .call => {
                const args = try self.take(ins.arg);
                const target = try self.pop();
                if (target == .function) return self.invoke(target.function, args);
                try calls.invoke(self, target, args, text);
            },
            .ret => {
                const result = try self.pop();
                if (self.depth == 0) return error.SyntaxError;
                self.leave();
                try self.push(result);
            },
            .import_module => try self.loadModule(text),
            .halt => {
                if (self.depth == 0) {
                    self.status = 0;
                    return;
                }
                const module = &self.modules[frame.globals];
                module.ready = true;
                self.leave();
                try self.push(.{ .module = module.name });
            },
            .setup_except => {
                if (self.hp == self.handlers.len or self.sp == self.stack.len) return error.LimitExceeded;
                self.handlers[self.hp] = .{ .pc = ins.arg, .depth = self.depth, .sp = self.sp, .files = self.fp };
                self.hp += 1;
            },
            .end_except => self.hp -= 1,
            .match_except => {
                const ex = try self.pop();
                if (ex != .exception) return error.TypeError;
                try self.push(ex);
                if (ex.exception == error.UnboundLocalError and eq(text, "NameError")) return;
                if (!eq(text, "Exception") and !eq(text, @errorName(ex.exception))) self.pc = ins.arg;
            },
            .raise => {
                const ex = try self.pop();
                if (ex == .exception) return ex.exception;
                return error.TypeError;
            },
            .enter_with => {
                const top = try self.pop();
                if (top != .file) return error.TypeError;
                if (self.fp == self.files.len) return error.LimitExceeded;
                self.files[self.fp] = top.file;
                self.fp += 1;
                try self.push(top);
            },
            .exit_with => self.closeTo(self.fp - 1),
            else => return error.RuntimeError,
        }
    }

    fn invoke(self: *Machine, pc: u32, args: []const Value) Error!void {
        try self.enter(self.owners[pc]);
        self.frames[self.depth].function = true;
        self.pc = pc;
        for (args) |a| {
            const param = self.code.instructions[self.pc];
            if (param.op != .param) return error.TypeError;
            try self.frames[self.depth].local.put(param.text, a);
            self.pc += 1;
        }
        if (self.code.instructions[self.pc].op == .param) return error.TypeError;
    }

    fn loadModule(self: *Machine, name: Bytes) Error!void {
        if (try calls.available(self, name)) return self.push(.{ .module = name });
        for (self.modules[1..self.count]) |*module| {
            if (!eq(name, module.name)) continue;
            if (!module.ready) return error.ImportError;
            return self.push(.{ .module = name });
        }
        try self.issue(.read, try self.modulePath(name), "", .{ .source = name });
    }

    fn attribute(self: *Machine, receiver: Value, name: Bytes) Error!void {
        // The dictionary slice fits in the value itself, including when the method escapes.
        if (receiver == .dict and eq(name, "get")) return self.push(.{ .dict_get = receiver.dict });
        if (receiver == .module) {
            for (self.modules[1..self.count]) |*module| {
                if (eq(receiver.module, module.name)) return self.push(module.names.get(name) orelse return error.AttributeError);
            }
            if (eq(receiver.module, "os") and eq(name, "path"))
                return self.push(.{ .module = "os.path" });
            if (eq(receiver.module, "sys")) {
                if (eq(name, "argv")) return self.push(.{ .list = self.argv });
                if (eq(name, "stdin") or eq(name, "stdout") or eq(name, "stderr")) return self.push(.{ .stream = name });
            }
        }
        const method = try self.alloc.create(v.Method);
        method.* = .{ .receiver = receiver, .name = name };
        try self.push(.{ .method = method });
    }
};
