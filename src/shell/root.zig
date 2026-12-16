//! Whole-script discovery and admission, then execution on the private volume.
//! The inspector never receives a volume or host. Unsupported compound forms still contribute
//! names, but cannot dispatch a prefix.
const std = @import("std");
const volume = @import("files");
const utils = @import("utils");
const grammar = @import("parse.zig");
const admission = @import("admission.zig");
const runtime = @import("execute.zig");
const live = @import("live.zig");
const interp = @import("interp.zig");
const assignment = runtime.assignment;
const contains = runtime.contains;
const equal = runtime.equal;
const Bytes = []const u8;
const Names = []const Bytes;
const Allocator = std.mem.Allocator;
const Word = grammar.Word;
const Command = grammar.Command;
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);

pub const Error = runtime.Error || error{Syntax};
pub const Options = runtime.Options;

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

/// A finished script: its exit status and both streams, which borrow `storage`.
pub const Execution = struct {
    stdout: Bytes,
    stderr: Bytes,
    exit_code: u8,
    storage: Storage,

    pub fn deinit(self: *Execution) void {
        self.storage.release();
        self.* = undefined;
    }
};

pub fn Result(comptime execute: bool) type {
    return if (execute) Execution else Inspection;
}

pub fn registered(name: Bytes) bool {
    assert(name.len <= max_len);
    // Utility registration alone does not supply targets, snapshots, facts or entropy.
    return contains(&.{ ":", "exit" }, name) or runtime.workspace(name) or utils.stream(name);
}

/// Returned slices last until deinit. One lazy reservation bounds all guest scratch.
pub fn run(allocator: Allocator, options: Options, comptime execute: bool) Error!Result(execute) {
    if (options.source.len > 65536 or options.source.len >= options.fuel) return error.Limit;
    if (options.programs) |list| if (!contains(list, "sh")) return error.Denied;
    const size = @min(options.memory, 8 << 20);
    if (size == 0) return error.Limit;
    assert(size != 0);
    const ptr = allocator.rawAlloc(size, .@"1", @returnAddress()) orelse return error.OutOfMemory;
    const storage: Storage = .{ .allocator = allocator, .bytes = ptr[0..size] };
    errdefer storage.release();
    var fixed = std.heap.FixedBufferAllocator.init(storage.bytes);
    const gpa = fixed.allocator();
    // Literal words borrow the source. Reports outlive the input.
    const source = if (!execute) try gpa.dupe(u8, options.source) else options.source;
    const commands = try grammar.parse(gpa, source);
    var scan: Scan = .{
        .gpa = gpa,
        .access = options.access,
        .programs = options.programs,
        .files = options.file_grant orelse if (options.programs) |p| contains(
            p,
            "fs",
        ) else options.tree != null,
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
            var owned = options;
            owned.source = source;
            const job = try live.Run.start(&fixed, commands, owned);
            try job.finishAll();
            if (job.commands.len > 0) assert(job.state.stop);
            return .{
                .storage = storage,
                .stdout = job.state.out.buffered(),
                .stderr = job.state.err.buffered(),
                .exit_code = job.state.status,
            };
        },
    }
}

const Scan = struct {
    gpa: Allocator,
    programs: ?Names,
    files: bool,
    access: volume.Access = .{},
    report: bool = false,
    names: std.ArrayList(Bytes) = .empty,
    missing: std.ArrayList(Bytes) = .empty,
    reasons: std.ArrayList(Reason) = .empty,
    functions: std.ArrayList(Bytes) = .empty,
    denied: bool = false,

    inline fn decide(
        scan: *Scan,
        commands: []const Command,
        comptime execute: bool,
    ) Error!admission.Decision {
        assert(scan.names.items.len <= max_len);
        assert(commands.len <= max_len);
        scan.report = !execute;
        try scan.walk(commands);
        return admission.decide(scan.reasons.items.len == 0, scan.denied, execute);
    }

    fn reason(self: *Scan, code: Bytes, offset: u32) Error!void {
        assert(self.names.items.len <= max_len);
        assert(code.len <= max_len);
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

    fn path(self: *Scan, word: Word, base: u32, write: bool) Error!void {
        assert(self.names.items.len <= max_len);
        assert(self.missing.items.len <= max_len);
        const pos = base + word.offset;
        if (!self.files) return self.reason("denied", pos);
        return self.private(word, base, if (write)
            .{ .write = self.access.write }
        else
            .{ .read = self.access.read });
    }

    // Check both operands without a volume lookup, even on a branch that might not run.
    fn private(self: *Scan, word: Word, base: u32, grants: volume.Access) Error!void {
        assert(self.names.items.len <= max_len);
        assert(self.missing.items.len <= max_len);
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
        if (equal(name, "ls")) {
            var dir = last;
            if (words.len == 1 or equal(last.text, ".")) dir.text = self.access.cwd;
            return self.path(dir, base, false);
        }
        if (words.len == 1) return;
        // The default root leaves the unused right unrestricted during this check.
        if (equal(name, "cp")) try self.private(words[1], base, .{ .read = self.access.read });
        if (equal(name, "mv")) try self.private(words[1], base, self.access);
        try self.private(last, base, .{ .write = self.access.write });
    }

    fn walk(self: *Scan, commands: []const Command) Error!void {
        assert(commands.len <= max_len);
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
                assert(depth != 0);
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
                    runtime.workspace(cmd.words[0].text)))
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
                if (r.op != .merge) try self.path(r.target, base, r.op != .read);
            }
            for (cmd.words) |w| if (w.unsupported) try self.reason(
                "unsupported-syntax",
                base + w.offset,
            );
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
        assert(args.len <= max_len);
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
        assert(name.len <= max_len);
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
            if (!registered(name)) {
                if (!contains(self.missing.items, name)) try self.missing.append(self.gpa, name);
                try self.reason("missing", pos);
            } else if (self.programs != null and !contains(self.programs.?, name)) {
                try self.reason("denied", pos);
            } else if (equal(name, "exit") or equal(name, ":")) {
                if (equal(name, "exit") and words.len > 2) try self.reason(
                    "unsupported-option",
                    pos,
                );
            } else {
                const args = try self.gpa.alloc(Bytes, words.len - 1);
                for (words[1..], args, 0..) |w, *arg, i| {
                    arg.* = w.text;
                    if (w.unquoted_expansion) try self.reason(
                        "unsupported-syntax",
                        base + w.offset,
                    );
                    if (w.dynamic and !w.unsupported and !(equal(name, "printf") and i > 0))
                        try self.reason("unknown", base + w.offset);
                }
                if (runtime.workspace(name)) try self.workspace(words, base);
                if (runtime.inputFile(name, args) != null)
                    try self.path(words[words.len - 1], base, false);
                if (equal(name, "cat")) for (words[1..]) |arg| {
                    if (!equal(arg.text, "-")) try self.path(arg, base, false);
                };
                if (!runtime.accepts(name, args)) try self.reason("unsupported-option", pos);
            }
            return null;
        }
        return null;
    }
};

/// One environment variable or other name and value pair.
pub const Entry = utils.Entry;

/// A command the shell does not implement, offered to the host with its exported variables.
pub const Call = interp.HostCall;

/// Answers commands the shell does not know. `command` returns null to report it missing.
pub const Host = interp.Host;

/// One shell process: the arguments after its name, as `sh ARGS` takes them, and its
/// environment, standard input and private files.
pub const Invocation = struct {
    argv: []const Bytes = &.{},
    /// The shell's own name, `$0` of a script read from standard input.
    name: Bytes = "sh",
    stdin: Bytes = "",
    env: []const Entry = &.{},
    tree: ?*volume.Volume = null,
    access: volume.Access = .{},
    fuel: u64,
    memory: u32,
    host: ?Host = null,
};

/// Runs a shell process to its end. Returned slices last until deinit.
pub fn process(allocator: Allocator, invocation: Invocation) Error!Execution {
    assert(invocation.fuel > 0);
    const result = interp.process(allocator, .{
        .argv = invocation.argv,
        .name = invocation.name,
        .stdin = invocation.stdin,
        .env = invocation.env,
        .tree = invocation.tree,
        .access = invocation.access,
        .fuel = invocation.fuel,
        .memory = invocation.memory,
        .host = invocation.host,
    }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Limit,
    };
    const total = result.stdout.len + result.stderr.len;
    const bytes = try allocator.alloc(u8, @max(total, 1));
    @memcpy(bytes[0..result.stdout.len], result.stdout);
    @memcpy(bytes[result.stdout.len..total], result.stderr);
    allocator.free(result.stdout);
    allocator.free(result.stderr);
    assert(total <= bytes.len);
    return .{
        .stdout = bytes[0..result.stdout.len],
        .stderr = bytes[result.stdout.len..total],
        .exit_code = result.status,
        .storage = .{ .allocator = allocator, .bytes = bytes },
    };
}
