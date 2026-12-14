//! Exact unified hunks and SHA-1 blob IDs. Unlike nano 3bd6e6f9,
//! crates/patches/psh/crates/psh-utils/src/{patch,git/misc}.rs, never search for a
//! match, infer a target, keep partial edits or consult a repository.
const std = @import("std");
const c = @import("context.zig");
const assert = std.debug.assert;
const Bytes = []const u8;
pub const names = [_]Bytes{ "git", "patch" };

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    if (eq(name, "git")) {
        return args.len == 2 and eq(args[0], "hash-object") and eq(args[1], "--stdin");
    }
    if (!eq(name, "patch") or args.len != 1) return false;
    const path = args[0];
    return path.len != 0 and path[0] != '-' and !eq(path, "/dev/null") and
        std.mem.findAny(u8, path, "\x00\r\n\t") == null;
}

fn hashObject(ctx: c.Context) c.Error!u8 {
    assert(ctx.out.end <= ctx.out.buffer.len);
    if (ctx.out.buffer.len - ctx.out.end < 41) return error.Limit;
    var header: [26]u8 = undefined;
    var hash = std.crypto.hash.Sha1.init(.{});
    hash.update(std.fmt.bufPrint(&header, "blob {d}\x00", .{ctx.stdin.len}) catch unreachable);
    hash.update(ctx.stdin);
    var id: [20]u8 = undefined;
    hash.final(&id);
    const before = ctx.out.end;
    try ctx.out.print("{x}\n", .{&id});
    assert(ctx.out.end - before == 41);
    return 0;
}

fn line(rest: *Bytes) !Bytes {
    const end = std.mem.findScalar(u8, rest.*, '\n') orelse return error.Unsupported;
    const text = rest.*[0 .. end + 1];
    rest.* = rest.*[text.len..];
    assert(text.len > 0);
    assert(text[end] == '\n');
    return text;
}

fn label(rest: *Bytes, prefix: Bytes) !Bytes {
    assert(prefix.len == 4);
    assert(prefix[3] == ' ');
    const text = try line(rest);
    if (!std.mem.startsWith(u8, text, prefix)) return error.Unsupported;
    return std.mem.sliceTo(text[prefix.len .. text.len - 1], '\t');
}

fn decimal(text: Bytes) !u32 {
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.Unsupported;
    return std.fmt.parseInt(u32, text, 10) catch error.Unsupported;
}

const Range = struct { before: u32, count: u32 };

fn range(text: Bytes, sign: u8) !Range {
    assert(sign == '-' or sign == '+');
    if (text.len < 2 or text[0] != sign) return error.Unsupported;
    const comma = std.mem.findScalar(u8, text, ',') orelse text.len;
    assert(comma > 0);
    const start = try decimal(text[1..comma]);
    const count = if (comma == text.len) 1 else try decimal(text[comma + 1 ..]);
    if (count != 0 and start == 0) return error.Unsupported;
    return .{ .before = if (count == 0) start else start - 1, .count = count };
}

const Edit = struct {
    source: Bytes,
    input: Bytes,
    dest: ?[]u8,
    size: u32 = 0,
    old_lines: u32 = 0,
    new_lines: u32 = 0,
    closed: bool = false,

    fn emit(self: *Edit, data: Bytes) !void {
        if (self.closed or data.len == 0) return error.Unsupported;
        if (data.len > std.math.maxInt(u32) - self.size) return error.Limit;
        const end = self.size + @as(u32, @intCast(data.len));
        if (self.dest) |dest| {
            assert(end <= dest.len);
            @memcpy(dest[self.size..end], data);
        }
        self.size = end;
        self.closed = data[data.len - 1] != '\n';
        self.new_lines += 1;
        assert(self.new_lines <= self.size);
    }

    fn hunk(self: *Edit) !void {
        const header = try line(&self.input);
        var fields = std.mem.splitScalar(u8, header[0 .. header.len - 1], ' ');
        if (!eq(fields.first(), "@@")) return error.Unsupported;
        const old = try range(fields.next() orelse return error.Unsupported, '-');
        const new = try range(fields.next() orelse return error.Unsupported, '+');
        if (!eq(fields.next() orelse return error.Unsupported, "@@")) return error.Unsupported;
        if (old.before < self.old_lines) return error.Unsupported;
        while (self.old_lines < old.before) : (self.old_lines += 1) {
            try self.emit(line(&self.source) catch return error.Mismatch);
        }
        assert(self.old_lines == old.before);
        if (self.new_lines != new.before) return error.Unsupported;

        var remove = old.count;
        var add = new.count;
        var changed = false;
        while (remove != 0 or add != 0) {
            const record = try line(&self.input);
            const mark = record[0];
            if (mark != ' ' and mark != '+' and mark != '-') return error.Unsupported;
            changed = changed or mark != ' ';
            var data = record[1..];
            const marker = "\\ No newline at end of file\n";
            if (std.mem.startsWith(u8, self.input, marker)) {
                self.input = self.input[marker.len..];
                data = data[0 .. data.len - 1];
                if (data.len == 0) return error.Unsupported;
            }
            if (mark != '+') {
                if (remove == 0) return error.Unsupported;
                if (!std.mem.startsWith(u8, self.source, data)) return error.Mismatch;
                if (data[data.len - 1] != '\n' and data.len != self.source.len)
                    return error.Mismatch;
                self.source = self.source[data.len..];
                self.old_lines += 1;
                remove -= 1;
            }
            if (mark != '-') {
                if (add == 0) return error.Unsupported;
                try self.emit(data);
                add -= 1;
            }
        }
        if (!changed) return error.Unsupported;
        assert(self.old_lines - old.before == old.count);
        assert(self.new_lines - new.before == new.count);
    }

    fn apply(self: *Edit) !u32 {
        assert(self.size == 0);
        assert(self.old_lines == 0);
        assert(self.new_lines == 0);
        if (self.input.len == 0) return error.Unsupported;
        while (self.input.len != 0) try self.hunk();
        if (self.source.len != 0) try self.emit(self.source);
        return self.size;
    }
};

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    if (!accepts(name, ctx.args)) return error.Unsupported;
    if (eq(name, "git")) return hashObject(ctx);
    const path = ctx.args[0];
    const source = for (ctx.files) |file| {
        if (eq(file.name, path)) break file.value;
    } else return error.Denied;
    const target = for (ctx.targets) |item| {
        if (eq(item.name, path)) break item;
    } else return error.Denied;
    const size = target.length.* orelse return 1;
    if (size > target.buffer.len) return error.Limit;
    if (!eq(source, target.buffer[0..size])) return 1;

    var input = ctx.stdin;
    const from = try label(&input, "--- ");
    const to = try label(&input, "+++ ");
    const git = std.mem.startsWith(u8, from, "a/") and std.mem.startsWith(u8, to, "b/");
    if (!(eq(from, path) and eq(to, path)) and
        !(git and eq(from[2..], path) and eq(to[2..], path))) return error.Unsupported;

    // Disjoint, stable inputs make the second pass infallible, even with no scratch.
    var check: Edit = .{ .source = source, .input = input, .dest = null };
    const length = check.apply() catch |failure| switch (failure) {
        error.Mismatch => return 1,
        else => |err| return err,
    };
    assert(check.input.len == 0);
    if (length > target.buffer.len) return error.Limit;
    assert(ctx.out.end <= ctx.out.buffer.len);
    const room = ctx.out.buffer.len - ctx.out.end;
    if (room < path.len or room - path.len < "patching file \n".len) return error.Limit;
    try ctx.out.print("patching file {s}\n", .{path});
    var commit: Edit = .{ .source = source, .input = input, .dest = target.buffer };
    target.length.* = commit.apply() catch unreachable;
    assert(target.length.* == length);
    return 0;
}
