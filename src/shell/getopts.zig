//! The `getopts` builtin as bash 5.3 runs it: builtins/getopts.def over the scanner of
//! builtins/getopt.c. The shell keeps the scanner's state between calls: the next word
//! (`sh_optind`), and the word and offset of the next letter (`nextchar`). An assignment
//! to OPTIND resets it, as bash's sv_optind does.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const syntax = @import("syntax.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);

/// One letter's outcome: the letter, or null at the end of the options, its argument, and
/// the letter the scan read.
const Scan = struct { c: ?u8, optarg: ?Bytes = null, optopt: u8 = '?' };

/// Reads the next option letter from `argv`, whose first word is `$0`, as sh_getopt does.
fn scan(sh: *Shell, argv: []const Bytes, spec: Bytes, opterr: bool) Error!Scan {
    assert(argv.len > 0);
    assert(spec.len <= max_len);
    const st = &sh.env.getopt;
    const argc: u32 = @intCast(argv.len);
    if (st.index >= argc) {
        st.index = argc;
        return .{ .c = null };
    }
    if (st.index == 0) {
        st.index = 1;
        st.char = 0;
    }
    if (st.char == 0 or st.cur >= argc or st.char >= argv[st.cur].len) {
        if (st.index >= argc) return .{ .c = null };
        const word = argv[st.index];
        if (std.mem.eql(u8, word, "--")) {
            st.index += 1;
            return .{ .c = null };
        }
        if (word.len < 2 or word[0] != '-') return .{ .c = null };
        st.cur = st.index;
        st.char = 1;
    }
    const word = argv[st.cur];
    const c = word[st.char];
    st.char += 1;
    if (st.char >= word.len) {
        st.index += 1;
        st.char = 0;
    }
    const at = std.mem.findScalar(u8, spec, c);
    if (at == null or c == ':') {
        if (opterr) try sh.print(2, "{s}: illegal option -- {c}\n", .{ argv[0], c });
        return .{ .c = '?', .optopt = c };
    }
    if (at.? + 1 >= spec.len or spec[at.? + 1] != ':') return .{ .c = c, .optopt = c };
    defer st.char = 0;
    if (st.char != 0) {
        st.index += 1;
        return .{ .c = c, .optarg = word[st.char..], .optopt = c };
    }
    if (st.index == argc) {
        if (opterr) {
            try sh.print(2, "{s}: option requires an argument -- {c}\n", .{ argv[0], c });
        }
        const missing: u8 = if (spec.len > 0 and spec[0] == ':') ':' else '?';
        return .{ .c = missing, .optarg = "", .optopt = c };
    }
    st.index += 1;
    return .{ .c = c, .optarg = argv[st.index - 1], .optopt = c };
}

/// Binds the variable `getopts` names, as getopts_bind_variable does.
fn bind(sh: *Shell, name: Bytes, value: Bytes) Error!u8 {
    assert(name.len <= max_len);
    assert(value.len <= max_len);
    if (!syntax.isName(name)) {
        builtins.fail(sh, "getopts", "`{s}': not a valid identifier", .{name});
        return 1;
    }
    sh.setVar(name, .{ .value = value }) catch |e| switch (e) {
        error.Readonly => return 2,
        else => |err| return err,
    };
    return 0;
}

/// Reads getopts' own options, as bash's no_options does: `--` ends them, `--help` prints
/// the synopsis, and any other refuses. Returns the words after them, behind the name.
fn ownOptions(sh: *Shell, argv: []const Bytes) Error!?[]const Bytes {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    if (argv.len < 2 or argv[1].len < 2 or argv[1][0] != '-') return argv;
    if (std.mem.eql(u8, argv[1], "--help")) {
        try sh.write(1, "getopts: getopts optstring name [arg ...]\n");
        return null;
    }
    if (!std.mem.eql(u8, argv[1], "--")) {
        builtins.fail(sh, "getopts", "-{c}: invalid option", .{argv[1][1]});
        sh.usage("getopts: usage: getopts optstring name [arg ...]", .{});
        return null;
    }
    const out = try sh.alloc().alloc(Bytes, argv.len - 1);
    out[0] = argv[0];
    @memcpy(out[1..], argv[2..]);
    return out;
}

/// `getopts optstring name [arg ...]`.
pub fn getopts(sh: *Shell, index: u32, all: []const Bytes) Error!?u8 {
    assert(all.len > 0);
    assert(index < sh.frames.items.len);
    const argv = try ownOptions(sh, all) orelse return 2;
    if (argv.len < 3) {
        sh.usage("getopts: usage: getopts optstring name [arg ...]", .{});
        return 2;
    }
    const a = sh.alloc();
    const silent = argv[1].len > 0 and argv[1][0] == ':';
    const spec = if (silent) argv[1][1..] else argv[1];
    const name = argv[2];
    var words: std.ArrayList(Bytes) = .empty;
    try words.append(a, sh.env.arg0);
    try words.appendSlice(a, if (argv.len > 3) argv[3..] else sh.env.positional.items);
    const opterr_text = sh.scalar("OPTERR") orelse "1";
    const opterr = !silent and (std.fmt.parseInt(i64, opterr_text, 10) catch 0) != 0;
    const r = try scan(sh, words.items, spec, opterr);
    const optind = try a.print("{d}", .{sh.env.getopt.index});
    try sh.setVar("OPTIND", .{ .value = optind, .getopts = true });
    const letter = try a.dupe(u8, &.{r.optopt});
    const c = r.c orelse {
        sh.env.vars.remove("OPTARG");
        _ = try bind(sh, name, "?");
        return 1;
    };
    if (c == '?' and r.optarg == null) {
        const status = try bind(sh, name, "?");
        if (silent) try sh.setVar("OPTARG", .{ .value = letter }) else sh.env.vars.remove("OPTARG");
        return status;
    }
    if (c == '?' and r.optarg.?.len == 0) {
        const status = try bind(sh, name, if (silent) ":" else "?");
        if (silent) try sh.setVar("OPTARG", .{ .value = letter }) else sh.env.vars.remove("OPTARG");
        return status;
    }
    if (r.optarg) |v| try sh.setVar("OPTARG", .{ .value = v }) else sh.env.vars.remove("OPTARG");
    return try bind(sh, name, try a.dupe(u8, &.{c}));
}
