//! The `find` command, as GNU findutils 4.10 behaves: start paths, the expression of tests,
//! actions and operators, and the options that bound the walk. GNU find manual, "Finding
//! Files".
//!
//! The expression parses once into a tree with an operator stack, and each file walks the
//! tree with an explicit stack, so neither step recurses. Tests of modes, times and links
//! read the volume's metadata, and `-P`, `-H` and `-L` choose which links the walk follows.
//! The volume keeps no inode numbers, so `-inum` and `-samefile` are false. An expression with
//! `-exec` or `-execdir` becomes a shell script that runs in a subshell, one line per file,
//! where every test the volume decides is already `true` or `false`.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const interp = @import("interp.zig");
const regex = @import("regex.zig");
const glob = @import("glob.zig");
const meta = @import("meta.zig");
const builtins = @import("builtins.zig");
const files = @import("files");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The most entries one walk visits.
const max_entries = 1 << 20;

const Op = enum {
    @"and",
    @"or",
    not,
    comma,
    name,
    iname,
    path,
    ipath,
    regex,
    type,
    empty,
    size,
    true,
    false,
    prune,
    print,
    print0,
    printf,
    delete,
    quit,
    exec,
    execdir,
    time,
    newer,
    perm,
    links,
    uid,
    gid,
    lname,
    executable,
    xtype,
};

const Node = struct {
    op: Op,
    l: u32 = 0,
    r: u32 = 0,
    text: Bytes = "",
    argv: []const Bytes = &.{},
    batch: bool = false,
    pattern: ?glob.Pattern = null,
    re: ?regex.Regex = null,
    size: u64 = 0,
    unit: u64 = 1,
    sign: u8 = '=',
    /// The index of an `-exec ... +` node's list in `Find.batches`.
    slot: u32 = 0,
    /// The time a `-newer` test compares with, in nanoseconds.
    when: i64 = 0,
    /// The time a test reads: `a`, `c` or `m`.
    field: u8 = 'm',
};

const Token = union(enum) { node: u32, open, close, not, binary: Op };

/// One file the walk reaches: the path find prints, its depth below the start path, and
/// its metadata. `link` holds for a symbolic link the walk does not follow.
const File = struct {
    path: Bytes,
    start: Bytes,
    depth: u32,
    dir: bool,
    size: u64,
    meta: files.Meta = .{},
    link: bool = false,
};

const Find = struct {
    sh: *Shell,
    a: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    root: ?u32 = null,
    maxdepth: ?u32 = null,
    mindepth: u32 = 0,
    depth_first: bool = false,
    extended: bool = false,
    script: ?std.ArrayList(u8) = null,
    batches: std.ArrayList(std.ArrayList(Bytes)) = .empty,
    out: std.ArrayList(u8) = .empty,
    status: u8 = 0,
    quit: bool = false,
    pruned: bool = false,
    stack: []Frame = &.{},
    /// Which links the walk follows: `P` none, `H` the start paths, `L` every one.
    follow: u8 = 'P',
    now: i64 = 0,
    /// Whether the kinds a listing reports answer every test, so the walk stats no child.
    kinds: bool = false,
};

const Frame = struct { n: u32, stage: u8 };

fn fail(f: *Find, comptime fmt: []const u8, args: anytype) u8 {
    const text = f.a.print("find: " ++ fmt ++ "\n", args) catch return 1;
    f.sh.write(2, text) catch {};
    assert(text.len > 6);
    assert(std.mem.startsWith(u8, text, "find: "));
    return 1;
}

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

/// Runs `find`. Returns null when its `-exec` script runs as frames on the shell.
pub fn find(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var f: Find = .{ .sh = sh, .a = sh.alloc(), .now = sh.clockNow() };
    var k: u32 = 1;
    while (k < argv.len and argv[k].len == 2 and argv[k][0] == '-' and
        std.mem.findScalar(u8, "HLPE", argv[k][1]) != null) : (k += 1)
    {
        // BSD's -E selects extended expressions, as the BSD goldens record.
        if (argv[k][1] == 'E') f.extended = true else f.follow = argv[k][1];
    }
    var paths: std.ArrayList(Bytes) = .empty;
    while (k < argv.len and !startsExpression(argv[k])) : (k += 1) try paths.append(f.a, argv[k]);
    if (paths.items.len == 0) try paths.append(f.a, ".");
    if (try parse(&f, argv[k..])) |status| return status;
    f.kinds = f.follow != 'L' and !needsStat(&f);
    if (f.script != null) try f.script.?.appendSlice(f.a, "( __find_status=0\n");
    f.stack = try f.a.alloc(Frame, f.nodes.items.len + 1);
    for (paths.items) |p| {
        if (f.quit) break;
        try walk(&f, p);
    }
    try sh.write(1, f.out.items);
    if (f.script) |*s| {
        try finishBatches(&f, s);
        try s.print(f.a, "exit $(( __find_status | {d} )) )\n", .{f.status});
        try sh.pushProgram(s.items, .eval);
        return null;
    }
    return f.status;
}

fn startsExpression(arg: Bytes) bool {
    assert(arg.len <= max_len);
    if (arg.len == 0) return false;
    assert(arg.len != 0);
    if (eql(arg, "(") or eql(arg, "!") or eql(arg, ")") or eql(arg, ",")) return true;
    return arg[0] == '-' and arg.len > 1;
}

const options_with_value = std.StaticStringMap(void).initComptime(.{
    .{"-maxdepth"}, .{"-mindepth"}, .{"-regextype"},
});

const options_alone = std.StaticStringMap(void).initComptime(.{
    .{"-depth"},  .{"-d"},      .{"-noleaf"},              .{"-xdev"},
    .{"-mount"},  .{"-follow"}, .{"-ignore_readdir_race"}, .{"-noignore_readdir_race"},
    .{"-nowarn"}, .{"-warn"},   .{"-daystart"},
});

const leaves = std.StaticStringMap(Op).initComptime(.{
    .{ "-empty", .empty },           .{ "-true", .true },     .{ "-false", .false },
    .{ "-prune", .prune },           .{ "-print", .print },   .{ "-print0", .print0 },
    .{ "-delete", .delete },         .{ "-quit", .quit },     .{ "-nouser", .false },
    .{ "-nogroup", .false },         .{ "-readable", .true }, .{ "-writable", .true },
    .{ "-executable", .executable }, .{ "-ls", .print },
});

const with_value = std.StaticStringMap(Op).initComptime(.{
    .{ "-name", .name },      .{ "-iname", .iname },    .{ "-path", .path },
    .{ "-wholename", .path }, .{ "-ipath", .ipath },    .{ "-iwholename", .ipath },
    .{ "-regex", .regex },    .{ "-iregex", .regex },   .{ "-type", .type },
    .{ "-xtype", .xtype },    .{ "-size", .size },      .{ "-printf", .printf },
    .{ "-newer", .newer },    .{ "-anewer", .newer },   .{ "-cnewer", .newer },
    .{ "-mtime", .time },     .{ "-mmin", .time },      .{ "-atime", .time },
    .{ "-amin", .time },      .{ "-ctime", .time },     .{ "-cmin", .time },
    .{ "-perm", .perm },      .{ "-user", .uid },       .{ "-group", .gid },
    .{ "-uid", .uid },        .{ "-gid", .gid },        .{ "-links", .links },
    .{ "-inum", .false },     .{ "-samefile", .false }, .{ "-lname", .lname },
    .{ "-ilname", .lname },   .{ "-used", .false },     .{ "-newermt", .false },
});

/// Parses the expression into `f.nodes`. Returns a status when it is not valid.
fn parse(f: *Find, args: []const Bytes) Error!?u8 {
    assert(f.nodes.items.len == 0);
    var tokens: std.ArrayList(Token) = .empty;
    var k: u32 = 0;
    var actions = false;
    while (k < args.len) {
        const arg = args[k];
        k += 1;
        if (options_alone.has(arg)) {
            if (eql(arg, "-depth") or eql(arg, "-d")) f.depth_first = true;
            if (eql(arg, "-follow")) f.follow = 'L';
            continue;
        }
        if (options_with_value.has(arg)) {
            if (k >= args.len) return fail(f, "missing argument to `{s}'", .{arg});
            if (try option(f, arg, args[k])) |status| return status;
            k += 1;
            continue;
        }
        const token = (try word(f, args, &k, arg)) orelse return 1;
        if (token == .node) {
            switch (f.nodes.items[token.node].op) {
                .print, .print0, .printf, .delete, .quit, .exec, .execdir => actions = true,
                else => {},
            }
        }
        const implicit = tokens.items.len > 0 and (token == .node or token == .open or
            token == .not) and switch (tokens.getLast()) {
            .node, .close => true,
            else => false,
        };
        if (implicit) try tokens.append(f.a, .{ .binary = .@"and" });
        try tokens.append(f.a, token);
        assert(tokens.items.len > 0);
    }
    if (tokens.items.len > 0) if (try build(f, tokens.items)) |status| return status;
    if (!actions) {
        const print = try add(f, .{ .op = .print });
        f.root = if (f.root) |r| try add(f, .{ .op = .@"and", .l = r, .r = print }) else print;
    }
    assert(f.root != null);
    return null;
}

fn add(f: *Find, node: Node) Error!u32 {
    assert(f.nodes.items.len < std.math.maxInt(u32));
    try f.nodes.append(f.a, node);
    if (node.op == .exec or node.op == .execdir) {
        if (f.script == null) f.script = .empty;
        f.nodes.items[f.nodes.items.len - 1].slot = @intCast(f.batches.items.len);
        try f.batches.append(f.a, .empty);
    }
    assert(f.batches.items.len <= f.nodes.items.len);
    return @intCast(f.nodes.items.len - 1);
}

fn option(f: *Find, name: Bytes, value: Bytes) Error!?u8 {
    assert(name.len > 1);
    assert(name[0] == '-');
    if (eql(name, "-regextype")) {
        f.extended = !eql(value, "emacs") and !eql(value, "posix-basic") and
            !eql(value, "grep") and !eql(value, "sed");
        return null;
    }
    const expected = "Expected a positive decimal integer argument to {s}, " ++
        "but got \u{2018}{s}\u{2019}";
    const n = std.fmt.parseInt(u32, value, 10) catch return fail(f, expected, .{ name, value });
    if (eql(name, "-maxdepth")) f.maxdepth = n else f.mindepth = n;
    return null;
}

/// Reads one word of the expression and the arguments it takes.
fn word(f: *Find, args: []const Bytes, k: *u32, arg: Bytes) Error!?Token {
    assert(args.len <= max_len);
    assert(k.* <= args.len);
    if (eql(arg, "(")) return .open;
    if (eql(arg, ")")) return .close;
    if (eql(arg, "!") or eql(arg, "-not")) return .not;
    if (eql(arg, "-a") or eql(arg, "-and")) return .{ .binary = .@"and" };
    if (eql(arg, "-o") or eql(arg, "-or")) return .{ .binary = .@"or" };
    if (eql(arg, ",")) return .{ .binary = .comma };
    if (leaves.get(arg)) |op| {
        if (op == .delete) f.depth_first = true;
        return .{ .node = try add(f, .{ .op = op }) };
    }
    if (with_value.get(arg)) |op| {
        if (k.* >= args.len) return missing(f, arg);
        const value = args[k.*];
        k.* += 1;
        const node = (try leaf(f, op, arg, value)) orelse return null;
        return .{ .node = try add(f, node) };
    }
    if (eql(arg, "-exec") or eql(arg, "-execdir") or eql(arg, "-ok") or eql(arg, "-okdir")) {
        const start = k.*;
        while (k.* < args.len) : (k.* += 1) {
            const end = eql(args[k.*], ";") or
                (eql(args[k.*], "+") and k.* > start and eql(args[k.* - 1], "{}"));
            if (!end) continue;
            const batch = eql(args[k.*], "+");
            k.* += 1;
            if (k.* - 1 == start) return missing(f, arg);
            const op: Op = if (std.mem.endsWith(u8, arg, "dir")) .execdir else .exec;
            const argv = args[start .. k.* - 1];
            assert(argv.len <= args.len);
            return .{ .node = try add(f, .{ .op = op, .argv = argv, .batch = batch }) };
        }
        return missing(f, arg);
    }
    if (arg.len > 1 and arg[0] == '-') {
        _ = fail(f, "unknown predicate `{s}'", .{arg});
        return null;
    }
    _ = fail(f, "paths must precede expression: `{s}'", .{arg});
    if (k.* >= 3 and with_value.has(args[k.* - 3]))
        _ = fail(f, "possible unquoted pattern after predicate `{s}'?", .{args[k.* - 3]});
    return null;
}

fn missing(f: *Find, arg: Bytes) ?Token {
    assert(f.nodes.items.len <= max_len);
    assert(arg.len <= max_len);
    _ = fail(f, "missing argument to `{s}'", .{arg});
    return null;
}

/// Builds the node of a test that takes a value. Returns null after an error.
fn leaf(f: *Find, op: Op, arg: Bytes, value: Bytes) Error!?Node {
    assert(arg.len > 1);
    var node: Node = .{ .op = op, .text = value };
    switch (op) {
        .name, .iname, .path, .ipath => node.pattern = glob.compile(
            f.a,
            value,
            null,
            false,
        ) catch return null,
        .lname => {
            node.pattern = glob.compile(f.a, value, null, false) catch return null;
            if (eql(arg, "-ilname")) node.field = 'i';
        },
        .regex => {
            const fold = eql(arg, "-iregex");
            const src = if (f.extended) value else try regex.fromBasic(f.a, value);
            const whole = try f.a.print("^({s})$", .{src});
            node.re = regex.compile(f.a, whole, fold) catch {
                _ = fail(f, "Invalid regular expression", .{});
                return null;
            };
        },
        .time, .links, .uid, .gid, .newer, .perm => return metaArg(f, &node, arg, value),
        .type, .xtype => {
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |t| {
                if (t.len == 1 and std.mem.findScalar(u8, "bcdpflsD", t[0]) != null) continue;
                _ = fail(f, "Unknown argument to {s}: {s}", .{ arg, value });
                return null;
            }
        },
        .size => if (!sizeArg(&node, value)) {
            _ = fail(f, "invalid -size type `{s}'", .{value});
            return null;
        },
        else => {},
    }
    assert(node.op == op);
    return node;
}

/// Reads the value of a test of metadata: a number with an optional sign, a reference
/// file, a mode, or an owner. Returns null after an error.
fn metaArg(f: *Find, node: *Node, arg: Bytes, value: Bytes) Error!?Node {
    assert(arg.len > 1);
    assert(node.text.len == value.len);
    switch (node.op) {
        .newer => {
            node.field = if (arg[1] == 'n') 'm' else arg[1];
            const st = f.sh.stat(f.a, value) orelse {
                f.status = fail(f, "\u{2018}{s}\u{2019}: No such file or directory", .{value});
                return null;
            };
            node.when = st.meta.mtime;
            return node.*;
        },
        .perm => {
            const kind = if (value.len > 0) value[0] else '=';
            node.sign = if (kind == '-' or kind == '/' or kind == '+') kind else '=';
            const text = if (node.sign == '=') value else value[1..];
            const mode = meta.parseMode(text, 0, 0, false) orelse {
                _ = fail(f, "invalid mode \u{2018}{s}\u{2019}", .{value});
                return null;
            };
            node.size = mode;
            return node.*;
        },
        else => {},
    }
    var v = value;
    if (v.len > 0 and (v[0] == '+' or v[0] == '-')) {
        node.sign = v[0];
        v = v[1..];
    }
    if (node.op == .time) {
        node.field = arg[1];
        node.unit = if (std.mem.endsWith(u8, arg, "min")) 60 else 86400;
    }
    const owner = eql(arg, "-user") or eql(arg, "-group");
    if (owner and eql(v, "root")) v = "0";
    node.size = std.fmt.parseInt(u64, v, 10) catch {
        if (owner) {
            const what = if (node.op == .uid) "user" else "group";
            _ = fail(f, "\u{2018}{s}\u{2019} is not the name of a known {s}", .{ value, what });
        } else _ = fail(f, "invalid argument `{s}' to `{s}'", .{ value, arg });
        return null;
    };
    return node.*;
}

fn sizeArg(node: *Node, value: Bytes) bool {
    assert(value.len <= max_len);
    assert(node.op == .size);
    var v = value;
    if (v.len > 0 and (v[0] == '+' or v[0] == '-')) {
        node.sign = v[0];
        v = v[1..];
    }
    node.unit = 512;
    if (v.len > 0 and !std.ascii.isDigit(v[v.len - 1])) {
        node.unit = switch (v[v.len - 1]) {
            'c' => 1,
            'w' => 2,
            'b' => 512,
            'k' => 1024,
            'M' => 1 << 20,
            'G' => 1 << 30,
            else => return false,
        };
        v = v[0 .. v.len - 1];
    }
    node.size = std.fmt.parseInt(u64, v, 10) catch return false;
    return true;
}

const Prev = enum { none, operand, binary, open, not };

fn precedence(t: Token) u8 {
    return switch (t) {
        .not => 4,
        .binary => |op| switch (op) {
            .@"and" => 3,
            .@"or" => 2,
            else => 1,
        },
        else => 0,
    };
}

fn opName(op: Op) Bytes {
    return switch (op) {
        .@"and" => "-a",
        .@"or" => "-o",
        else => ",",
    };
}

/// Builds the tree from infix tokens with an operator stack, as a shunting yard does.
fn build(f: *Find, tokens: []const Token) Error!?u8 {
    assert(tokens.len > 0);
    var ops: std.ArrayList(Token) = .empty;
    var vals: std.ArrayList(u32) = .empty;
    var prev: Prev = .none;
    const invalid = "invalid expression; ";
    for (tokens) |t| switch (t) {
        .node => |n| {
            try vals.append(f.a, n);
            assert(vals.items.len > 0);
            prev = .operand;
        },
        .open, .not => {
            try ops.append(f.a, t);
            prev = if (t == .open) .open else .not;
        },
        .close => {
            if (prev == .binary or prev == .not)
                return fail(f, invalid ++ "expected an expression before ')'.", .{});
            if (prev == .open) return fail(f, invalid ++ "empty parentheses are not allowed.", .{});
            while (ops.items.len > 0 and ops.getLast() != .open) try reduce(f, &ops, &vals);
            if (ops.items.len == 0) return fail(f, "you have too many ')'", .{});
            _ = ops.pop();
            prev = .operand;
        },
        .binary => |op| {
            if (prev != .operand) return fail(f, invalid ++
                "you have used a binary operator '{s}' with nothing before it.", .{opName(op)});
            while (ops.items.len > 0 and ops.getLast() != .open and
                precedence(ops.getLast()) >= precedence(t)) try reduce(f, &ops, &vals);
            try ops.append(f.a, t);
            prev = .binary;
        },
    };
    if (prev != .operand) return fail(f, invalid ++ "expected an expression at the end.", .{});
    while (ops.items.len > 0) {
        if (ops.getLast() == .open) return fail(f, invalid ++
            "I was expecting to find a ')' somewhere but did not see one.", .{});
        try reduce(f, &ops, &vals);
    }
    assert(vals.items.len == 1);
    f.root = vals.items[0];
    return null;
}

fn reduce(f: *Find, ops: *std.ArrayList(Token), vals: *std.ArrayList(u32)) Error!void {
    const t = ops.pop().?;
    assert(t != .open);
    assert(vals.items.len > 0);
    const r = vals.pop().?;
    if (t == .not) return vals.append(f.a, try add(f, .{ .op = .not, .l = r }));
    const l = vals.pop().?;
    try vals.append(f.a, try add(f, .{ .op = t.binary, .l = l, .r = r }));
}

fn join(f: *Find, dir: Bytes, name: Bytes) Error!Bytes {
    assert(name.len > 0);
    assert(dir.len > 0);
    if (dir[dir.len - 1] == '/') return f.a.print("{s}{s}", .{ dir, name });
    return f.a.print("{s}/{s}", .{ dir, name });
}

const Entry = struct { file: File, done: bool = false };

/// Whether a test reads more of a file than its kind, as GNU find stats a file only for
/// such a test, and otherwise takes the type its directory entry reports.
fn needsStat(f: *const Find) bool {
    assert(f.nodes.items.len <= max_len);
    for (f.nodes.items) |node| switch (node.op) {
        .empty, .size, .printf, .time, .newer, .perm, .links, .uid, .gid, .executable => {
            return true;
        },
        else => {},
    };
    return false;
}

/// A child's entry from the kind its directory's listing reports, with no stat. Null for a
/// kind the listing leaves unknown.
fn fileOfKind(path: Bytes, start: Bytes, depth: u32, kind: u8) ?File {
    assert(path.len > 0);
    assert(depth > 0);
    const mode: u32 = switch (kind) {
        'd' => files.mode_directory,
        'l' => files.mode_link,
        'p' => files.mode_fifo,
        'f' => files.mode_file,
        else => return null,
    };
    return .{
        .path = path,
        .start = start,
        .depth = depth,
        .dir = kind == 'd',
        .size = 0,
        .meta = .{ .mode = mode },
        .link = kind == 'l',
    };
}

/// Reads one file's entry: through a link where the walk follows it, and the link itself
/// where it does not or where the link dangles.
fn fileAt(f: *Find, path: Bytes, start: Bytes, depth: u32) ?File {
    assert(path.len > 0);
    assert(start.len > 0);
    const follow = f.follow == 'L' or (f.follow == 'H' and depth == 0);
    const followed = if (follow) f.sh.stat(f.a, path) else null;
    const st = followed orelse f.sh.lstat(f.a, path) orelse return null;
    const link = meta.isLink(st.meta.mode) and followed == null;
    return .{
        .path = path,
        .start = start,
        .depth = depth,
        .dir = st.whole and !link,
        .size = st.count,
        .meta = st.meta,
        .link = link,
    };
}

/// Walks one start path, depth first, children in sorted order.
fn walk(f: *Find, start: Bytes) Error!void {
    assert(start.len <= max_len);
    // An empty name names no file, as GNU find reports it.
    const found = if (start.len > 0) fileAt(f, start, start, 0) else null;
    const top = found orelse {
        f.status = fail(f, "\u{2018}{s}\u{2019}: No such file or directory", .{start});
        return;
    };
    var stack: std.ArrayList(Entry) = .empty;
    try stack.append(f.a, .{ .file = top });
    assert(stack.items.len > 0);
    for (0..max_entries) |_| {
        const e = stack.pop() orelse return;
        if (f.quit) return;
        if (e.done) {
            try visit(f, e.file);
            continue;
        }
        const descend = e.file.dir and (f.maxdepth == null or e.file.depth < f.maxdepth.?);
        if (!f.depth_first) {
            try visit(f, e.file);
            if (f.pruned or !descend) continue;
        } else if (descend) {
            try stack.append(f.a, .{ .file = e.file, .done = true });
        } else {
            try visit(f, e.file);
            continue;
        }
        const names = try f.sh.listKinds(f.a, e.file.path);
        var k = names.len;
        while (k > 0) {
            k -= 1;
            const path = try join(f, e.file.path, names[k].name);
            const depth = e.file.depth + 1;
            const typed = if (f.kinds) fileOfKind(path, start, depth, names[k].kind) else null;
            const child = typed orelse fileAt(f, path, start, depth) orelse continue;
            if (child.dir and f.follow == 'L' and try looped(f, child)) continue;
            try stack.append(f.a, .{ .file = child });
        }
    }
    return error.Limit;
}

/// Whether a directory reached through a link is one of its own ancestors, as GNU find
/// reports a file system loop under `-L`.
fn looped(f: *Find, file: File) Error!bool {
    assert(file.dir);
    assert(file.depth > 0);
    const l = f.sh.lstat(f.a, file.path) orelse return false;
    if (!meta.isLink(l.meta.mode)) return false;
    const real = switch (try meta.canonical(f.sh, file.path, .all, true)) {
        .path => |p| p,
        .err => return false,
    };
    var up = dirName(file.path);
    for (0..file.depth) |_| {
        const r = switch (try meta.canonical(f.sh, up, .all, true)) {
            .path => |p| p,
            .err => return false,
        };
        if (eql(r, real)) {
            f.status = fail(f, "File system loop detected; \u{2018}{s}\u{2019} is part of " ++
                "the same file system loop as \u{2018}{s}\u{2019}.", .{ file.path, up });
            return true;
        }
        if (eql(up, file.start)) break;
        up = dirName(up);
    }
    return false;
}

fn visit(f: *Find, file: File) Error!void {
    assert(file.path.len > 0);
    f.pruned = false;
    if (file.depth < f.mindepth) return;
    if (f.maxdepth) |m| if (file.depth > m) return;
    _ = try evaluate(f, file);
    if (f.script) |*s| {
        try emit(f, file, s);
        try s.append(f.a, '\n');
    }
    assert(f.root != null);
}

/// Walks the tree for one file with short circuits. With a script, actions other than
/// `-prune`, `-delete` and `-quit` wait for the script, and `-exec` counts as true.
fn evaluate(f: *Find, file: File) Error!bool {
    assert(f.nodes.items.len <= max_len);
    assert(f.out.items.len <= max_len);
    var depth: u32 = 1;
    var result = false;
    f.stack[0] = .{ .n = f.root.?, .stage = 0 };
    for (0..f.nodes.items.len * 3 + 2) |_| {
        if (depth == 0) return result;
        assert(depth != 0);
        const top = &f.stack[depth - 1];
        const node = f.nodes.items[top.n];
        switch (node.op) {
            .@"and", .@"or", .comma, .not => {
                const done = switch (top.stage) {
                    0 => false,
                    1 => node.op == .not or (node.op == .@"and" and !result) or
                        (node.op == .@"or" and result),
                    else => true,
                };
                if (done) {
                    if (node.op == .not) result = !result;
                    depth -= 1;
                    continue;
                }
                top.stage += 1;
                f.stack[depth] = .{ .n = if (top.stage == 1) node.l else node.r, .stage = 0 };
                depth += 1;
            },
            else => {
                result = try test_(f, node, file);
                depth -= 1;
            },
        }
    }
    unreachable;
}

/// The last component of a path, as `-name` and `%f` read it.
fn baseName(path: Bytes) Bytes {
    assert(path.len <= max_len);
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    const trimmed = path[0..end];
    assert(trimmed.len <= path.len);
    if (eql(trimmed, "/")) return trimmed;
    const slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return trimmed;
    return trimmed[slash + 1 ..];
}

/// The directory part of a path, as `%h` prints it: `.` for a path without a slash.
fn dirName(path: Bytes) Bytes {
    assert(path.len <= max_len);
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    const slash = std.mem.findScalarLast(u8, path[0..end], '/') orelse return ".";
    if (slash == 0) return "/";
    assert(slash != 0);
    return path[0..slash];
}

fn test_(f: *Find, node: Node, file: File) Error!bool {
    assert(node.op != .@"and");
    assert(node.op != .not);
    const muted = f.script != null;
    switch (node.op) {
        .name, .iname => {
            const fold = node.op == .iname;
            return glob.matches(f.a, node.pattern.?, baseName(file.path), fold);
        },
        .path, .ipath => return glob.matches(f.a, node.pattern.?, file.path, node.op == .ipath),
        .regex => return (try regex.search(f.a, node.re.?, file.path)) != null,
        .type => return std.mem.findScalar(u8, node.text, typeOf(file)) != null,
        .time, .newer, .perm, .links, .uid, .gid, .lname, .executable, .xtype => {
            return metaTest(f, node, file);
        },
        .empty => {
            if (!file.dir) return file.size == 0;
            return (try f.sh.listDir(f.a, file.path)).len == 0;
        },
        .size => {
            const units = (file.size + node.unit - 1) / node.unit;
            return switch (node.sign) {
                '+' => units > node.size,
                '-' => units < node.size,
                else => units == node.size,
            };
        },
        .true => return true,
        .false => return false,
        .prune => {
            f.pruned = true;
            return true;
        },
        .print, .print0 => if (!muted) {
            try f.out.appendSlice(f.a, file.path);
            assert(f.out.items.len >= file.path.len);
            try f.out.append(f.a, if (node.op == .print) '\n' else 0);
        },
        .printf => if (!muted) try format(f, file, node.text, &f.out),
        .delete => return delete(f, file),
        .quit => f.quit = true,
        .exec, .execdir => if (node.batch) {
            const target = try execTarget(f, node, file);
            const entry = if (node.op == .execdir)
                try f.a.print("{s}\x00{s}", .{ dirName(file.path), target })
            else
                target;
            try f.batches.items[node.slot].append(f.a, entry);
        },
        .@"and", .@"or", .not, .comma => unreachable,
    }
    return true;
}

/// The letter `-type` and `%y` print for a file.
fn typeOf(file: File) u8 {
    assert(file.path.len > 0);
    assert(!(file.link and file.dir));
    if (file.link) return 'l';
    if (file.dir) return 'd';
    if (file.meta.mode & files.mode_type == files.mode_fifo) return 'p';
    return 'f';
}

/// The type of the file a link names, as `-xtype` and `%Y` read it. Null for a link that
/// dangles.
fn targetOf(f: *Find, file: File) ?u8 {
    assert(file.path.len > 0);
    assert(f.nodes.items.len <= max_len);
    if (!file.link) return typeOf(file);
    const st = f.sh.stat(f.a, file.path) orelse return null;
    return if (st.whole) 'd' else 'f';
}

fn timeOf(file: File, field: u8) i64 {
    assert(file.path.len > 0);
    assert(field != 0);
    return switch (field) {
        'a' => file.meta.atime,
        'c' => file.meta.ctime,
        else => file.meta.mtime,
    };
}

/// Compares a count with a test's value by its sign: more than, less than, or exactly.
fn compare(node: Node, n: i64) bool {
    assert(node.sign != 0);
    assert(node.size <= std.math.maxInt(u64));
    const want: i64 = @intCast(@min(node.size, std.math.maxInt(i64)));
    return switch (node.sign) {
        '+' => n > want,
        '-' => n < want,
        else => n == want,
    };
}

/// The tests that read a file's metadata.
fn metaTest(f: *Find, node: Node, file: File) Error!bool {
    assert(file.path.len > 0);
    assert(node.op != .name);
    const mode = file.meta.mode & 0o7777;
    const want: u32 = @intCast(node.size & 0o7777);
    switch (node.op) {
        .time => {
            const age = f.now -| timeOf(file, node.field);
            return compare(node, @divFloor(age, @as(i64, @intCast(node.unit)) * std.time.ns_per_s));
        },
        .newer => return timeOf(file, node.field) > node.when,
        .perm => return switch (node.sign) {
            '-' => mode & want == want,
            '/', '+' => want == 0 or mode & want != 0,
            else => mode == want,
        },
        .links => return compare(node, file.meta.nlink),
        .uid => return compare(node, file.meta.uid),
        .gid => return compare(node, file.meta.gid),
        .executable => return file.meta.mode & 0o111 != 0,
        .xtype => return std.mem.findScalar(u8, node.text, targetOf(f, file) orelse 'l') != null,
        .lname => {
            if (!file.link) return false;
            const r = builtins.volumeOp(f.sh, .{ .op = .readlink, .path = file.path }) catch
                return false;
            return glob.matches(f.a, node.pattern.?, r.data, node.field == 'i');
        },
        else => unreachable,
    }
}

fn delete(f: *Find, file: File) Error!bool {
    assert(file.path.len > 0);
    if (file.depth == 0 and eql(file.path, ".")) return true;
    const tree = f.sh.tree orelse return false;
    var acc = f.sh.access;
    acc.cwd = f.sh.env.cwd;
    const full = try f.sh.resolve(f.a, file.path);
    const req: @import("files").Request = .{
        .op = .remove,
        .path = full,
        .start = if (file.dir) 4 else 2,
    };
    _ = tree.apply(acc, req) catch |e| {
        const why = if (e == error.NotEmpty) "Directory not empty" else "Permission denied";
        f.status = fail(f, "cannot delete \u{2018}{s}\u{2019}: {s}", .{ file.path, why });
        return false;
    };
    assert(full.len > 0);
    return true;
}

fn quote(f: *Find, out: *std.ArrayList(u8), text: Bytes) Error!void {
    assert(text.len <= max_len);
    try out.append(f.a, '\'');
    for (text) |c| {
        if (c == '\'') try out.appendSlice(f.a, "'\\''") else try out.append(f.a, c);
    }
    try out.append(f.a, '\'');
    assert(out.items.len >= 2);
}

/// Writes one file's expression as a shell command: tests the volume decides become
/// `true` or `false`, and actions become the commands that carry them out.
fn emit(f: *Find, file: File, s: *std.ArrayList(u8)) Error!void {
    assert(f.nodes.items.len <= max_len);
    assert(f.out.items.len <= max_len);
    var depth: u32 = 1;
    f.stack[0] = .{ .n = f.root.?, .stage = 0 };
    for (0..f.nodes.items.len * 3 + 2) |_| {
        if (depth == 0) return;
        assert(depth != 0);
        const top = &f.stack[depth - 1];
        const node = f.nodes.items[top.n];
        switch (node.op) {
            .@"and", .@"or", .comma, .not => {
                if (top.stage == 2 or (top.stage == 1 and node.op == .not)) {
                    try s.appendSlice(f.a, "; }");
                    depth -= 1;
                    continue;
                }
                try s.appendSlice(f.a, switch (node.op) {
                    .@"and" => if (top.stage == 0) "{ " else " && ",
                    .@"or" => if (top.stage == 0) "{ " else " || ",
                    .not => "! { ",
                    else => if (top.stage == 0) "{ " else "; ",
                });
                top.stage += 1;
                f.stack[depth] = .{ .n = if (top.stage == 1) node.l else node.r, .stage = 0 };
                depth += 1;
            },
            else => {
                try leafText(f, node, file, s);
                depth -= 1;
            },
        }
    }
    unreachable;
}

fn leafText(f: *Find, node: Node, file: File, s: *std.ArrayList(u8)) Error!void {
    assert(node.op != .@"or");
    assert(node.op != .comma);
    switch (node.op) {
        .print, .print0, .printf => {
            try s.appendSlice(f.a, "printf '%s' ");
            var text: std.ArrayList(u8) = .empty;
            if (node.op == .printf) try format(f, file, node.text, &text) else {
                try text.appendSlice(f.a, file.path);
                assert(text.items.len >= file.path.len);
                try text.append(f.a, if (node.op == .print) '\n' else 0);
            }
            if (std.mem.findScalar(u8, text.items, 0) == null) return quote(f, s, text.items);
            // A NUL cannot live in a word, so each one becomes its own printf.
            var it = std.mem.splitScalar(u8, text.items, 0);
            try quote(f, s, it.next().?);
            while (it.next()) |part| {
                try s.appendSlice(f.a, "; printf '\\0%s' ");
                try quote(f, s, part);
            }
        },
        .prune, .delete => try s.appendSlice(f.a, "true"),
        .quit => try s.appendSlice(f.a, "exit $__find_status"),
        .exec, .execdir => {
            if (node.batch) return s.appendSlice(f.a, "true");
            if (node.op == .execdir) {
                try s.appendSlice(f.a, "( cd ");
                try quote(f, s, dirName(file.path));
                try s.appendSlice(f.a, " && ");
            }
            const target = try execTarget(f, node, file);
            for (node.argv, 0..) |arg, k| {
                if (k > 0) try s.append(f.a, ' ');
                const replaced = try std.mem.replaceOwned(u8, f.a, arg, "{}", target);
                try quote(f, s, replaced);
            }
            if (node.op == .execdir) try s.appendSlice(f.a, " )");
        },
        else => try s.appendSlice(f.a, if (try test_(f, node, file)) "true" else "false"),
    }
}

fn execTarget(f: *Find, node: Node, file: File) Error!Bytes {
    assert(std.mem.findScalar(Op, &.{ .exec, .execdir }, node.op) != null);
    assert(file.path.len > 0);
    if (node.op == .exec) return file.path;
    return f.a.print("./{s}", .{baseName(file.path)});
}

/// Appends the commands of each `-exec ... +`, with the files it collected.
fn finishBatches(f: *Find, s: *std.ArrayList(u8)) Error!void {
    assert(f.nodes.items.len <= max_len);
    assert(f.script != null);
    for (f.nodes.items) |node| {
        if (!node.batch) continue;
        const list = f.batches.items[node.slot].items;
        var k: u32 = 0;
        while (k < list.len) {
            var end = k + 1;
            var dir: ?Bytes = null;
            if (node.op == .execdir) {
                dir = list[k][0..std.mem.findScalar(u8, list[k], 0).?];
                while (end < list.len and std.mem.startsWith(u8, list[end], dir.?) and
                    list[end][dir.?.len] == 0) end += 1;
                try s.appendSlice(f.a, "( cd ");
                try quote(f, s, dir.?);
                try s.appendSlice(f.a, " && ");
            } else end = @intCast(list.len);
            for (node.argv) |arg| {
                if (!eql(arg, "{}")) {
                    try quote(f, s, arg);
                    try s.append(f.a, ' ');
                    assert(s.items.len > 0);
                    continue;
                }
                for (list[k..end]) |entry| {
                    const name = if (dir) |d| entry[d.len + 1 ..] else entry;
                    try quote(f, s, name);
                    try s.append(f.a, ' ');
                }
            }
            if (dir != null) try s.appendSlice(f.a, ")");
            try s.appendSlice(f.a, " || __find_status=1\n");
            k = end;
        }
    }
}

/// Formats one `-printf` directive's value for a file. Returns null for an unknown one.
fn directive(f: *Find, file: File, c: u8) Error!?Bytes {
    assert(file.path.len > 0);
    assert(file.start.len > 0);
    return switch (c) {
        'p' => file.path,
        'f' => baseName(file.path),
        'h' => dirName(file.path),
        'P' => if (file.depth == 0) "" else file.path[file.start.len +
            @intFromBool(file.start[file.start.len - 1] != '/') ..],
        'H' => file.start,
        'd' => try f.a.print("{d}", .{file.depth}),
        'y' => try f.a.dupe(u8, &.{typeOf(file)}),
        'Y' => try f.a.dupe(u8, &.{targetOf(f, file) orelse 'N'}),
        's' => try f.a.print("{d}", .{if (file.dir) 4096 else file.size}),
        'k' => try f.a.print("{d}", .{if (file.dir) 4 else (file.size + 1023) / 1024}),
        'b' => try f.a.print("{d}", .{if (file.dir) 8 else (file.size + 511) / 512}),
        'm' => try f.a.print("{o}", .{file.meta.mode & 0o7777}),
        'M' => try f.a.dupe(u8, &meta.modeString(file.meta.mode)),
        'n' => try f.a.print("{d}", .{file.meta.nlink}),
        'u' => if (file.meta.uid == 0) "root" else try f.a.print("{d}", .{file.meta.uid}),
        'g' => if (file.meta.gid == 0) "root" else try f.a.print("{d}", .{file.meta.gid}),
        'U' => try f.a.print("{d}", .{file.meta.uid}),
        'G' => try f.a.print("{d}", .{file.meta.gid}),
        'l' => if (!file.link) "" else (builtins.volumeOp(
            f.sh,
            .{ .op = .readlink, .path = file.path },
        ) catch return "").data,
        '%' => "%",
        else => null,
    };
}

/// A time directive of `-printf`: `%a`, `%c` and `%t` as ctime prints the time, and `%A`,
/// `%C` and `%T` with a strftime letter, `@` for seconds since the epoch, or `+`.
fn timeText(f: *Find, file: File, d: u8, letter: u8) Error!?Bytes {
    assert(std.mem.findScalar(u8, "aActT", d) != null);
    assert(file.path.len > 0);
    const field = std.ascii.toLower(if (d == 't' or d == 'T') 'm' else d);
    const ns = timeOf(file, field);
    const secs = @divFloor(ns, std.time.ns_per_s);
    const frac: u64 = @intCast(@mod(ns, std.time.ns_per_s));
    var out: std.ArrayList(u8) = .empty;
    const clock = @import("clock.zig");
    const fmt: Bytes = switch (letter) {
        0 => "%a %b %e %H:%M:%S",
        '@' => return try f.a.print("{d}.{d:0>10}", .{ secs, frac * 10 }),
        '+' => "%Y-%m-%d+%H:%M:%S",
        'S' => "%S",
        'T' => "%H:%M:%S",
        else => try f.a.dupe(u8, &.{ '%', letter }),
    };
    try clock.strftime(f.a, &out, fmt, secs);
    const fractional = letter == 0 or letter == '+' or letter == 'S' or letter == 'T';
    if (fractional) try out.print(f.a, ".{d:0>10}", .{frac * 10});
    if (letter == 0) try clock.strftime(f.a, &out, " %Y", secs);
    assert(out.items.len > 0);
    return out.items;
}

/// Writes a `-printf` format for one file: directives with flags, widths and precisions,
/// and backslash escapes.
fn format(f: *Find, file: File, fmt: Bytes, out: *std.ArrayList(u8)) Error!void {
    assert(fmt.len <= max_len);
    var i: u32 = 0;
    while (i < fmt.len) {
        const c = fmt[i];
        i += 1;
        if (c == '\\' and i < fmt.len) {
            if (fmt[i] == 'c') return;
            i = try escape(f, fmt, i, out);
            continue;
        }
        if (c != '%' or i >= fmt.len) {
            try out.append(f.a, c);
            assert(out.items.len > 0);
            continue;
        }
        const left = fmt[i] == '-';
        if (left) i += 1;
        const zero = i < fmt.len and fmt[i] == '0';
        var width: u32 = 0;
        while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1)
            width = @min(width * 10 + (fmt[i] - '0'), 4096);
        var precision: ?u32 = null;
        if (i < fmt.len and fmt[i] == '.') {
            i += 1;
            var p: u32 = 0;
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1)
                p = @min(p * 10 + (fmt[i] - '0'), 4096);
            precision = p;
        }
        if (i >= fmt.len) break;
        const d = fmt[i];
        i += 1;
        // Time directives other than %a, %c and %t take a second letter.
        const timed = std.mem.findScalar(u8, "aActT", d) != null;
        const second: u8 = if (timed and std.ascii.isUpper(d) and i < fmt.len) fmt[i] else 0;
        if (second != 0) i += 1;
        const found = if (timed) try timeText(f, file, d, second) else try directive(f, file, d);
        var value = found orelse {
            try out.append(f.a, '%');
            try out.append(f.a, d);
            continue;
        };
        if (precision) |p| value = value[0..@min(p, value.len)];
        const pad = if (width > value.len) width - value.len else 0;
        if (left) try out.appendSlice(f.a, value);
        try out.appendNTimes(f.a, if (zero and !left) '0' else ' ', pad);
        if (!left) try out.appendSlice(f.a, value);
    }
    assert(i <= fmt.len + 1);
}

fn escape(f: *Find, fmt: Bytes, at: u32, out: *std.ArrayList(u8)) Error!u32 {
    assert(at < fmt.len);
    assert(at > 0);
    const e = fmt[at];
    if (e >= '0' and e <= '7') {
        var v: u32 = 0;
        var j = at;
        while (j < fmt.len and j < at + 3 and fmt[j] >= '0' and fmt[j] <= '7') : (j += 1)
            v = v * 8 + (fmt[j] - '0');
        try out.append(f.a, @truncate(v));
        assert(out.items.len > 0);
        return j;
    }
    try out.append(f.a, switch (e) {
        'n' => '\n',
        't' => '\t',
        'a' => 7,
        'b' => 8,
        'f' => 12,
        'r' => '\r',
        'v' => 11,
        '\\' => '\\',
        else => {
            try out.append(f.a, '\\');
            try out.append(f.a, e);
            return at + 1;
        },
    });
    return at + 1;
}
