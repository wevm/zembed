//! The `ls` command, as GNU coreutils 9.4 behaves off a terminal: one name per line unless
//! `-C`, `-x` or `-m` asks for columns, the long format with its time styles, sorting by
//! name, time, size, version or extension, and recursion. GNU coreutils manual, "ls
//! invocation", and ls.c `print_many_per_line`, `indent` and `print_with_separator`.
//! Owners read as `root`, since the volume keeps numeric ids only.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const files = @import("files");
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const meta = @import("meta.zig");
const clock = @import("clock.zig");
const glob = @import("glob.zig");
const Shell = interp.Shell;
const Error = interp.Error;

/// The most directories one `ls -R` visits.
const max_dirs = 1 << 16;
/// Six months in seconds: older and future times print their year, as GNU's long format.
const half_year: i64 = 15778476;

const Sort = enum { name, time, size, none, version, extension };
const Layout = enum { one, columns, across, commas, long };
const Style = enum { locale, full_iso, long_iso, iso, custom, bsd_full };

const Options = struct {
    all: bool = false,
    almost: bool = false,
    self: bool = false,
    recursive: bool = false,
    classify: bool = false,
    slash: bool = false,
    reverse: bool = false,
    human: bool = false,
    numeric: bool = false,
    inode: bool = false,
    blocks: bool = false,
    follow: bool = false,
    group_dirs: bool = false,
    no_owner: bool = false,
    no_group: bool = false,
    sort: Sort = .name,
    layout: Layout = .one,
    style: Style = .locale,
    custom: Bytes = "",
    width: u32 = 80,
    hide: std.ArrayList(Bytes) = .empty,
    ignore: std.ArrayList(Bytes) = .empty,
};

/// One name to print: what it shows, where it lives, and its metadata.
const Item = struct {
    name: Bytes,
    path: Bytes,
    st: files.Reply,
    target: ?Bytes = null,
    dir: bool,
};

fn eql(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.eql(u8, x, y);
}

fn usage(sh: *Shell, comptime fmt: Bytes, args: anytype) u8 {
    assert(fmt.len > 0);
    const text = sh.alloc().print(fmt, args) catch return 2;
    sh.print(2, "ls: {s}\nTry 'ls --help' for more information.\n", .{text}) catch {};
    assert(sh.frames.items.len <= interp.max_frames);
    return 2;
}

/// `ls [OPTION]... [FILE]...`.
pub fn ls(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var o: Options = .{};
    if (sh.env.vars.get("COLUMNS")) |v| if (v.value == .scalar) {
        o.width = std.fmt.parseInt(u32, v.value.scalar, 10) catch 80;
    };
    var names: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    var done = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (done or arg.len < 2 or arg[0] != '-') {
            try names.append(a, arg);
        } else if (eql(arg, "--")) {
            done = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            if (try longOption(sh, &o, arg)) |status| return status;
        } else if (try shortOptions(sh, &o, argv, &i)) |status| return status;
    }
    if (names.items.len == 0) try names.append(a, ".");
    return run(sh, &o, names.items);
}

fn longOption(sh: *Shell, o: *Options, arg: Bytes) Error!?u8 {
    assert(arg.len > 2);
    const a = sh.alloc();
    const eq = std.mem.findScalar(u8, arg, '=') orelse arg.len;
    const name = arg[2..eq];
    const value = if (eq < arg.len) arg[eq + 1 ..] else "";
    if (eql(name, "all")) o.all = true else if (eql(name, "almost-all")) {
        o.almost = true;
    } else if (eql(name, "directory")) o.self = true else if (eql(name, "recursive")) {
        o.recursive = true;
    } else if (eql(name, "classify")) o.classify = true else if (eql(name, "reverse")) {
        o.reverse = true;
    } else if (eql(name, "human-readable")) o.human = true else if (eql(name, "dereference")) {
        o.follow = true;
    } else if (eql(
        name,
        "group-directories-first",
    )) o.group_dirs = true else if (eql(name, "hide")) {
        try o.hide.append(a, value);
    } else if (eql(name, "ignore")) try o.ignore.append(a, value) else if (eql(name, "full-time")) {
        o.layout = .long;
        o.style = .full_iso;
    } else if (eql(name, "time-style")) {
        if (value.len > 0 and value[0] == '+') {
            o.style = .custom;
            o.custom = value[1..];
        } else if (eql(value, "full-iso")) o.style = .full_iso else if (eql(value, "long-iso")) {
            o.style = .long_iso;
        } else if (eql(value, "iso")) o.style = .iso else o.style = .locale;
    } else if (eql(name, "inode")) o.inode = true else if (eql(name, "numeric-uid-gid")) {
        o.numeric = true;
        o.layout = .long;
    } else if (eql(name, "color") or eql(name, "quoting-style") or eql(
        name,
        "show-control-chars",
    )) {
        return null;
    } else return usage(sh, "unrecognized option '{s}'", .{arg});
    assert(name.len > 0);
    return null;
}

/// Reads one cluster of short options. `-T` and `-w` take a value, from the rest of the
/// cluster or the next argument.
fn shortOptions(sh: *Shell, o: *Options, argv: []const Bytes, i: *u32) Error!?u8 {
    assert(i.* < argv.len);
    const arg = argv[i.*];
    for (arg[1..], 1..) |c, k| switch (c) {
        'a' => o.all = true,
        'A' => o.almost = true,
        'd' => o.self = true,
        'R' => o.recursive = true,
        'F' => o.classify = true,
        'p' => o.slash = true,
        'r' => o.reverse = true,
        'h' => o.human = true,
        'L' => o.follow = true,
        'H' => {},
        'i' => o.inode = true,
        's' => o.blocks = true,
        't' => o.sort = .time,
        'S' => o.sort = .size,
        'U' => o.sort = .none,
        'f' => {
            o.sort = .none;
            o.all = true;
        },
        'v' => o.sort = .version,
        'X' => o.sort = .extension,
        '1' => o.layout = .one,
        'C' => o.layout = .columns,
        'x' => o.layout = .across,
        'm' => o.layout = .commas,
        'l' => o.layout = .long,
        'n' => {
            o.numeric = true;
            o.layout = .long;
        },
        'g' => {
            o.no_owner = true;
            o.layout = .long;
        },
        'o' => {
            o.no_group = true;
            o.layout = .long;
        },
        // BSD's -G colors a terminal's output, so it prints nothing different here.
        'G' => {},
        'I' => return takeValue(sh, o, argv, i, @intCast(k), 'I'),
        // BSD's -T prints full times in the long format (D1152).
        'T' => o.style = .bsd_full,
        'w' => return takeValue(sh, o, argv, i, @intCast(k), c),
        'q', 'b', 'N', 'Q', 'k', 'c', 'u' => {},
        else => return usage(sh, "invalid option -- '{c}'", .{c}),
    };
    assert(arg.len > 1);
    return null;
}

fn takeValue(sh: *Shell, o: *Options, argv: []const Bytes, i: *u32, k: u32, c: u8) Error!?u8 {
    assert(i.* < argv.len);
    const arg = argv[i.*];
    const value = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
        i.* += 1;
        if (i.* >= argv.len) return usage(sh, "option requires an argument -- '{c}'", .{c});
        break :blk argv[i.*];
    };
    if (c == 'I') {
        try o.ignore.append(sh.alloc(), value);
        return null;
    }
    const n = std.fmt.parseInt(u32, value, 10) catch {
        const what = if (c == 'T') "tab size" else "line width";
        _ = sh.print(2, "ls: invalid {s}: \u{2018}{s}\u{2019}\n", .{ what, value }) catch {};
        return 2;
    };
    if (c == 'w') o.width = n;
    assert(value.len > 0);
    return null;
}

/// Lists the operands: files first, then each directory with a header when there is more
/// than one thing to show.
fn run(sh: *Shell, o: *const Options, names: []const Bytes) Error!u8 {
    assert(names.len > 0);
    assert(o.width <= max_len);
    const a = sh.alloc();
    var status: u8 = 0;
    var plain: std.ArrayList(Item) = .empty;
    var dirs: std.ArrayList(Item) = .empty;
    for (names) |name| {
        const item = (try operand(sh, o, name)) orelse {
            // A removed working directory still opens as an empty one.
            if (std.mem.eql(u8, name, ".")) continue;
            try sh.print(2, "ls: cannot access '{s}': No such file or directory\n", .{name});
            status = 2;
            continue;
        };
        if (item.dir and !o.self) try dirs.append(a, item) else try plain.append(a, item);
    }
    sortItems(o, plain.items);
    sortItems(o, dirs.items);
    try printItems(sh, o, plain.items, false);
    const headers = names.len > 1 or o.recursive or plain.items.len > 0;
    var first = plain.items.len == 0;
    for (dirs.items) |d| {
        try listTree(sh, o, d.path, d.name, headers, first);
        first = false;
    }
    return status;
}

/// An operand as given. A link to a directory is listed through unless the long format,
/// `-d`, `-F` or `-p` shows the link itself.
fn operand(sh: *Shell, o: *const Options, name: Bytes) Error!?Item {
    assert(name.len <= max_len);
    const a = sh.alloc();
    const l = sh.lstat(a, name) orelse return null;
    var item: Item = .{ .name = name, .path = name, .st = l, .dir = l.whole };
    if (meta.isLink(l.meta.mode)) {
        const keep = !o.follow and (o.layout == .long or o.self or o.classify or o.slash);
        const target = sh.stat(a, name);
        if (!keep) if (target) |t| {
            item.st = t;
            item.dir = t.whole;
            return item;
        };
        const r = try builtins.volumeOp(sh, .{ .op = .readlink, .path = name });
        item.target = try a.dupe(u8, r.data);
    }
    assert(item.name.len == name.len);
    return item;
}

/// Lists a directory, then with `-R` each directory below it, in order.
fn listTree(
    sh: *Shell,
    o: *const Options,
    root: Bytes,
    shown: Bytes,
    headers: bool,
    first: bool,
) Error!void {
    assert(root.len <= max_len);
    assert(shown.len <= max_len);
    const a = sh.alloc();
    const Pending = struct { path: Bytes, shown: Bytes };
    var stack: std.ArrayList(Pending) = .empty;
    try stack.append(a, .{ .path = root, .shown = shown });
    var count: u32 = 0;
    while (stack.pop()) |dir| : (count += 1) {
        if (count >= max_dirs) return error.Limit;
        if (headers) try sh.print(
            1,
            "{s}{s}:\n",
            .{ if (first and count == 0) "" else "\n", dir.shown },
        );
        const items = try entries(sh, o, dir.path);
        sortItems(o, items);
        try printItems(sh, o, items, true);
        if (!o.recursive) continue;
        var k = items.len;
        while (k > 0) {
            k -= 1;
            const it = items[k];
            if (!it.dir or it.target != null or eql(it.name, ".") or eql(it.name, "..")) continue;
            const sub = try a.print("{s}/{s}", .{ std.mem.trimEnd(u8, dir.shown, "/"), it.name });
            try stack.append(a, .{ .path = it.path, .shown = sub });
        }
    }
}

/// The entries of one directory that the options show.
fn entries(sh: *Shell, o: *const Options, dir: Bytes) Error![]Item {
    assert(dir.len <= max_len);
    const a = sh.alloc();
    var out: std.ArrayList(Item) = .empty;
    if (o.all) {
        for ([_]Bytes{ ".", ".." }) |dot| {
            const p = try a.print("{s}/{s}", .{ dir, dot });
            if (sh.stat(a, p)) |st| try out.append(
                a,
                .{ .name = dot, .path = p, .st = st, .dir = true },
            );
        }
    }
    for (try sh.listDir(a, dir)) |name| {
        if (name[0] == '.' and !o.all and !o.almost) continue;
        if (try hidden(a, o, name)) continue;
        const p = try a.print("{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), name });
        const l = sh.lstat(a, p) orelse continue;
        var item: Item = .{ .name = name, .path = p, .st = l, .dir = l.whole };
        if (meta.isLink(l.meta.mode)) {
            if (o.follow) if (sh.stat(a, p)) |t| {
                item.st = t;
                item.dir = t.whole;
            };
            if (!o.follow) {
                const r = try builtins.volumeOp(sh, .{ .op = .readlink, .path = p });
                item.target = try a.dupe(u8, r.data);
            }
        }
        try out.append(a, item);
    }
    assert(out.items.len <= max_len);
    return out.items;
}

/// Whether `-I` or `--hide` leaves a name out. `-a` and `-A` override `--hide` only.
fn hidden(a: Allocator, o: *const Options, name: Bytes) Error!bool {
    assert(name.len > 0);
    assert(name.len <= max_len);
    for (o.ignore.items) |p| if (try glob.matches(
        a,
        try glob.compile(a, p, null, false),
        name,
        false,
    ))
        return true;
    if (o.all or o.almost) return false;
    for (o.hide.items) |p| if (try glob.matches(
        a,
        try glob.compile(a, p, null, false),
        name,
        false,
    ))
        return true;
    return false;
}

fn sortItems(o: *const Options, items: []Item) void {
    assert(items.len <= max_len);
    assert(@backingInt(o.sort) <= @backingInt(Sort.extension));
    if (o.sort == .none) return;
    std.mem.sort(Item, items, o, less);
    if (o.reverse) std.mem.reverse(Item, items);
    if (o.group_dirs) std.mem.sort(Item, items, {}, dirsFirst);
}

fn dirsFirst(_: void, x: Item, y: Item) bool {
    assert(x.name.len <= max_len);
    assert(y.name.len <= max_len);
    return x.dir and !y.dir;
}

fn less(o: *const Options, x: Item, y: Item) bool {
    assert(x.name.len <= max_len);
    assert(y.name.len <= max_len);
    switch (o.sort) {
        .time => if (x.st.meta.mtime != y.st.meta.mtime) return x.st.meta.mtime > y.st.meta.mtime,
        .size => if (size(x) != size(y)) return size(x) > size(y),
        .version => return versionLess(x.name, y.name),
        .extension => {
            const ex = extension(x.name);
            const ey = extension(y.name);
            if (!eql(ex, ey)) return std.mem.lessThan(u8, ex, ey);
        },
        else => {},
    }
    return std.mem.lessThan(u8, x.name, y.name);
}

fn extension(name: Bytes) Bytes {
    assert(name.len <= max_len);
    assert(name.len < max_len);
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return "";
    return if (dot == 0) "" else name[dot..];
}

/// GNU's version order: runs of digits compare by value, other bytes by code.
fn versionLess(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    var i: u32 = 0;
    var j: u32 = 0;
    while (i < x.len and j < y.len) {
        if (std.ascii.isDigit(x[i]) and std.ascii.isDigit(y[j])) {
            const si = i;
            const sj = j;
            while (i < x.len and std.ascii.isDigit(x[i])) i += 1;
            while (j < y.len and std.ascii.isDigit(y[j])) j += 1;
            const nx = std.mem.trimStart(u8, x[si..i], "0");
            const ny = std.mem.trimStart(u8, y[sj..j], "0");
            if (nx.len != ny.len) return nx.len < ny.len;
            const ord = std.mem.order(u8, nx, ny);
            if (ord != .eq) return ord == .lt;
            continue;
        }
        if (x[i] != y[j]) return x[i] < y[j];
        i += 1;
        j += 1;
    }
    return x.len - i < y.len - j;
}

fn size(item: Item) u64 {
    assert(item.name.len <= max_len);
    assert(item.st.count <= std.math.maxInt(u64));
    return if (item.dir) 4096 else item.st.count;
}

/// The name with its `-F` or `-p` indicator.
fn decorated(a: Allocator, o: *const Options, item: Item) Error!Bytes {
    assert(item.name.len <= max_len);
    assert(item.path.len <= max_len);
    if (!o.classify and !o.slash) return item.name;
    const mode = item.st.meta.mode;
    const mark: Bytes = if (item.dir) "/" else if (!o.classify) "" else if (item.target != null)
        "@"
    else if (mode & 0o111 != 0) "*" else "";
    return a.print("{s}{s}", .{ item.name, mark });
}

fn printItems(sh: *Shell, o: *const Options, items: []const Item, listing: bool) Error!void {
    assert(items.len <= max_len);
    assert(@backingInt(o.layout) <= @backingInt(Layout.long));
    const a = sh.alloc();
    if (o.layout == .long) return long(sh, o, items, listing);
    var shown: std.ArrayList(Bytes) = .empty;
    for (items) |it| {
        var text = try decorated(a, o, it);
        if (o.blocks) text = try a.print("{d} {s}", .{ meta.blocks(size(it)) / 2, text });
        if (o.inode) text = try a.print("{d} {s}", .{ inodeOf(it), text });
        try shown.append(a, text);
    }
    if (listing and o.blocks) try sh.print(1, "total {d}\n", .{total(items)});
    switch (o.layout) {
        .columns, .across => try grid(sh, o, shown.items),
        .commas => try commas(sh, o, shown.items),
        else => for (shown.items) |s| try sh.print(1, "{s}\n", .{s}),
    }
}

fn inodeOf(item: Item) u64 {
    assert(item.name.len <= max_len);
    const h = std.hash.Wyhash.hash(0, std.mem.asBytes(&item.st.meta));
    assert(item.st.meta.mode != 0);
    return h % 10_000_000 + 2;
}

fn total(items: []const Item) u64 {
    assert(items.len <= max_len);
    var sum: u64 = 0;
    for (items) |it| sum += meta.blocks(size(it)) / 2;
    assert(sum >= 0);
    return sum;
}

/// `-C` and `-x`: the most columns whose widths, two spaces apart, fit the line. Columns
/// align with tabs as GNU's `indent` writes them.
fn grid(sh: *Shell, o: *const Options, names: []const Bytes) Error!void {
    assert(names.len <= max_len);
    assert(o.layout != .one);
    if (names.len == 0) return;
    const a = sh.alloc();
    var cols: u32 = @intCast(names.len);
    var widths: []u32 = &.{};
    while (cols > 1) : (cols -= 1) {
        widths = try columnWidths(a, o, names, cols);
        var line: u32 = 0;
        for (widths) |w| line += w;
        if (line < o.width) break;
    }
    if (cols <= 1) widths = try columnWidths(a, o, names, 1);
    const n: u32 = @intCast(names.len);
    const rows = (n + cols - 1) / cols;
    for (0..rows) |r| {
        var out: std.ArrayList(u8) = .empty;
        var pos: u32 = 0;
        var target: u32 = 0;
        for (0..widths.len) |c| {
            const idx = if (o.layout == .across) r * cols + c else c * rows + r;
            if (idx >= n) break;
            try indent(a, &out, pos, target);
            pos = target;
            try out.appendSlice(a, names[idx]);
            pos += @intCast(names[idx].len);
            target += widths[c];
        }
        try sh.print(1, "{s}\n", .{out.items});
    }
}

fn columnWidths(a: Allocator, o: *const Options, names: []const Bytes, cols: u32) Error![]u32 {
    assert(cols > 0);
    const n: u32 = @intCast(names.len);
    const rows = (n + cols - 1) / cols;
    const used = (n + rows - 1) / rows;
    const widths = try a.alloc(u32, if (o.layout == .across) @min(cols, n) else used);
    @memset(widths, 0);
    for (names, 0..) |name, k| {
        const idx: u32 = @intCast(k);
        const c = if (o.layout == .across) idx % cols else idx / rows;
        widths[c] = @max(widths[c], @as(u32, @intCast(name.len)));
    }
    for (widths[0 .. widths.len - 1]) |*w| w.* += 2;
    assert(widths.len > 0);
    return widths;
}

fn indent(a: Allocator, out: *std.ArrayList(u8), from_: u32, to: u32) Error!void {
    assert(from_ <= to);
    var from = from_;
    while (from < to) {
        if (to / 8 > (from + 1) / 8) {
            try out.append(a, '\t');
            from += 8 - from % 8;
        } else {
            try out.append(a, ' ');
            from += 1;
        }
    }
    assert(from >= to);
}

/// `-m`: names separated by commas, breaking a line before it would reach the width.
fn commas(sh: *Shell, o: *const Options, names: []const Bytes) Error!void {
    assert(names.len <= max_len);
    assert(o.layout == .commas);
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    var pos: u32 = 0;
    for (names, 0..) |name, k| {
        const len: u32 = @intCast(name.len);
        if (k > 0) {
            if (pos + len + 2 < o.width) {
                try out.appendSlice(a, ", ");
                pos += 2;
            } else {
                try out.appendSlice(a, ",\n");
                pos = 0;
            }
        }
        try out.appendSlice(a, name);
        pos += len;
    }
    if (names.len > 0) try out.append(a, '\n');
    try sh.write(1, out.items);
}

/// The long format: columns padded to the widest value in this listing.
fn long(sh: *Shell, o: *const Options, items: []const Item, listing: bool) Error!void {
    assert(items.len <= max_len);
    assert(o.layout == .long);
    const a = sh.alloc();
    if (listing) try sh.print(1, "total {d}\n", .{total(items)});
    const Cols = struct { links: Bytes, owner: Bytes, group: Bytes, size: Bytes };
    var cols = try a.alloc(Cols, items.len);
    var w: [4]u32 = @splat(0);
    for (items, 0..) |it, k| {
        const m = it.st.meta;
        cols[k] = .{
            .links = try a.print("{d}", .{m.nlink}),
            .owner = if (o.numeric) try a.print("{d}", .{m.uid}) else "root",
            .group = if (o.numeric) try a.print("{d}", .{m.gid}) else "root",
            .size = try sizeText(a, o, size(it)),
        };
        const lens = [4]u32{
            @intCast(cols[k].links.len), @intCast(cols[k].owner.len),
            @intCast(cols[k].group.len), @intCast(cols[k].size.len),
        };
        for (&w, lens) |*x, n| x.* = @max(x.*, n);
    }
    for (items, cols) |it, c| {
        var line: std.ArrayList(u8) = .empty;
        if (o.inode) try line.print(a, "{d} ", .{inodeOf(it)});
        if (o.blocks) try line.print(a, "{d} ", .{meta.blocks(size(it)) / 2});
        try line.print(a, "{s} ", .{&meta.modeString(it.st.meta.mode)});
        try padLeft(a, &line, c.links, w[0]);
        if (!o.no_owner) try padRight(a, &line, c.owner, w[1]);
        if (!o.no_group) try padRight(a, &line, c.group, w[2]);
        try padLeft(a, &line, c.size, w[3]);
        try line.print(
            a,
            "{s} {s}",
            .{ try timeText(sh, o, it.st.meta.mtime), try decorated(a, o, it) },
        );
        if (it.target) |t| try line.print(a, " -> {s}", .{t});
        try sh.print(1, "{s}\n", .{line.items});
    }
}

fn padLeft(a: Allocator, line: *std.ArrayList(u8), text: Bytes, width: u32) Error!void {
    assert(text.len <= width);
    try line.appendNTimes(a, ' ', width - text.len);
    try line.print(a, "{s} ", .{text});
    assert(line.items.len > 0);
}

fn padRight(a: Allocator, line: *std.ArrayList(u8), text: Bytes, width: u32) Error!void {
    assert(text.len <= width);
    try line.appendSlice(a, text);
    try line.appendNTimes(a, ' ', width - text.len + 1);
    assert(line.items.len > 0);
}

/// `-h`: sizes in powers of 1024, rounded up to one decimal below ten, as GNU prints.
fn sizeText(a: Allocator, o: *const Options, n: u64) Error!Bytes {
    assert(n <= std.math.maxInt(u64) / 16);
    if (!o.human or n < 1024) return a.print("{d}", .{n});
    const units = "KMGTPE";
    var unit: u32 = 0;
    var scale: u64 = 1024;
    while (n >= scale * 1024 and unit + 1 < units.len) : (unit += 1) scale *= 1024;
    const tenths = (n * 10 + scale - 1) / scale;
    if (tenths < 100) return a.print("{d}.{d}{c}", .{ tenths / 10, tenths % 10, units[unit] });
    const whole = (n + scale - 1) / scale;
    assert(whole >= 10);
    return a.print("{d}{c}", .{ whole, units[unit] });
}

fn timeText(sh: *Shell, o: *const Options, ns: i64) Error!Bytes {
    assert(ns <= std.math.maxInt(i64));
    const a = sh.alloc();
    const secs = @divFloor(ns, std.time.ns_per_s);
    const now_s = @divFloor(@max(sh.now, if (sh.tree) |t| t.currentTime() else 0), std.time.ns_per_s);
    const recent = secs <= now_s and now_s - secs < half_year;
    const fmt: Bytes = switch (o.style) {
        .full_iso => return meta.fullTime(a, ns),
        .long_iso => "%Y-%m-%d %H:%M",
        .iso => if (recent) "%m-%d %H:%M" else "%Y-%m-%d ",
        .custom => o.custom,
        .bsd_full => "%b %e %H:%M:%S %Y",
        .locale => if (recent) "%b %e %H:%M" else "%b %e  %Y",
    };
    var out: std.ArrayList(u8) = .empty;
    try clock.strftime(a, &out, fmt, secs);
    assert(out.items.len <= max_len);
    return out.items;
}
