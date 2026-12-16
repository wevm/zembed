//! Execute only admitted commands. Variables start empty and never reach host providers.
//! Single stages write directly. The kernel owns pipe endpoints and partial writes.
const std = @import("std");
const files = @import("files");
const utils = @import("utils");
const grammar = @import("parse.zig");
const pipeline = @import("pipeline.zig");
pub const Error = files.Error || utils.Error;
const Bytes = []const u8;
const Word = grammar.Word;
const Command = grammar.Command;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const capacity = 65536;

pub const Options = struct {
    source: Bytes,
    tree: ?*files.Volume = null,
    // SDKs pass the file grant separately from utility names, even during inspection.
    file_grant: ?bool = null,
    access: files.Access = .{},
    programs: ?[]const Bytes = null,
    fuel: u64,
    memory: u32,
};

pub noinline fn contains(names: []const Bytes, name: Bytes) bool {
    for (names) |entry| if (equal(entry, name)) return true;
    return false;
}

pub fn assignment(word: Word) ?Bytes {
    const end = std.mem.findScalar(u8, word.raw, '=') orelse return null;
    if (end == 0 or std.ascii.isDigit(word.raw[0])) return null;
    for (word.raw[0..end]) |c| if (c != '_' and !std.ascii.isAlphanumeric(c)) return null;
    return word.raw[0..end];
}

// Reject different lengths before entering the general byte comparison routine.
pub noinline fn equal(a: Bytes, b: Bytes) bool {
    return a.len == b.len and std.mem.eql(u8, a, b);
}

// Nano 3bd6e6f9, bin/nanocode-sim/src/workspacestack.rs:621-680. These commands
// use the volume namespace, which a stream or a delayed read cannot represent.
pub fn workspace(name: Bytes) bool {
    assert(name.len <= max_len);
    return contains(&.{ "cp", "ls", "mv", "rm", "touch", "truncate" }, name);
}

fn operand(path: Bytes) bool {
    assert(path.len <= max_len);
    return path.len != 0 and path[0] != '-';
}

pub noinline fn inputFile(name: Bytes, args: []const Bytes) ?Bytes {
    // Output arguments are data. Cat resolves each operand separately from stdin.
    if (args.len == 0 or equal(name, "echo") or equal(name, "printf") or equal(name, "cat"))
        return null;
    return utils.inputFile(name, args);
}

pub fn accepts(name: Bytes, args: []const Bytes) bool {
    assert(name.len <= max_len);
    assert(args.len <= max_len);
    if (equal(name, "ls")) return args.len == 0 or (args.len == 1 and
        (equal(args[0], ".") or std.mem.startsWith(u8, args[0], "/")));
    if (equal(name, "rm")) return args.len == 2 and equal(args[0], "-f") and operand(args[1]);
    if (equal(name, "touch")) return args.len == 1 and operand(args[0]);
    if (equal(name, "truncate")) return args.len == 3 and equal(args[0], "-s") and
        equal(args[1], "0") and operand(args[2]);
    if (equal(name, "cp") or equal(name, "mv")) return args.len == 2 and
        operand(args[0]) and operand(args[1]) and !equal(args[0], args[1]);
    return utils.supportsStream(name, args);
}

pub fn buffer(gpa: Allocator) Error![]u8 {
    const ptr = gpa.rawAlloc(capacity, .@"1", @returnAddress()) orelse return error.Limit;
    return ptr[0..capacity];
}

const Destination = union(enum) { stdout, stderr, file: Bytes };
pub const State = struct {
    gpa: Allocator,
    options: Options,
    fuel: u64,
    variables: std.StringHashMapUnmanaged(Bytes) = .empty,
    status: u8 = 0,
    stop: bool = false,
    out: std.Io.Writer,
    err: std.Io.Writer,
    stdout: []u8,
    stderr: []u8,
    scratch: []u8,

    pub fn charge(self: *State, n: u64) Error!void {
        assert(self.stdout.len <= max_len);
        assert(self.scratch.len <= max_len);
        if (n > self.fuel) return error.Limit;
        self.fuel -= n;
    }

    fn expand(self: *State, word: Word) Error!Bytes {
        assert(self.stdout.len <= max_len);
        assert(word.dynamic);
        const raw = word.raw;
        var quote: u8 = 0;
        var out: std.ArrayList(u8) = .empty;
        var i: u32 = 0;
        while (i < raw.len) {
            const c = raw[i];
            i += 1;
            if (c == quote) {
                quote = 0;
            } else if (quote == 0 and (c == '\'' or c == '"')) {
                quote = c;
            } else if (c == '\\' and quote != '\'' and i < raw.len and
                (quote == 0 or std.mem.findScalar(u8, "\"$`\\\n", raw[i]) != null))
            {
                if (raw[i] != '\n') try out.append(self.gpa, raw[i]);
                i += 1;
            } else if (c == '$' and quote != '\'' and i < raw.len) {
                const braced = raw[i] == '{';
                if (braced) i += 1;
                const start = i;
                var digits: [3]u8 = undefined;
                const value = if (i < raw.len and raw[i] == '?') blk: {
                    i += 1;
                    break :blk std.fmt.bufPrint(&digits, "{d}", .{self.status}) catch unreachable;
                } else blk: {
                    while (i < raw.len and
                        (std.ascii.isAlphanumeric(raw[i]) or raw[i] == '_')) i += 1;
                    if (start == i) break :blk "$";
                    assert(start != i);
                    break :blk self.variables.get(raw[start..i]) orelse "";
                };
                if (braced) i += 1;
                try self.charge(value.len);
                try out.appendSlice(self.gpa, value);
            } else try out.append(self.gpa, c);
            if (out.items.len > capacity) return error.Limit;
        }
        return out.items;
    }

    pub fn assign(self: *State, words: []const Word) Error!void {
        assert(self.stdout.len <= max_len);
        assert(words.len <= max_len);
        for (words) |w| {
            const key = assignment(w) orelse return error.Unsupported;
            const value = if (w.dynamic) try self.expand(w) else w.text;
            try self.variables.put(self.gpa, key, value[key.len + 1 ..]);
        }
    }

    pub fn stage(self: *State, cmd: Command, piped: bool) Error!pipeline.Stage {
        assert(self.stdout.len <= max_len);
        assert(self.scratch.len <= max_len);
        try self.charge(1);
        const redirects = try self.gpa.alloc(pipeline.Redirect, cmd.redirects.len);
        assert(redirects.len == cmd.redirects.len);
        for (cmd.redirects, redirects) |r, *dest| {
            dest.* = .{ .op = switch (r.op) {
                inline else => |op| @field(@FieldType(pipeline.Redirect, "op"), @tagName(op)),
            }, .path = r.target.text };
        }
        const words = cmd.words;
        if (words.len == 0 or assignment(words[0]) != null) {
            if (piped) return error.Unsupported;
            try self.assign(words);
            return .{ .name = ":", .args = &.{}, .redirects = redirects };
        }
        const name = words[0].text;
        if (self.options.programs) |names| if (!contains(names, name)) return error.Denied;
        if (piped and equal(name, "exit") and words.len == 1) {
            const status = try self.gpa.print("{d}", .{self.status});
            return .{
                .name = name,
                .args = try self.gpa.dupe(Bytes, &.{status}),
                .redirects = redirects,
            };
        }
        const args = try self.gpa.alloc(Bytes, words.len - 1);
        var expanded = false;
        for (args, words[1..]) |*arg, word| {
            arg.* = word.text;
            if (!word.dynamic) continue;
            expanded = true;
            arg.* = try self.expand(word);
        }
        if (piped and workspace(name)) return error.Unsupported;
        // Admission already checked the exact arguments of a literal command.
        if (expanded and !equal(name, "exit") and !equal(name, ":") and !accepts(name, args))
            return error.Unsupported;
        // The operand replaces stdin only after all explicit redirects have opened.
        if (inputFile(name, args)) |path| {
            const reads = try self.gpa.alloc(pipeline.Redirect, redirects.len + 1);
            @memcpy(reads[0..redirects.len], redirects);
            reads[redirects.len] = .{ .op = .read, .path = path };
            return .{
                .name = name,
                .args = args[0 .. args.len - 1],
                .redirects = reads,
                .input_name = path,
            };
        }
        return .{ .name = name, .args = args, .redirects = redirects };
    }

    fn file(self: *State, op: files.Operation, path: Bytes, data: Bytes) Error!Bytes {
        assert(path.len <= max_len);
        assert(data.len <= max_len);
        const tree = self.options.tree orelse return error.Denied;
        // `rm -f` ignores a missing file and refuses a directory, as unlink does.
        const flags: u32 = if (op == .remove) 1 | 2 else 0;
        var req: files.Request = .{ .op = op, .path = path, .a = data, .start = flags };
        if (op == .read) req.end = capacity + 1;
        const reply = try tree.apply(self.options.access, req);
        if (reply.status == .conflict and op == .put) {
            req.op = .overwrite;
            _ = try tree.apply(self.options.access, req);
        }
        if (reply.data.len > capacity) return error.Limit;
        assert(reply.data.len <= capacity);
        try self.charge(reply.data.len);
        return self.gpa.dupe(u8, reply.data);
    }

    pub fn send(self: *State, target: Destination, bytes: Bytes) Error!void {
        assert(self.stdout.len <= max_len);
        assert(bytes.len <= max_len);
        if (bytes.len == 0) return;
        try self.charge(bytes.len);
        switch (target) {
            .stdout => self.out.writeAll(bytes) catch return error.Limit,
            .stderr => self.err.writeAll(bytes) catch return error.Limit,
            .file => |path| _ = try self.file(.append, path, bytes),
        }
    }

    // The shell accepts directories only, unlike a direct job's single file operand.
    fn list(self: *State, args: []const Bytes, out: Destination) Error!void {
        assert(self.stdout.len <= max_len);
        assert(args.len <= max_len);
        const tree = self.options.tree orelse return error.Denied;
        const access = self.options.access;
        const dir = if (args.len == 0 or equal(args[0], ".")) access.cwd else args[0];
        try self.charge(tree.name_bytes);
        // The volume returns sorted names separated by NUL bytes.
        const reply = try tree.apply(access, .{ .op = .list, .path = dir });
        var w = std.Io.Writer.fixed(self.stdout);
        var names = std.mem.splitScalar(u8, reply.data, 0);
        if (reply.count != 0) while (names.next()) |name| {
            w.writeAll(name) catch return error.Limit;
            w.writeByte('\n') catch return error.Limit;
        };
        try self.send(out, w.buffered());
    }

    // Nano 3bd6e6f9, psh-utils/src/{cp,mv,touch,small}.rs. Only literal private files
    // participate. A copy reads one byte past the limit before it opens the destination.
    fn change(self: *State, name: Bytes, args: []const Bytes) Error!void {
        assert(args.len > 0);
        assert(args.len <= 3);
        const dest = args[args.len - 1];
        if (equal(name, "rm")) {
            _ = try self.file(.remove, dest, "");
        } else if (equal(name, "mv")) {
            _ = try self.file(.rename, args[0], dest);
        } else {
            const data = if (equal(name, "cp")) try self.file(.read, args[0], "") else "";
            _ = try self.file(if (equal(name, "touch")) .append else .put, dest, data);
        }
    }

    pub fn single(self: *State, call: pipeline.Stage) Error!void {
        assert(self.stdout.len <= max_len);
        assert(self.scratch.len <= max_len);
        var input: Bytes = "";
        var out: Destination = .stdout;
        var err: Destination = .stderr;
        for (call.redirects) |r| switch (r.op) {
            .merge => err = out,
            .read => input = try self.file(.read, r.path, ""),
            .write, .append, .err, .err_append => {
                const append = r.op == .append or r.op == .err_append;
                _ = try self.file(if (append) .append else .put, r.path, "");
                const dest = if (r.op == .err or r.op == .err_append) &err else &out;
                dest.* = .{ .file = r.path };
            },
        };
        if (equal(call.name, "exit")) {
            self.stop = true;
            if (call.args.len != 0)
                self.status = std.fmt.parseInt(u8, call.args[0], 10) catch 2;
            return;
        }
        self.status = 0;
        if (equal(call.name, ":")) return;
        if (equal(call.name, "ls")) return self.list(call.args, out);
        if (workspace(call.name)) return self.change(call.name, call.args);
        var entries: std.ArrayList(utils.Entry) = .empty;
        if (equal(call.name, "cat")) for (call.args) |path| {
            if (equal(path, "-")) continue;
            const data = try self.file(.read, path, "");
            try entries.append(self.gpa, .{ .name = path, .value = data });
            assert(entries.items.len > 0);
        };
        const result = try utils.runStream(call.name, .{
            .args = call.args,
            .input_name = call.input_name,
            .files = entries.items,
            .stdin = input,
            .stdout = self.stdout,
            .stderr = self.stderr,
            .scratch = self.scratch,
        });
        self.status = result.status;
        try self.send(out, result.stdout);
        try self.send(err, result.stderr);
    }
};

pub fn init(gpa: Allocator, options: Options) Error!State {
    return .{
        .gpa = gpa,
        .options = options,
        .fuel = options.fuel - options.source.len,
        .out = .fixed(try buffer(gpa)),
        .err = .fixed(try buffer(gpa)),
        .stdout = try buffer(gpa),
        .stderr = try buffer(gpa),
        .scratch = try buffer(gpa),
    };
}
