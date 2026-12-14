//! Whole-script discovery and admission. The inspector never receives a volume or host.
//! Unsupported compound forms still contribute names, but cannot dispatch a prefix.
const std = @import("std");
const volume = @import("files");
const utils = @import("utils");
const grammar = @import("parse.zig");
const admission = @import("admission.zig");
const runtime = @import("execute.zig");
const live = @import("live.zig");
const mount = @import("mount");
const assignment = runtime.assignment;
const contains = runtime.contains;
const equal = runtime.equal;
const Bytes = []const u8;
const Names = []const Bytes;
const Allocator = std.mem.Allocator;
const Word = grammar.Word;
const Command = grammar.Command;
const assert = std.debug.assert;

pub const Error = runtime.Error || error{Syntax};
pub const mountedPath = live.mounted;
pub const Options = runtime.Options;
pub const local = @import("local.zig");
const portable = @import("portable.zig");
pub const Slice = portable.Request;
pub const Step = portable.Step;
pub const max_head = portable.max_head;

/// Keep output separate from inputs. Intent access borrows options, other spans borrow output.
pub fn advance(allocator: Allocator, request: Slice, output: []u8) portable.Error!Step {
    const options = request.options;
    if (options.source.len >= options.fuel) return error.Limit;
    const list = options.programs orelse return error.Denied;
    if (list.len > 256) return error.Limit;
    for (list) |name| if (name.len > 256) return error.Limit;
    if (!contains(list, "sh")) return error.Denied;
    const size = @min(options.memory, 8 << 20);
    if (size == 0) return error.Limit;
    const ptr = allocator.rawAlloc(size, .@"8", @returnAddress()) orelse return error.OutOfMemory;
    defer allocator.rawFree(ptr[0..size], .@"8", @returnAddress());
    var fixed = std.heap.FixedBufferAllocator.init(ptr[0..size]);
    const gpa = fixed.allocator();
    const commands = try grammar.parse(gpa, options.source);
    var scan: Scan = .{
        .gpa = gpa,
        .programs = list,
        .files = contains(list, "fs"),
        .rights = options.rights,
        .mounted_only = request.journal != null,
    };
    return switch (try scan.decide(commands, true)) {
        .deny => error.Denied,
        .reject => error.Unsupported,
        .dispatch => portable.advance(gpa, commands, request, output),
        .inspect => unreachable,
    };
}

const Storage = struct {
    allocator: Allocator,
    bytes: []u8,

    fn release(self: Storage) void {
        self.allocator.rawFree(self.bytes, .@"1", @returnAddress());
    }
};

const Reason = struct { code: Bytes, offset: u32 };
pub const Inspection = struct {
    commands: Names,
    missing: Names,
    reasons: []const Reason,
    supported: bool,
    storage: Storage,

    pub fn deinit(self: *Inspection) void {
        self.storage.release();
        self.* = undefined;
    }
};

pub const Execution = struct {
    stdout: Bytes,
    stderr: Bytes,
    exit_code: u8,
    storage: Storage,
    suspended: ?*live.Run = null,

    /// The request borrows the suspended job until resume or deinit.
    pub fn pending(self: Execution) ?live.Request {
        const job = self.suspended orelse return null;
        return job.request;
    }

    /// Consume this reply once. On any error the host must discard the call.
    pub fn proceed(self: *Execution, bytes: Bytes) Error!void {
        const job = self.suspended orelse return error.Unsupported;
        if (job.request.op == .python) return error.Unsupported;
        self.suspended = null;
        try job.complete(bytes);
        try self.drive(job);
    }

    pub fn returned(self: *Execution, code: u8, stdout: Bytes, stderr: Bytes) Error!void {
        const job = self.suspended orelse return error.Unsupported;
        if (job.request.op != .python) return error.Unsupported;
        self.suspended = null;
        try job.state.send(.stdout, stdout);
        try job.state.send(.stderr, stderr);
        job.state.status = code;
        job.finish();
        try self.drive(job);
    }

    fn drive(self: *Execution, job: *live.Run) Error!void {
        if (try job.next()) {
            self.suspended = job;
            return;
        }
        self.stdout = job.state.out.buffered();
        self.stderr = job.state.err.buffered();
        self.exit_code = job.state.status;
    }

    pub fn deinit(self: *Execution) void {
        self.storage.release();
        self.* = undefined;
    }
};

pub fn Result(comptime execute: bool) type {
    return if (execute) Execution else Inspection;
}

pub fn registered(name: Bytes) bool {
    // Utility registration alone does not supply targets, snapshots, facts or entropy.
    return contains(&.{ ":", "exit" }, name) or runtime.workspace(name) or utils.stream(name);
}

/// Returned slices last until deinit. One lazy reservation bounds all guest scratch.
pub fn run(allocator: Allocator, options: Options, comptime execute: bool) Error!Result(execute) {
    if (options.source.len > 65536 or options.source.len >= options.fuel) return error.Limit;
    if (options.programs) |list| if (!contains(list, "sh")) return error.Denied;
    const size = @min(options.memory, 8 << 20);
    if (size == 0) return error.Limit;
    const ptr = allocator.rawAlloc(size, .@"1", @returnAddress()) orelse return error.OutOfMemory;
    const storage: Storage = .{ .allocator = allocator, .bytes = ptr[0..size] };
    errdefer storage.release();
    var fixed = std.heap.FixedBufferAllocator.init(storage.bytes);
    const gpa = fixed.allocator();
    const waits = options.rights != 0 or options.python == .granted;
    // Literal words borrow the source. Reports and suspended calls outlive the input.
    const source = if (!execute or waits) try gpa.dupe(u8, options.source) else options.source;
    const commands = try grammar.parse(gpa, source);
    var scan: Scan = .{
        .gpa = gpa,
        .access = options.access,
        .rights = options.rights,
        .python = options.python,
        .programs = options.programs,
        .files = options.file_grant orelse if (options.programs) |p| contains(p, "fs") else options.tree != null,
    };
    switch (try scan.decide(commands, execute)) {
        .deny => return error.Denied,
        .reject => return error.Unsupported,
        .inspect => {
            if (execute) return error.Unsupported;
            return .{
                .commands = scan.names.items,
                .missing = scan.missing.items,
                .reasons = scan.reasons.items,
                .supported = scan.reasons.items.len == 0,
                .storage = storage,
            };
        },
        .dispatch => {
            if (!execute) return error.Unsupported;
            var result: Execution = .{ .storage = storage, .stdout = "", .stderr = "", .exit_code = 0 };
            var owned = options;
            owned.source = source;
            if (!scan.mounted) owned.rights = 0;
            if (!scan.python_command) owned.python = .absent else {
                // Leave the Python machine its full reservation while the list waits.
                const room = options.memory -| (5 << 20);
                if (fixed.end_index > room) return error.Limit;
                fixed.buffer = fixed.buffer[0..@min(size, room)];
            }
            try result.drive(try live.Run.start(&fixed, commands, owned));
            return result;
        },
    }
}

const Scan = struct {
    gpa: Allocator,
    programs: ?Names,
    files: bool,
    access: volume.Access = .{},
    rights: u8 = 0,
    mounted_only: bool = false,
    mounted: bool = false,
    python: @FieldType(Options, "python") = .absent,
    python_command: bool = false,
    report: bool = false,
    names: std.ArrayList(Bytes) = .empty,
    missing: std.ArrayList(Bytes) = .empty,
    reasons: std.ArrayList(Reason) = .empty,
    functions: std.ArrayList(Bytes) = .empty,
    denied: bool = false,

    inline fn decide(scan: *Scan, commands: []const Command, comptime execute: bool) Error!admission.Decision {
        scan.report = !execute;
        try scan.walk(commands);
        return admission.decide(scan.reasons.items.len == 0, scan.denied, execute);
    }

    fn reason(self: *Scan, code: Bytes, offset: u32) Error!void {
        if (equal(code, "denied")) self.denied = true;
        try self.reasons.append(self.gpa, .{ .code = code, .offset = offset });
    }

    // Map decoded script bytes back through quote removal, from inner scripts out.
    fn relocate(self: *Scan, w: Word, start: u32, base: u32) Error!void {
        assert(!w.dynamic);
        const reasons = self.reasons.items[start..];
        if (reasons.len == 0) return;
        const offsets = try self.gpa.alloc(u32, w.text.len);
        defer self.gpa.free(offsets);
        var quote: u8 = 0;
        var i: u32 = 0;
        var n: u32 = 0;
        while (i < w.raw.len) : (i += 1) {
            const c = w.raw[i];
            if (c == quote) {
                quote = 0;
                continue;
            }
            if (quote == 0 and (c == '\'' or c == '"')) {
                quote = c;
                continue;
            }
            if (quote != '\'' and c == '\\') {
                const next = w.raw[i + 1];
                if (next == '\n') {
                    i += 1;
                    continue;
                }
                if (quote == 0 or std.mem.findScalar(u8, "\\\"$`", next) != null) i += 1;
            }
            assert(w.text[n] == w.raw[i]);
            offsets[n] = base + w.offset + i;
            n += 1;
        }
        assert(n == w.text.len);
        for (reasons) |*r| r.offset = offsets[r.offset];
    }

    const Frame = struct {
        rest: []const Command,
        base: u32,
        functions: u32,
        visible: u32 = 0,
        piped: bool = false,
        literal: ?Word = null,
        source: ?Word = null,
        start: u32 = 0,
    };

    fn path(self: *Scan, word: Word, base: u32, write: bool, namespace: bool) Error!void {
        const pos = base + word.offset;
        if (!self.files) return self.reason("denied", pos);
        if (!live.mounted(word.text)) {
            if (self.mounted_only) try self.reason("denied", pos);
            return;
        }
        self.mounted = true;
        const rights: u32 = if (write) 3 else 1;
        if (self.rights & rights != rights) return self.reason("denied", pos);
        if (namespace) return self.reason("unsupported-option", pos);
        if (mount.check(word.text, @intFromBool(write), self.rights, 0, mount.max_bytes, 0) != 0)
            try self.reason("denied", pos);
    }

    // Check both operands without a volume lookup, even on a branch that might not run.
    fn private(self: *Scan, word: Word, base: u32, grants: volume.Access) Error!void {
        const pos = base + word.offset;
        if (!self.files) return self.reason("denied", pos);
        if (word.dynamic) return;
        const cwd = self.access.cwd;
        const absolute = std.mem.startsWith(u8, word.text, "/");
        const name = if (absolute) word.text else try std.mem.concat(self.gpa, u8, &.{
            cwd, "/", word.text,
        });
        defer if (!absolute) self.gpa.free(name);
        volume.Volume.authorizeEdit(grants, name) catch |err| switch (err) {
            error.Denied => try self.reason("denied", pos),
            error.InvalidPath => try self.reason("unsupported-option", pos),
            else => return err,
        };
    }

    fn workspace(self: *Scan, words: []const Word, base: u32) Error!void {
        assert(words.len != 0);
        const name = words[0].text;
        assert(runtime.workspace(name));
        const last = words[words.len - 1];
        if (live.mounted(last.text) and (equal(name, "ls") or equal(name, "rm"))) {
            self.mounted = true;
            const remove = equal(name, "rm");
            // A nonzero placeholder checks the revision shape before any host lookup.
            const status = mount.check(
                last.text,
                if (remove) 4 else 5,
                self.rights,
                0,
                mount.max_bytes,
                @intFromBool(remove),
            );
            if (!self.files or status != 0) try self.reason("denied", base + last.offset);
            return;
        }
        if (equal(name, "ls")) return self.path(last, base, false, true);
        if (words.len == 1) return;
        // The default root leaves the unused right unrestricted during this check.
        if (equal(name, "cp")) try self.private(words[1], base, .{ .read = self.access.read });
        if (equal(name, "mv")) try self.private(words[1], base, self.access);
        try self.private(last, base, .{ .write = self.access.write });
    }

    fn walk(self: *Scan, commands: []const Command) Error!void {
        var frames: [34]Frame = undefined;
        frames[0] = .{ .rest = commands, .base = 0, .functions = 0 };
        var depth: u32 = 0;
        for (0..4096) |_| {
            assert(depth < frames.len);
            const frame = &frames[depth];
            if (frame.literal) |w| {
                if (depth == frames.len - 1) return error.Limit;
                frame.literal = null;
                depth += 1;
                const quoted = w.raw.len == w.text.len + 2 and
                    (w.raw[0] == '\'' or w.raw[0] == '"') and w.raw[0] == w.raw[w.raw.len - 1];
                const simple = quoted or w.raw.len == w.text.len;
                const origin = frame.base + w.offset + @as(u32, @intFromBool(quoted));
                frames[depth] = .{
                    .rest = try grammar.parse(self.gpa, w.text),
                    .base = if (simple) origin else 0,
                    .source = if (simple) null else w,
                    .start = @intCast(self.reasons.items.len),
                    .functions = @intCast(self.functions.items.len),
                    .visible = @intCast(self.functions.items.len),
                };
                continue;
            }
            if (frame.rest.len == 0) {
                if (depth == 0) return;
                if (frame.source) |w| try self.relocate(w, frame.start, frames[depth - 1].base);
                self.functions.shrinkRetainingCapacity(frame.functions);
                depth -= 1;
                continue;
            }
            const cmd = frame.rest[0];
            frame.rest = frame.rest[1..];
            const base = frame.base;
            if (cmd.new_scope) self.functions.shrinkRetainingCapacity(frame.functions);
            if ((frame.piped or cmd.next == .pipe) and
                (cmd.words.len == 0 or assignment(cmd.words[0]) != null or
                    runtime.workspace(cmd.words[0].text) or runtime.python(cmd.words[0].text)))
                try self.reason("unsupported-syntax", base + cmd.offset);
            frame.piped = cmd.next == .pipe;
            if (cmd.unsupported) |offset| try self.reason("unsupported-syntax", base + offset);
            if (cmd.function) |name| {
                try self.functions.append(self.gpa, name);
                try self.reason("unsupported-syntax", base + cmd.offset);
            }
            for (cmd.redirects) |r| {
                if (r.target.unsupported or r.target.dynamic)
                    try self.reason("unsupported-syntax", base + r.target.offset);
                if (r.op != .merge) try self.path(r.target, base, r.op != .read, cmd.words.len != 0 and runtime.workspace(cmd.words[0].text));
            }
            for (cmd.words) |w| if (w.unsupported) try self.reason("unsupported-syntax", base + w.offset);
            frame.literal = try self.command(cmd, base, frame.visible);
            if (cmd.nested.len == 0) continue;
            if (depth == frames.len - 1) return error.Limit;
            depth += 1;
            frames[depth] = .{
                .rest = cmd.nested,
                .base = base,
                .visible = frame.visible,
                .functions = @intCast(self.functions.items.len),
            };
        }
        return error.Limit;
    }

    // Unlike psh-classify rules.rs at nano 3bd6e6f9e, inspect login scripts too.
    // Startup files remain unsupported, but a literal script can still contain a denial.
    fn script(args: []const Word) ?Word {
        var code = false;
        var i: u32 = 0;
        while (i < args.len) {
            if (args[i].dynamic) return null;
            const option = args[i].text;
            if (equal(option, "--") or equal(option, "-")) {
                i += 1;
                break;
            }
            if (option.len < 2 or (option[0] != '-' and option[0] != '+')) break;
            i += 1;
            if (option[1] == '-') {
                if (contains(&.{ "--version", "--help" }, option)) return null;
                if (contains(&.{ "--rcfile", "--init-file" }, option)) i += 1;
                continue;
            }
            for (option[1..]) |flag| switch (flag) {
                'c' => code = true,
                'o', 'O' => i += 1,
                else => {},
            };
        }
        if (!code or i >= args.len or args[i].dynamic) return null;
        return args[i];
    }

    // Only env consumes assignments, including those after the option terminator.
    fn operand(name: Bytes, args: []const Word) []const Word {
        const env = equal(name, "env");
        const lookup = equal(name, "command");
        var rest = args;
        while (rest.len != 0) {
            const option = rest[0].text;
            if (option.len < 2 or option[0] != '-') break;
            rest = rest[1..];
            if (equal(option, "--")) break;
            if (lookup) {
                if (!equal(option, "-p")) return &.{};
                continue;
            }
            if (env and (std.mem.startsWith(u8, option, "-S") or
                std.mem.startsWith(u8, option, "--split-string"))) return &.{};
            const valued = if (env)
                contains(&.{ "-u", "--unset", "-C", "--chdir", "-a", "--argv0" }, option)
            else
                contains(&.{ "-s", "--signal", "-k", "--kill-after" }, option);
            if (valued and rest.len != 0) rest = rest[1..];
        }
        if (env) {
            if (rest.len != 0 and equal(rest[0].text, "-")) rest = rest[1..];
            while (rest.len != 0 and std.mem.findScalar(u8, rest[0].text, '=') != null)
                rest = rest[1..];
        } else if (!lookup and rest.len != 0) rest = rest[1..];
        assert(rest.len <= args.len);
        return rest;
    }

    fn interpreter(self: *Scan, words: []const Word, base: u32) Error!void {
        assert(words.len > 0);
        assert(self.python != .absent);
        self.python_command = true;
        const pos = base + words[0].offset;
        if (self.python != .granted) return self.reason("denied", pos);
        for (words[1..]) |arg| if (arg.dynamic) try self.reason("unknown", base + arg.offset);
        if (words.len == 1) return;
        const arg = words[1];
        if (equal(arg.text, "-m")) {
            if (!self.files or self.access.read.len == 0) try self.reason("denied", pos);
        } else if (arg.text.len != 0 and arg.text[0] != '-') {
            if (live.mounted(arg.text)) return self.path(arg, base, false, false);
            try self.private(arg, base, .{ .read = self.access.read });
        }
    }

    fn command(self: *Scan, cmd: Command, base: u32, visible: u32) Error!?Word {
        var words = cmd.words;
        while (words.len != 0 and assignment(words[0]) != null) words = words[1..];
        if (words.len != 0 and words.len < cmd.words.len)
            try self.reason("unsupported-syntax", base + cmd.offset);
        const initial = words.len;
        while (words.len != 0) {
            const first = words[0];
            const name = first.text;
            const pos = base + first.offset;
            if (first.dynamic) {
                try self.reason("dynamic", pos);
                return null;
            }
            if (self.report) try self.names.append(self.gpa, name);
            // A wrapper resolves its operand without consulting local functions.
            if (words.len == initial and contains(self.functions.items[visible..], name))
                return null;
            if (std.mem.findScalar(u8, name, '/') != null) {
                try self.reason("by-path", pos);
                return null;
            }
            if (equal(name, "sh") or equal(name, "bash")) {
                try self.reason("unsupported-syntax", pos);
                if (script(words[1..])) |literal| return literal;
                try self.reason("unknown", pos);
                return null;
            }
            const wrapper = equal(name, "timeout") or equal(name, "gtimeout");
            if (wrapper or equal(name, "command") or (equal(name, "env") and words.len > 1)) {
                if (registered(name) and self.programs != null and !contains(self.programs.?, name))
                    try self.reason("denied", pos);
                try self.reason("unsupported-option", pos);
                words = operand(name, words[1..]);
                if (words.len == 0) try self.reason("unknown", pos);
                continue;
            }
            if (runtime.python(name) and self.python != .absent) {
                try self.interpreter(words, base);
                if (cmd.redirects.len != 0) try self.reason("unsupported-syntax", pos);
            } else if (!registered(name)) {
                if (!contains(self.missing.items, name)) try self.missing.append(self.gpa, name);
                try self.reason("missing", pos);
            } else if (self.programs != null and !contains(self.programs.?, name)) {
                try self.reason("denied", pos);
            } else if (equal(name, "exit") or equal(name, ":")) {
                if (equal(name, "exit") and words.len > 2) try self.reason("unsupported-option", pos);
            } else {
                const args = try self.gpa.alloc(Bytes, words.len - 1);
                for (words[1..], args, 0..) |w, *arg, i| {
                    arg.* = w.text;
                    if (w.unquoted_expansion) try self.reason("unsupported-syntax", base + w.offset);
                    if (w.dynamic and !w.unsupported and !(equal(name, "printf") and i > 0))
                        try self.reason("unknown", base + w.offset);
                }
                if (runtime.workspace(name)) {
                    if (cmd.redirects.len != 0 and live.mounted(words[words.len - 1].text))
                        try self.reason("unsupported-syntax", pos);
                    try self.workspace(words, base);
                }
                if (runtime.inputFile(name, args) != null)
                    try self.path(words[words.len - 1], base, false, false);
                if (equal(name, "cat")) for (words[1..]) |arg| {
                    if (!equal(arg.text, "-")) try self.path(arg, base, false, false);
                };
                if (!runtime.accepts(name, args)) try self.reason("unsupported-option", pos);
            }
            return null;
        }
        return null;
    }
};
