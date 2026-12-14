//! Whole-script discovery and admission. The inspector never receives a volume or host.
//! Unsupported compound forms still contribute names, but cannot dispatch a prefix.
const std = @import("std");
const utils = @import("utils");
const grammar = @import("parse.zig");
const admission = @import("admission.zig");
const runtime = @import("execute.zig");
const assignment = runtime.assignment;
const contains = runtime.contains;
const Bytes = []const u8;
const Names = []const Bytes;
const Allocator = std.mem.Allocator;
const Word = grammar.Word;
const Command = grammar.Command;
const assert = std.debug.assert;

pub const Error = runtime.Error || error{Syntax};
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
    var scan: Scan = .{ .gpa = gpa, .programs = options.programs };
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
    return contains(&.{
        ":",        "exit",     "cat",     "echo",      "env",       "false",     "printenv",  "printf", "true",
        "basename", "dirname",  "expr",    "factor",    "numfmt",    "seq",       "jq",        "sed",    "awk",
        "gawk",     "mawk",     "nawk",    "grep",      "egrep",     "fgrep",     "rg",        "sort",   "uniq",
        "wc",       "head",     "tail",    "cut",       "tr",        "rev",       "tac",       "nl",     "paste",
        "expand",   "unexpand", "fold",    "column",    "fmt",       "base32",    "base64",    "b2sum",  "cksum",
        "md5",      "md5sum",   "sha1sum", "sha224sum", "sha256sum", "sha384sum", "sha512sum", "shasum", "strings",
        "xxd",      "od",       "hexdump", "dd",        "gzip",      "gunzip",    "zcat",
    }, name);
}

fn equal(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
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
    const commands = try grammar.parse(gpa, options.source);
    var scan: Scan = .{ .gpa = gpa, .programs = options.programs };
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
            const output = try runtime.execute(gpa, commands, options);
            return .{
                .stdout = output.stdout,
                .stderr = output.stderr,
                .exit_code = output.status,
                .storage = storage,
            };
        },
    }
}

const Scan = struct {
    gpa: Allocator,
    programs: ?Names,
    names: std.ArrayList(Bytes) = .empty,
    missing: std.ArrayList(Bytes) = .empty,
    reasons: std.ArrayList(Reason) = .empty,
    functions: std.ArrayList(Bytes) = .empty,
    denied: bool = false,

    inline fn decide(scan: *Scan, commands: []const Command, comptime execute: bool) Error!admission.Decision {
        try scan.walk(commands);
        return admission.decide(scan.reasons.items.len == 0, scan.denied, execute);
    }

    fn reason(self: *Scan, code: Bytes, offset: u32) Error!void {
        if (equal(code, "denied")) self.denied = true;
        try self.reasons.append(self.gpa, .{ .code = code, .offset = offset });
    }

    fn walk(self: *Scan, commands: []const Command) Error!void {
        const Frame = struct {
            rest: []const Command,
            base: u32,
            functions: u32,
            visible: u32 = 0,
            piped: bool = false,
            literal: ?Word = null,
        };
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
                frames[depth] = .{
                    .rest = try grammar.parse(self.gpa, w.text),
                    .base = frame.base + w.offset + @as(u32, @intFromBool(w.raw.len > w.text.len)),
                    .functions = @intCast(self.functions.items.len),
                    .visible = @intCast(self.functions.items.len),
                };
                continue;
            }
            if (frame.rest.len == 0) {
                if (depth == 0) return;
                self.functions.shrinkRetainingCapacity(frame.functions);
                depth -= 1;
                continue;
            }
            const cmd = frame.rest[0];
            frame.rest = frame.rest[1..];
            const base = frame.base;
            if (cmd.new_scope) self.functions.shrinkRetainingCapacity(frame.functions);
            if ((frame.piped or cmd.next == .pipe) and
                (cmd.words.len == 0 or assignment(cmd.words[0]) != null))
                try self.reason("unsupported-syntax", base + cmd.offset);
            frame.piped = cmd.next == .pipe;
            if (cmd.unsupported) |offset| try self.reason("unsupported-syntax", base + offset);
            if (cmd.function) |name| {
                try self.functions.append(self.gpa, name);
                try self.reason("unsupported-syntax", base + cmd.offset);
            }
            for (cmd.redirects) |r| if (r.target.unsupported or r.target.dynamic) {
                try self.reason("unsupported-syntax", base + r.target.offset);
            };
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

    fn command(self: *Scan, cmd: Command, base: u32, visible: u32) Error!?Word {
        var words = cmd.words;
        while (words.len != 0 and assignment(words[0]) != null) words = words[1..];
        if (words.len != 0 and words.len < cmd.words.len)
            try self.reason("unsupported-syntax", base + cmd.offset);
        while (words.len != 0) {
            const first = words[0];
            const name = first.text;
            const pos = base + first.offset;
            if (first.dynamic) {
                try self.reason("dynamic", pos);
                return null;
            }
            try self.names.append(self.gpa, name);
            if (contains(self.functions.items[visible..], name)) return null;
            if (std.mem.findScalar(u8, name, '/') != null) {
                try self.reason("by-path", pos);
                return null;
            }
            if (equal(name, "sh") or equal(name, "bash")) {
                try self.reason("unsupported-syntax", pos);
                if (words.len >= 3 and equal(words[1].text, "-c") and !words[2].dynamic)
                    return words[2];
                try self.reason("unknown", pos);
                return null;
            }
            const wrapper = equal(name, "timeout") or equal(name, "gtimeout");
            if (wrapper or equal(name, "command") or (equal(name, "env") and words.len > 1)) {
                if (registered(name) and self.programs != null and !contains(self.programs.?, name))
                    try self.reason("denied", pos);
                try self.reason("unsupported-option", pos);
                words = words[1..];
                while (words.len != 0 and (assignment(words[0]) != null or
                    std.mem.startsWith(u8, words[0].text, "-")))
                {
                    const option = words[0].text;
                    words = words[1..];
                    if (equal(option, "--")) break;
                    if (words.len > 0 and contains(&.{ "-s", "-k", "--signal", "--kill-after", "-u" }, option))
                        words = words[1..];
                }
                if (wrapper and words.len != 0) words = words[1..];
                if (words.len == 0) try self.reason("unknown", pos);
                continue;
            }
            if (!registered(name)) {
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
                const file = @hasDecl(utils, "inputFile") and !equal(name, "cat") and
                    utils.inputFile(name, args) != null;
                if (file or !utils.supportsOptions(name, args)) try self.reason("unsupported-option", pos);
            }
            return null;
        }
        return null;
    }
};
