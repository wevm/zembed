//! Runs the shell conformance corpus on Zembed's shell: `zig build test:shell:conformance`.
//!
//! `tests/shell` vendors the cases and the GNU bash 5.3 goldens of earendil-works/psh at
//! `234d9a99` (README.md there names each source and license). Each case runs in a fresh
//! private volume, with its files under `/work/case`, as psh's runner gives each case a fresh
//! directory. A case passes when its exit status, stdout and the files it left match the
//! golden after normalization. Stderr counts as its own score, as psh scores it.
//!
//! Normalizations, each also applied by psh's runner (`crates/psh-spec/src/normalize.rs`):
//! the case directory reads `<case>`, the home directory `<home>`, the Oils tree `<repo>`, the
//! helper directory `<bin>` and the shell's path `<sh>`. The shell runs as `bash`, so its
//! messages carry the golden's name and no `<sh>` rewrite of message prefixes is needed.
//!
//! `tests/shell/groups.txt` names the skipped cases, whose bash result is not reproducible
//! or which need a terminal, and labels the rest with categories. Every other case counts
//! toward the headline, "matches bash 5.3: N/M". Workers run
//! the cases in child processes, so a crash fails one case and the run goes on.
//! `tests/shell/expected-failures.txt` lists every failing case. The run fails when a case
//! outside the list fails or a listed case passes. `--update` rewrites the list and
//! `tests/shell/score.md`, the recorded score.
//!
//! `--kcov DIR` starts each worker under kcov, which writes its share's line coverage of `src`
//! to `DIR/worker-K`, and merges them into `DIR/all`. kcov follows no exec, so the parent cannot
//! trace its workers.
//!
//! shellspec ROOT EXPECTED [--update] [--only PREFIX] [--jobs N] [--kcov DIR]
//! shellspec --worker ROOT LIST OUT
//! shellspec --case ROOT ID
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const shell = @import("shell");
const files = @import("files");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Suite = enum { oils, brush, agent, utils };
const Dialect = enum { gnu, bsd, both };

/// A file a case seeds. brush marks a script it runs by path `executable`.
const CaseFile = struct { path: Bytes, contents: Bytes, executable: bool = false };

const Case = struct {
    id: Bytes,
    suite: Suite,
    /// The source file's id within its suite, such as `alias` or `compat/arrays`.
    file: Bytes,
    index: u32,
    name: Bytes,
    script: Bytes,
    /// Arguments after the shell's name.
    args: []const Bytes = &.{},
    stdin: Bytes = "",
    env: []const CaseFile = &.{},
    files: []const CaseFile = &.{},
    home_dir: ?Bytes = null,
    tags: []const Bytes = &.{},
    expect: Dialect = .gnu,
    ignore_stdout: bool = false,
    /// The seconds the recorder let bash run, with `timeout` as its status after them.
    timeout_s: u32 = 10,
    /// The case starts with an empty `_tmp` directory, which the comparison leaves out.
    tmp: bool = false,
};

const Golden = struct {
    index: u32,
    status: Bytes,
    stdout: Bytes,
    stderr: Bytes,
    /// The file blocks as recorded, which observed files are written to match.
    files: Bytes,
};

/// Splits `text` into lines that keep their newline.
fn lines(arena: Allocator, text: Bytes) ![]Bytes {
    assert(text.len <= max_len);
    var out: std.ArrayList(Bytes) = .empty;
    var start: u32 = 0;
    var i: u32 = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '\n') continue;
        try out.append(arena, text[start .. i + 1]);
        assert(out.items.len > 0);
        start = i + 1;
    }
    if (start < text.len) try out.append(arena, text[start..]);
    assert(out.items.len <= text.len);
    return out.items;
}

const OilsCase = struct { name: Bytes, code: Bytes, expect: Dialect };

/// The tokens of Oils' `test/sh_spec.py`, which decides where each case's code ends.
const Tok = union(enum) {
    begin: Bytes,
    key: struct { name: Bytes, value: Bytes },
    multiline,
    end,
    plain: Bytes,
    eof,
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Matches `## [QUALIFIER SHELLS ]NAME: VALUE` and returns the name and the value.
fn keyValue(line: Bytes) ?[2]Bytes {
    assert(line.len <= max_len);
    if (!std.mem.startsWith(u8, line, "##")) return null;
    const rest = line[2..];
    assert(rest.len <= line.len);
    const after = std.mem.trimStart(u8, rest, " \t");
    if (after.len == rest.len) return null;
    var body = after;
    for ([_]Bytes{ "OK", "BUG", "N-I" }) |q| {
        if (!std.mem.startsWith(u8, after, q)) continue;
        var n: u32 = @intCast(q.len);
        const numbered = after.len > n + 1 and after[n] == '-' and std.ascii.isDigit(after[n + 1]);
        if (!std.mem.eql(u8, q, "N-I") and numbered) n += 2;
        const r = after[n..];
        const r2 = std.mem.trimStart(u8, r, " \t");
        if (r2.len == r.len) break;
        var sn: u32 = 0;
        while (sn < r2.len and (isWord(r2[sn]) or r2[sn] == '+' or r2[sn] == '/')) sn += 1;
        const r4 = std.mem.trimStart(u8, r2[sn..], " \t");
        if (sn > 0 and r4.len < r2.len - sn and key(r4) != null) body = r4;
        break;
    }
    const n = key(body) orelse return null;
    return .{ body[0..n], std.mem.trimStart(u8, body[n + 1 ..], " \t") };
}

/// Returns the length of a leading `[\w-]+` followed by `:`.
fn key(s: Bytes) ?u32 {
    assert(s.len <= max_len);
    var n: u32 = 0;
    while (n < s.len and (isWord(s[n]) or s[n] == '-')) n += 1;
    assert(n <= s.len);
    if (n == 0 or n >= s.len or s[n] != ':') return null;
    return n;
}

fn classify(line: Bytes, raw: bool) ?Tok {
    assert(line.len <= max_len);
    if (!raw and std.mem.trim(u8, line, " \t\r\n").len == 0) return null;
    if (std.mem.startsWith(u8, line, "####")) {
        return .{ .begin = std.mem.trim(u8, line[4..], " \t\r\n") };
    }
    const body = std.mem.trimEnd(u8, line, "\n");
    assert(body.len <= line.len);
    if (keyValue(body)) |kv| {
        if (std.mem.eql(u8, kv[0], "STDOUT") or std.mem.eql(u8, kv[0], "STDERR")) return .multiline;
        return .{ .key = .{ .name = kv[0], .value = kv[1] } };
    }
    if (std.mem.startsWith(u8, body, "##")) {
        const r = std.mem.trimStart(u8, body[2..], " \t");
        if (std.mem.startsWith(u8, r, "END")) return .end;
    }
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "#")) return null;
    return .{ .plain = line };
}

const Tokens = struct {
    lines: []Bytes,
    next: u32 = 0,
    cur: Tok = .eof,

    fn advance(t: *Tokens, raw: bool) void {
        assert(t.lines.len <= max_len);
        assert(t.next <= t.lines.len);
        while (t.next < t.lines.len) {
            const line = t.lines[t.next];
            t.next += 1;
            if (classify(line, raw)) |tok| {
                t.cur = tok;
                return;
            }
        }
        t.cur = .eof;
    }

    /// Consumes contiguous metadata and returns a `## code:` value and an `## expect:` value.
    fn meta(t: *Tokens, expect: *Dialect) ?Bytes {
        assert(t.next <= t.lines.len);
        assert(t.lines.len <= max_len);
        var code: ?Bytes = null;
        for (0..t.lines.len + 1) |_| switch (t.cur) {
            .multiline => while (true) {
                t.advance(true);
                switch (t.cur) {
                    .plain => {},
                    .end => {
                        t.advance(false);
                        break;
                    },
                    else => break,
                }
            },
            .key => |kv| {
                if (std.mem.eql(u8, kv.name, "code")) code = kv.value;
                if (std.mem.eql(u8, kv.name, "expect")) {
                    if (std.mem.startsWith(u8, kv.value, "gnu")) expect.* = .gnu;
                    if (std.mem.startsWith(u8, kv.value, "bsd")) expect.* = .bsd;
                }
                t.advance(false);
            },
            else => return code,
        };
        unreachable;
    }
};

/// Reads Oils' spec format with the rules of `test/sh_spec.py`: comment lines drop even
/// inside code, and blank lines before the next case belong to the code.
/// `tmp` reports the file's `## legacy_tmp_dir: yes`, which gives each case a `_tmp` directory.
fn parseOils(arena: Allocator, text: Bytes, default: Dialect, tmp: *bool) ![]OilsCase {
    assert(text.len <= max_len);
    var t: Tokens = .{ .lines = try lines(arena, text) };
    t.advance(false);
    while (t.cur == .key) {
        const kv = t.cur.key;
        const legacy = std.mem.eql(u8, kv.name, "legacy_tmp_dir");
        if (legacy and std.mem.eql(u8, kv.value, "yes")) tmp.* = true;
        t.advance(false);
    }
    var out: std.ArrayList(OilsCase) = .empty;
    for (0..t.lines.len + 1) |_| {
        const name = switch (t.cur) {
            .eof => return out.items,
            .begin => |d| d,
            else => {
                std.debug.print("line {d}: {s}\n", .{ t.next, @tagName(t.cur) });
                return error.CaseHeader;
            },
        };
        t.advance(false);
        var expect = default;
        const code = t.meta(&expect) orelse code: {
            var code: std.ArrayList(u8) = .empty;
            if (t.cur != .plain) return error.CaseCode;
            while (t.cur == .plain) {
                try code.appendSlice(arena, t.cur.plain);
                assert(code.items.len >= t.cur.plain.len);
                assert(code.items.len >= t.cur.plain.len);
                t.advance(true);
            }
            _ = t.meta(&expect);
            break :code code.items;
        };
        try out.append(arena, .{ .name = name, .code = code, .expect = expect });
    }
    unreachable;
}

/// One line of a brush YAML file, without its indentation and newline.
const Line = struct { indent: u32, text: Bytes, raw: Bytes };

const Pair = struct { key: Bytes, text: Bytes };
const Item = struct { text: ?Bytes = null, pairs: []const Pair = &.{} };

/// The YAML subset brush's case files use: maps, sequences of scalars or flat maps, flow
/// sequences of scalars, quoted and plain scalars, and literal blocks. The loader checks the
/// case count of every file against its golden, which catches a misread file.
const Yaml = struct {
    arena: Allocator,
    lines: []const Line,
    i: u32 = 0,

    fn init(arena: Allocator, text: Bytes) !Yaml {
        assert(text.len <= max_len);
        const raw = try lines(arena, text);
        const out = try arena.alloc(Line, raw.len);
        assert(out.len == raw.len);
        for (raw, out) |r, *line| {
            const body = std.mem.trimEnd(u8, r, "\r\n");
            const rest = std.mem.trimStart(u8, body, " ");
            line.* = .{ .indent = @intCast(body.len - rest.len), .text = rest, .raw = body };
        }
        return .{ .arena = arena, .lines = out };
    }

    fn blank(line: Line) bool {
        return line.text.len == 0 or line.text[0] == '#';
    }

    /// Skips blank and comment lines and returns the next line, if any.
    fn peek(y: *Yaml) ?Line {
        assert(y.i <= y.lines.len);
        assert(y.lines.len <= max_len);
        while (y.i < y.lines.len and blank(y.lines[y.i])) y.i += 1;
        return if (y.i < y.lines.len) y.lines[y.i] else null;
    }

    /// Reads a scalar whose text starts with `inline` on a line indented by `indent`.
    fn scalar(y: *Yaml, indent: u32, inline_text: Bytes) !Bytes {
        assert(y.i <= y.lines.len);
        assert(inline_text.len <= max_len);
        const v = std.mem.trim(u8, inline_text, " ");
        if (v.len > 0 and v[0] == '|') return y.block(indent, v[1..]);
        if (v.len > 0 and (v[0] == '"' or v[0] == '\'')) return quoted(y.arena, v);
        const comment = std.mem.find(u8, v, " #") orelse v.len;
        return std.mem.trimEnd(u8, v[0..comment], " ");
    }

    fn block(y: *Yaml, indent: u32, chomp: Bytes) !Bytes {
        assert(y.i <= y.lines.len);
        assert(chomp.len <= max_len);
        var out: std.ArrayList(u8) = .empty;
        var at: ?u32 = null;
        while (y.i < y.lines.len) : (y.i += 1) {
            const line = y.lines[y.i];
            if (line.text.len == 0) {
                const extra = if (at) |a| (if (line.raw.len > a) line.raw[a..] else "") else "";
                try out.appendSlice(y.arena, extra);
                assert(out.items.len >= extra.len);
                try out.append(y.arena, '\n');
                continue;
            }
            if (line.indent <= indent) break;
            if (at == null) at = line.indent;
            if (line.indent < at.?) break;
            try out.appendSlice(y.arena, line.raw[at.?..]);
            try out.append(y.arena, '\n');
        }
        var text = out.items;
        if (std.mem.startsWith(u8, chomp, "+")) return text;
        while (text.len > 0 and text[text.len - 1] == '\n') text.len -= 1;
        if (std.mem.startsWith(u8, chomp, "-") or text.len == 0) return text;
        return out.items[0 .. text.len + 1];
    }

    /// Reads a sequence or a map of scalars below a key at `indent` with no inline value.
    fn nested(y: *Yaml, indent: u32) ![]const Item {
        assert(y.i <= y.lines.len);
        assert(y.lines.len <= max_len);
        var items: std.ArrayList(Item) = .empty;
        const first = y.peek() orelse return items.items;
        const below = first.indent == indent and !dash(first.text);
        if (first.indent < indent or below) return items.items;
        if (!dash(first.text)) return y.pairsAsItems(first.indent);
        const at = first.indent;
        while (y.peek()) |line| {
            if (line.indent != at or !dash(line.text)) break;
            y.i += 1;
            const rest = std.mem.trimStart(u8, line.text[1..], " ");
            if (key(rest) != null and rest.len > 0 and rest[0] != '"' and rest[0] != '\'') {
                const n = key(rest).?;
                var map: std.ArrayList(Pair) = .empty;
                const text = try y.scalar(at + 2, rest[n + 1 ..]);
                try map.append(y.arena, .{ .key = rest[0..n], .text = text });
                assert(map.items.len > 0);
                try map.appendSlice(y.arena, try y.pairs(at + 2));
                try items.append(y.arena, .{ .pairs = map.items });
            } else try items.append(y.arena, .{ .text = try y.scalar(at, rest) });
        }
        return items.items;
    }

    fn pairsAsItems(y: *Yaml, indent: u32) ![]const Item {
        assert(y.i <= y.lines.len);
        assert(y.lines.len <= max_len);
        const out = try y.arena.alloc(Item, 1);
        out[0] = .{ .pairs = try y.pairs(indent) };
        return out;
    }

    /// Reads `key: scalar` lines at exactly `indent`.
    fn pairs(y: *Yaml, indent: u32) ![]const Pair {
        assert(y.i <= y.lines.len);
        assert(y.lines.len <= max_len);
        var out: std.ArrayList(Pair) = .empty;
        while (y.peek()) |line| {
            if (line.indent != indent or dash(line.text)) break;
            const n = key(line.text) orelse break;
            y.i += 1;
            const text = try y.scalar(indent, line.text[n + 1 ..]);
            try out.append(y.arena, .{ .key = line.text[0..n], .text = text });
        }
        return out.items;
    }

    fn dash(text: Bytes) bool {
        assert(text.len <= max_len);
        return std.mem.eql(u8, text, "-") or std.mem.startsWith(u8, text, "- ");
    }

    /// Skips the value of a key at `indent`.
    fn skip(y: *Yaml, indent: u32) void {
        assert(y.i <= y.lines.len);
        assert(y.lines.len <= max_len);
        while (y.i < y.lines.len) : (y.i += 1) {
            const line = y.lines[y.i];
            if (blank(line)) continue;
            if (line.indent < indent or (line.indent == indent and !dash(line.text))) return;
        }
    }
};

fn quoted(arena: Allocator, v: Bytes) !Bytes {
    assert(v.len <= max_len);
    assert(v.len > 0);
    const q = v[0];
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 1;
    while (i < v.len) : (i += 1) {
        const c = v[i];
        if (c == q) {
            if (q == '\'' and i + 1 < v.len and v[i + 1] == '\'') {
                try out.append(arena, '\'');
                assert(out.items.len > 0);
                i += 1;
                continue;
            }
            return out.items;
        }
        if (q == '"' and c == '\\' and i + 1 < v.len) {
            i += 1;
            try out.append(arena, switch (v[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'e' => 0x1b,
                '0' => 0,
                else => v[i],
            });
            continue;
        }
        try out.append(arena, c);
    }
    return error.UnterminatedQuote;
}

/// Splits a one-line flow sequence such as `["-c", "echo"]`.
fn flow(arena: Allocator, v: Bytes) ![]const Bytes {
    assert(v.len <= max_len);
    assert(v[0] == '[');
    var out: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    while (i < v.len) {
        while (i < v.len and (v[i] == ' ' or v[i] == ',')) i += 1;
        assert(i <= v.len);
        if (i >= v.len or v[i] == ']') break;
        const start = i;
        if (v[i] == '"' or v[i] == '\'') {
            const q = v[i];
            i += 1;
            while (i < v.len and v[i] != q) : (i += 1) if (v[i] == '\\' and q == '"') {
                i += 1;
            };
            i += 1;
            try out.append(arena, try quoted(arena, v[start..i]));
        } else {
            while (i < v.len and v[i] != ',' and v[i] != ']') i += 1;
            try out.append(arena, std.mem.trim(u8, v[start..i], " "));
        }
    }
    return out.items;
}

/// The files a brush case writes before it runs, from `test_files` or `common_test_files`.
fn caseFiles(arena: Allocator, items: []const Item, dir: Bytes, io: std.Io) ![]const CaseFile {
    assert(items.len <= max_len);
    assert(dir.len <= max_len);
    var out: std.ArrayList(CaseFile) = .empty;
    for (items) |item| {
        var path: ?Bytes = null;
        var contents: Bytes = "";
        var executable = false;
        for (item.pairs) |p| {
            if (std.mem.eql(u8, p.key, "path")) path = p.text;
            if (std.mem.eql(u8, p.key, "executable")) executable = std.mem.eql(u8, p.text, "true");
            if (std.mem.eql(u8, p.key, "contents")) contents = p.text;
            if (std.mem.eql(u8, p.key, "source_path")) {
                const full = try std.fs.path.join(arena, &.{ dir, p.text });
                contents = try std.Io.Dir.cwd().readFileAlloc(io, full, arena, .limited(1 << 20));
            }
        }
        const name = path orelse return error.FileWithoutPath;
        try out.append(arena, .{ .path = name, .contents = contents, .executable = executable });
        assert(out.items.len > 0);
    }
    return out.items;
}

const BrushCase = struct {
    name: Bytes = "(unnamed)",
    args: []const Bytes = &.{},
    stdin: Bytes = "",
    env: []const CaseFile = &.{},
    files: []const CaseFile = &.{},
    home_dir: ?Bytes = null,
    tags: []const Bytes = &.{},
    ignore_stdout: bool = false,
    /// psh's runner gives a brush case 15 seconds (`BRUSH_TIMEOUT` in `case.rs`).
    timeout_s: u32 = 15,
};

fn parseBrush(arena: Allocator, io: std.Io, text: Bytes, dir: Bytes) ![]BrushCase {
    assert(text.len <= max_len);
    assert(dir.len <= max_len);
    var y = try Yaml.init(arena, text);
    var common: []const CaseFile = &.{};
    var out: std.ArrayList(BrushCase) = .empty;
    while (y.peek()) |line| {
        if (line.indent != 0) return error.Indentation;
        assert(line.indent == 0);
        const n = key(line.text) orelse return error.TopLevelKey;
        y.i += 1;
        const name = line.text[0..n];
        if (std.mem.eql(u8, name, "common_test_files")) {
            common = try caseFiles(arena, try y.nested(0), dir, io);
        } else if (std.mem.eql(u8, name, "cases")) {
            const first = y.peek() orelse break;
            while (y.peek()) |item| {
                if (item.indent != first.indent or !Yaml.dash(item.text)) break;
                try out.append(arena, try brushCase(arena, io, &y, item.indent, dir));
            }
        } else y.skip(0);
    }
    for (out.items) |*c| c.files = try std.mem.concat(arena, CaseFile, &.{ common, c.files });
    return out.items;
}

/// Reads one `- name: ...` item of `cases` whose dash sits at `at`.
fn brushCase(arena: Allocator, io: std.Io, y: *Yaml, at: u32, dir: Bytes) !BrushCase {
    assert(y.i <= y.lines.len);
    assert(dir.len <= max_len);
    var c: BrushCase = .{};
    var tags: std.ArrayList(Bytes) = .empty;
    var first = true;
    while (y.peek()) |line| {
        const text = if (first) std.mem.trimStart(u8, line.text[1..], " ") else line.text;
        if (!first and (line.indent != at + 2 or Yaml.dash(line.text))) break;
        first = false;
        const n = looseKey(text) orelse return error.CaseKey;
        y.i += 1;
        const name = text[0..n];
        assert(name.len <= text.len);
        const value = std.mem.trim(u8, text[n + 1 ..], " ");
        if (value.len > 0 and value[0] == '[') {
            if (std.mem.eql(u8, name, "args")) c.args = try flow(arena, value);
            continue;
        }
        if (value.len == 0 and y.peek() != null and std.mem.startsWith(u8, y.peek().?.text, "[")) {
            var joined: std.ArrayList(u8) = .empty;
            while (y.peek()) |next| {
                y.i += 1;
                try joined.appendSlice(arena, next.text);
                try joined.append(arena, ' ');
                if (std.mem.endsWith(u8, std.mem.trimEnd(u8, next.text, " "), "]")) break;
            }
            if (std.mem.eql(u8, name, "args")) c.args = try flow(arena, joined.items);
            continue;
        }
        if (value.len == 0) {
            const items = try y.nested(at + 2);
            if (std.mem.eql(u8, name, "args")) {
                const args = try arena.alloc(Bytes, items.len);
                for (items, args) |item, *a| a.* = item.text orelse "";
                c.args = args;
            }
            if (std.mem.eql(u8, name, "test_files")) c.files = try caseFiles(arena, items, dir, io);
            if (std.mem.eql(u8, name, "env") and items.len == 1) {
                const env = try arena.alloc(CaseFile, items[0].pairs.len);
                for (items[0].pairs, env) |p, *e| e.* = .{ .path = p.key, .contents = p.text };
                c.env = env;
            }
            continue;
        }
        const scalar = try y.scalar(at + 2, value);
        const yes = std.mem.eql(u8, scalar, "true");
        if (std.mem.eql(u8, name, "name")) c.name = scalar;
        if (std.mem.eql(u8, name, "stdin")) c.stdin = scalar;
        if (std.mem.eql(u8, name, "home_dir")) c.home_dir = scalar;
        if (std.mem.eql(u8, name, "ignore_stdout")) c.ignore_stdout = yes;
        if (std.mem.eql(u8, name, "timeout_in_seconds")) {
            c.timeout_s = std.fmt.parseInt(u32, scalar, 10) catch return error.CaseKey;
        }
        if (std.mem.eql(u8, name, "pty") and yes) try tags.append(arena, "pty");
    }
    for (c.args) |a| if (std.mem.eql(u8, a, "-i")) try tags.append(arena, "interactive");
    c.tags = tags.items;
    return c;
}

/// Returns the length of a key in `key: value`, where a key is any text before `: `, as
/// psh's YAML reader takes it (`find_key` in `crates/psh-spec/src/yaml.rs`).
fn looseKey(text: Bytes) ?u32 {
    assert(text.len <= max_len);
    const colon = std.mem.findScalar(u8, text, ':') orelse return null;
    if (colon + 1 < text.len and text[colon + 1] != ' ') return null;
    return @intCast(colon);
}

/// Reads a golden file: `=== N: name`, `status:`, then byte blocks of `|` and `\` lines.
fn parseGoldens(arena: Allocator, text: Bytes) ![]Golden {
    assert(text.len <= max_len);
    var out: std.ArrayList(Golden) = .empty;
    var block: ?*std.ArrayList(u8) = null;
    var stdout: std.ArrayList(u8) = .empty;
    var stderr: std.ArrayList(u8) = .empty;
    var other: std.ArrayList(u8) = .empty;
    var tree: std.ArrayList(u8) = .empty;
    for (try lines(arena, text)) |full| {
        const line = std.mem.trimEnd(u8, full, "\n");
        assert(line.len <= full.len);
        assert(line.len <= full.len);
        if (std.mem.startsWith(u8, line, "=== ")) {
            try finish(arena, &out, &stdout, &stderr, &tree);
            const colon = std.mem.findScalar(u8, line, ':') orelse return error.GoldenHeader;
            const index = try std.fmt.parseInt(u32, line[4..colon], 10);
            try out.append(arena, .{
                .index = index,
                .status = "",
                .stdout = "",
                .stderr = "",
                .files = "",
            });
            block = null;
        } else if (std.mem.startsWith(u8, line, "status: ")) {
            out.items[out.items.len - 1].status = line[8..];
        } else if (std.mem.startsWith(u8, line, "--- ")) {
            const what = line[4..];
            block = &tree;
            if (std.mem.eql(u8, what, "stdout")) block = &stdout;
            if (std.mem.eql(u8, what, "stderr")) block = &stderr;
            if (std.mem.eql(u8, what, "bash-n stderr")) block = &other;
            if (block == &tree) try tree.appendSlice(arena, full);
        } else if (line.len == 0 or line[0] == '#') {
            continue;
        } else if (block) |b| {
            if (b == &tree) try tree.appendSlice(arena, full) else try unescape(arena, b, line);
        }
    }
    try finish(arena, &out, &stdout, &stderr, &tree);
    return out.items;
}

fn finish(
    arena: Allocator,
    out: *std.ArrayList(Golden),
    stdout: *std.ArrayList(u8),
    stderr: *std.ArrayList(u8),
    tree: *std.ArrayList(u8),
) !void {
    if (out.items.len == 0) return;
    assert(out.items.len != 0);
    const g = &out.items[out.items.len - 1];
    g.stdout = try arena.dupe(u8, stdout.items);
    g.stderr = try arena.dupe(u8, stderr.items);
    g.files = try arena.dupe(u8, tree.items);
    stdout.clearRetainingCapacity();
    assert(stdout.items.len == 0);
    stderr.clearRetainingCapacity();
    tree.clearRetainingCapacity();
}

/// Appends one block line: `|text`, `\escaped`, or the no-newline marker.
fn unescape(arena: Allocator, out: *std.ArrayList(u8), line: Bytes) !void {
    assert(line.len <= max_len);
    if (std.mem.eql(u8, line, "~ no newline at end")) {
        if (out.items.len > 0) out.items.len -= 1;
        return;
    }
    if (line.len == 0) return error.GoldenLine;
    assert(line.len != 0);
    if (line[0] == '|') {
        try out.appendSlice(arena, line[1..]);
    } else if (line[0] == '\\') {
        var i: u32 = 1;
        while (i < line.len) : (i += 1) {
            if (line[i] != '\\') {
                try out.append(arena, line[i]);
            } else if (i + 1 < line.len and line[i + 1] == 'x') {
                try out.append(arena, try std.fmt.parseInt(u8, line[i + 2 .. i + 4], 16));
                i += 3;
            } else {
                try out.append(arena, '\\');
                i += 1;
            }
        }
    } else return error.GoldenLine;
    try out.append(arena, '\n');
}

/// Writes bytes as a golden block, as psh's `golden::write_block` does.
fn writeBlock(arena: Allocator, out: *std.ArrayList(u8), data: Bytes) !void {
    assert(data.len <= max_len);
    if (data.len == 0) return;
    assert(data.len != 0);
    const ends = data[data.len - 1] == '\n';
    const body = if (ends) data[0 .. data.len - 1] else data;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        if (plain(line)) {
            try out.append(arena, '|');
            try out.appendSlice(arena, line);
        } else {
            try out.append(arena, '\\');
            for (line) |b| switch (b) {
                '\\' => try out.appendSlice(arena, "\\\\"),
                '\t', 0x20...0x5b, 0x5d...0x7e => try out.append(arena, b),
                else => try out.print(arena, "\\x{x:0>2}", .{b}),
            };
        }
        try out.append(arena, '\n');
    }
    if (!ends) try out.appendSlice(arena, "~ no newline at end\n");
}

/// Valid UTF-8 without control characters other than tab.
fn plain(line: Bytes) bool {
    assert(line.len <= max_len);
    if (!std.unicode.utf8ValidateSlice(line)) return false;
    var it = std.unicode.Utf8View.initUnchecked(line).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == '\t') continue;
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp < 0xa0)) return false;
    }
    return true;
}

/// Lists the files below `dir` that end in `ext`, as sorted ids without the extension.
fn listIds(io: std.Io, arena: Allocator, dir: Bytes, ext: Bytes) ![]Bytes {
    assert(dir.len <= max_len);
    assert(ext.len <= max_len);
    var out: std.ArrayList(Bytes) = .empty;
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var walker = try d.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ext)) continue;
        try out.append(arena, try arena.dupe(u8, entry.path[0 .. entry.path.len - ext.len]));
    }
    std.mem.sort(Bytes, out.items, {}, lessBytes);
    return out.items;
}

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

fn readAll(io: std.Io, arena: Allocator, path: Bytes) ![]u8 {
    assert(path.len <= max_len);
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
}

fn lessBytes(_: void, a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.lessThan(u8, a, b);
}

const Corpus = struct {
    cases: []Case,
    goldens: []Golden,
    /// The BSD golden of each case, for the utilities only.
    bsd: []?Golden,
};

const sources = [_]struct { suite: Suite, dir: Bytes, ext: Bytes }{
    .{ .suite = .oils, .dir = "oils/spec", .ext = ".test.sh" },
    .{ .suite = .brush, .dir = "brush/brush-shell/tests/cases", .ext = ".yaml" },
    .{ .suite = .agent, .dir = "agent", .ext = ".test.sh" },
    .{ .suite = .utils, .dir = "utils", .ext = ".test.sh" },
};

/// Loads every case with its golden. A file whose case count differs from its golden's
/// stops the run, since every later index would pair a case with another's golden.
fn load(io: std.Io, arena: Allocator, root: Bytes) !Corpus {
    var cases: std.ArrayList(Case) = .empty;
    var goldens: std.ArrayList(Golden) = .empty;
    var bsd: std.ArrayList(?Golden) = .empty;
    for (sources) |source| {
        const dir = try std.fs.path.join(arena, &.{ root, source.dir });
        for (try listIds(io, arena, dir, source.ext)) |file| {
            const path = try arena.print("{s}/{s}{s}", .{ dir, file, source.ext });
            const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20));
            const suite = @tagName(source.suite);
            const at = .{ root, suite, file };
            const golden_path = try arena.print("{s}/goldens/{s}/{s}.golden", at);
            const golden_text = try readAll(io, arena, golden_path);
            const recorded = try parseGoldens(arena, golden_text);
            const before = cases.items.len;
            const parent = std.fs.path.dirname(path).?;
            appendCases(arena, io, &cases, source.suite, file, text, parent) catch |err| {
                std.debug.print("{s}: {s}\n", .{ path, @errorName(err) });
                return err;
            };
            const added = cases.items[before..];
            assert(added.len <= cases.items.len);
            if (added.len != recorded.len) {
                const counts = .{ path, added.len, recorded.len };
                std.debug.print("{s}: {d} cases, {d} goldens\n", counts);
                return error.GoldenCount;
            }
            try goldens.appendSlice(arena, recorded);
            const bsd_path = try arena.print("{s}/goldens/utils-bsd/{s}.golden", .{ root, file });
            const utility = source.suite == .utils;
            const bsd_read = if (utility) readAll(io, arena, bsd_path) else error.NotUtility;
            const bsd_text: ?Bytes = bsd_read catch null;
            const other = if (bsd_text) |t| try parseGoldens(arena, t) else &.{};
            for (added) |c| {
                try bsd.append(arena, if (c.index < other.len) other[c.index] else null);
            }
        }
    }
    assert(cases.items.len == goldens.items.len);
    assert(cases.items.len == bsd.items.len);
    return .{ .cases = cases.items, .goldens = goldens.items, .bsd = bsd.items };
}

fn appendCases(
    arena: Allocator,
    io: std.Io,
    out: *std.ArrayList(Case),
    suite: Suite,
    file: Bytes,
    text: Bytes,
    dir: Bytes,
) !void {
    assert(file.len <= max_len);
    const start: u32 = @intCast(out.items.len);
    if (suite == .brush) {
        for (try parseBrush(arena, io, text, dir), 0..) |c, i| try out.append(arena, .{
            .id = try arena.print("brush/{s}/{d}", .{ file, i }),
            .suite = suite,
            .file = file,
            .index = @intCast(i),
            .name = c.name,
            .script = if (c.args.len > 1 and eql(c.args[0], "-c")) c.args[1] else c.stdin,
            .args = c.args,
            .stdin = c.stdin,
            .env = c.env,
            .files = c.files,
            .home_dir = c.home_dir,
            .tags = c.tags,
            .ignore_stdout = c.ignore_stdout,
            .timeout_s = c.timeout_s,
        });
    } else {
        const default: Dialect = if (suite == .utils) .both else .gnu;
        var tmp = false;
        const parsed = try parseOils(arena, text, default, &tmp);
        for (parsed, 0..) |c, i| {
            const dash_c = suite == .agent or suite == .utils;
            const pair = try arena.dupe(Bytes, &.{ "-c", c.code });
            const args: []const Bytes = if (dash_c) pair else &.{};
            try out.append(arena, .{
                .id = try arena.print("{s}/{s}/{d}", .{ @tagName(suite), file, i }),
                .suite = suite,
                .file = file,
                .index = @intCast(i),
                .name = c.name,
                .script = c.code,
                .args = args,
                .stdin = if (dash_c) "" else c.code,
                .expect = c.expect,
                .tmp = tmp,
            });
        }
    }
    assert(out.items.len >= start);
}

/// A skipped case leaves the denominator. A category only labels a counted case.
const Group = union(enum) { active, skip: Bytes, category: Bytes };

const Rule = struct { group: Group, pattern: Bytes };

fn parseGroups(arena: Allocator, text: Bytes) ![]Rule {
    assert(text.len <= max_len);
    var out: std.ArrayList(Rule) = .empty;
    var group: ?Group = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        assert(line.len <= raw.len);
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            const close = std.mem.findScalar(u8, line, ']') orelse return error.GroupHeader;
            const head = line[1..close];
            if (std.mem.eql(u8, head, "skip")) {
                group = .{ .skip = std.mem.trim(u8, line[close + 1 ..], " ") };
            } else if (std.mem.startsWith(u8, head, "category ")) {
                group = .{ .category = head[9..] };
            } else return error.GroupHeader;
            continue;
        }
        const current = group orelse return error.RuleOutsideGroup;
        try out.append(arena, .{ .group = current, .pattern = line });
    }
    return out.items;
}

/// Matches a case id against a glob: `*` within one part, `**` across parts.
fn globId(pattern: Bytes, id: Bytes) bool {
    assert(pattern.len <= max_len);
    assert(id.len <= max_len);
    var p: u32 = 0;
    var s: u32 = 0;
    var star_p: ?u32 = null;
    var star_s: u32 = 0;
    var deep = false;
    for (0..(pattern.len + 1) * (id.len + 1) + 1) |_| {
        if (p < pattern.len and pattern[p] == '*') {
            deep = p + 1 < pattern.len and pattern[p + 1] == '*';
            p += if (deep) 2 else 1;
            star_p = p;
            star_s = s;
            continue;
        }
        if (s == id.len and p == pattern.len) return true;
        if (s < id.len and p < pattern.len and pattern[p] == id[s]) {
            p += 1;
            s += 1;
            continue;
        }
        const sp = star_p orelse return false;
        if (star_s >= id.len or (!deep and id[star_s] == '/')) return false;
        star_s += 1;
        s = star_s;
        p = sp;
    }
    return false;
}

fn groupOf(rules: []const Rule, c: Case) Group {
    assert(c.script.len <= max_len);
    assert(rules.len <= max_len);
    for (rules) |r| {
        const hit = switch (r.pattern[0]) {
            '@' => for (c.tags) |t| {
                if (std.mem.eql(u8, t, r.pattern[1..])) break true;
            } else false,
            '~' => std.mem.find(u8, c.script, r.pattern[1..]) != null or for (c.files) |f| {
                if (std.mem.find(u8, f.contents, r.pattern[1..]) != null) break true;
            } else false,
            else => globId(r.pattern, c.id),
        };
        if (hit) return r.group;
    }
    return .active;
}

/// The volume paths a case sees, each with the placeholder its golden records.
const case_dir = "/work/case";
const home_default = "/work/home";
const repo_dir = "/work/repo";
const bin_dir = "/work/bin";
const sh_path = "/work/bin/bash";
/// The directory that stands for `/tmp`, which the case writes as bash did on its host.
const tmp_dir = "/work/tmp";
// The recording host had no `hexdump`, so the goldens record bash's "command not found".
const access: files.Access = .{ .cwd = case_dir, .read = "/work", .write = "/work" };

/// What one run produced, after normalization.
const Observed = struct {
    status: Bytes,
    stdout: Bytes,
    stderr: Bytes,
    files: Bytes,
};

/// Replaces each run-specific path with its placeholder, longest path first.
fn normalize(arena: Allocator, data: Bytes, home: Bytes) !Bytes {
    assert(data.len <= max_len);
    assert(home.len <= max_len);
    const rules = [_][2]Bytes{
        .{ sh_path, "<sh>" },    .{ case_dir, "<case>" }, .{ home, "<home>" },
        .{ repo_dir, "<repo>" }, .{ bin_dir, "<bin>" },   .{ tmp_dir, "/tmp" },
        // The recording replaced the host's name, which the shell reports as `zembed`.
        .{ "zembed", "<host>" },
    };
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    outer: while (i < data.len) {
        if (data[i] == '/' or data[i] == 'z') for (rules) |r| {
            if (!std.mem.startsWith(u8, data[i..], r[0])) continue;
            try out.appendSlice(arena, r[1]);
            i += @intCast(r[0].len);
            continue :outer;
        };
        try out.append(arena, data[i]);
        assert(out.items.len > 0);
        i += 1;
    }
    return out.items;
}

/// The Python helpers of Oils' `spec/bin`, with Python 2's output, as psh's runner builds
/// them in (`crates/psh-spec/src/helpers.rs`). The shell reaches them as unknown commands.
const Helpers = struct {
    fn command(_: ?*anyopaque, call: shell.Call, out: *std.Io.Writer, err: *std.Io.Writer) ?u8 {
        assert(call.argv.len > 0);
        const name = std.fs.path.basename(call.argv[0]);
        const args = call.argv[1..];
        assert(args.len <= call.argv.len);
        if (std.mem.eql(u8, name, "argv.py")) {
            out.writeByte('[') catch return 1;
            for (args, 0..) |a, i| {
                if (i > 0) out.writeAll(", ") catch return 1;
                repr(out, a) catch return 1;
            }
            out.writeAll("]\n") catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, name, "printenv.py")) {
            for (args) |a| {
                const value = for (call.env) |e| {
                    if (std.mem.eql(u8, e.name, a)) break e.value;
                } else "None";
                out.print("{s}\n", .{value}) catch return 1;
            }
            return 0;
        }
        if (std.mem.eql(u8, name, "stdout_stderr.py")) {
            err.print("{s}\n", .{if (args.len > 1) args[1] else "STDERR"}) catch return 1;
            out.print("{s}\n", .{if (args.len > 0) args[0] else "STDOUT"}) catch return 1;
            if (args.len < 3) return 0;
            return std.fmt.parseInt(u8, std.mem.trim(u8, args[2], " \t\n"), 10) catch 1;
        }
        return null;
    }

    /// Python 2's `repr` of a byte string.
    fn repr(out: *std.Io.Writer, s: Bytes) !void {
        assert(s.len <= max_len);
        const has_single = std.mem.findScalar(u8, s, '\'') != null;
        const q: u8 = if (has_single and std.mem.findScalar(u8, s, '"') == null) '"' else '\'';
        try out.writeByte(q);
        for (s) |b| switch (b) {
            '\\' => try out.writeAll("\\\\"),
            '\t' => try out.writeAll("\\t"),
            '\n' => try out.writeAll("\\n"),
            '\r' => try out.writeAll("\\r"),
            0x20...0x5b, 0x5d...0x7e => {
                if (b == q) try out.writeByte('\\');
                try out.writeByte(b);
            },
            else => try out.print("\\x{x:0>2}", .{b}),
        };
        try out.writeByte(q);
    }
};

/// The environment of a case, as psh's runner builds it per suite.
fn environment(arena: Allocator, c: Case, home: Bytes) ![]const shell.Entry {
    assert(c.script.len <= max_len);
    assert(home.len <= max_len);
    var env: std.ArrayList(shell.Entry) = .empty;
    try env.appendSlice(arena, &.{
        .{ .name = "PATH", .value = bin_dir ++ ":/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" },
        .{ .name = "HOME", .value = home },
        .{ .name = "USER", .value = "spec" },
        .{ .name = "LOGNAME", .value = "spec" },
        .{ .name = "TZ", .value = "UTC" },
    });
    switch (c.suite) {
        .oils => try env.appendSlice(arena, &.{
            .{ .name = "LC_ALL", .value = "C.UTF-8" }, .{ .name = "TMP", .value = case_dir },
            .{ .name = "SH", .value = sh_path },       .{ .name = "REPO_ROOT", .value = repo_dir },
        }),
        .brush => try env.appendSlice(arena, &.{
            .{ .name = "LC_ALL", .value = "C" }, .{ .name = "PS1", .value = "test$ " },
        }),
        .agent, .utils => try env.append(arena, .{ .name = "LC_ALL", .value = "C.UTF-8" }),
    }
    for (c.env) |e| {
        var i: u32 = 0;
        while (i < env.items.len) {
            if (std.mem.eql(u8, env.items[i].name, e.path)) _ = env.orderedRemove(i) else i += 1;
        }
        try env.append(arena, .{ .name = e.path, .value = e.contents });
        assert(env.items.len > 0);
    }
    return env.items;
}

/// Reads the Oils helpers and test data that `$REPO_ROOT` cases source.
fn loadRepo(io: std.Io, arena: Allocator, root: Bytes) ![]const CaseFile {
    assert(root.len <= max_len);
    var out: std.ArrayList(CaseFile) = .empty;
    for ([_]Bytes{ "testdata", "bin" }) |sub| {
        const dir = try arena.print("{s}/oils/spec/{s}", .{ root, sub });
        for (try listIds(io, arena, dir, "")) |name| {
            const path = try arena.print("{s}/{s}", .{ dir, name });
            const data = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
            const target = try arena.print("{s}/spec/{s}/{s}", .{ repo_dir, sub, name });
            const st = try std.Io.Dir.cwd().statFile(io, path, .{});
            const exec = st.permissions.toMode() & 0o100 != 0;
            try out.append(arena, .{ .path = target, .contents = data, .executable = exec });
            assert(out.items.len > 0);
        }
    }
    // The spec files themselves sit beside testdata, as a completion of `spec/` lists them.
    const spec = try arena.print("{s}/oils/spec", .{root});
    for (try listIds(io, arena, spec, ".test.sh")) |id| {
        if (std.mem.findScalar(u8, id, '/') != null) continue;
        const path = try arena.print("{s}/{s}.test.sh", .{ spec, id });
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        const target = try arena.print("{s}/spec/{s}.test.sh", .{ repo_dir, id });
        try out.append(arena, .{ .path = target, .contents = data });
    }
    return out.items;
}

fn seed(volume: *files.Volume, path: Bytes, contents: Bytes) !void {
    assert(path.len <= max_len);
    assert(path[0] == '/');
    _ = try volume.apply(access, .{ .op = .seed, .path = path, .a = contents });
}

/// Runs one case in a fresh volume and returns what it produced, normalized.
fn runCase(gpa: Allocator, arena: Allocator, c: Case, repo: []const CaseFile) !Observed {
    assert(c.script.len <= max_len);
    assert(repo.len <= max_len);
    var volume = files.Volume.init(gpa);
    defer volume.deinit();
    // A fixed clock keeps runs alike. It sits after the dates the cases set with touch, as
    // the recording host's clock did, so a file the case writes is the newest.
    volume.now = case_clock;
    for ([_]Bytes{ case_dir, home_default, bin_dir, tmp_dir }) |dir| {
        _ = try volume.apply(access, .{ .op = .mkdir, .path = dir, .whole = true });
    }
    // Oils' read_from_fd.py prints each descriptor it names, which a shell script can read.
    const reader = bin_dir ++ "/read_from_fd.py";
    try seed(&volume, reader, "for fd in \"$@\"; do printf '%s: ' \"$fd\"; cat <&\"$fd\"; done\n");
    _ = try volume.apply(access, .{ .op = .chmod, .path = reader, .start = 0o755 });
    // Oils' spec/bin/foo=bar is a command whose name holds an equals sign.
    const equals = bin_dir ++ "/foo=bar";
    try seed(&volume, equals, "#!/bin/sh\necho HI\n");
    _ = try volume.apply(access, .{ .op = .chmod, .path = equals, .start = 0o755 });
    const home = if (c.home_dir) |h| try resolve(arena, h) else home_default;
    if (c.tmp) _ = try volume.apply(access, .{ .op = .mkdir, .path = case_dir ++ "/_tmp" });
    for (c.files) |f| {
        const full = try arena.print("{s}/{s}", .{ case_dir, f.path });
        try seed(&volume, full, f.contents);
        const chmod: files.Request = .{ .op = .chmod, .path = full, .start = 0o755 };
        if (f.executable) _ = try volume.apply(access, chmod);
    }
    if (std.mem.find(u8, c.script, "REPO_ROOT") != null) {
        for (repo) |f| {
            try seed(&volume, f.path, f.contents);
            const chmod: files.Request = .{ .op = .chmod, .path = f.path, .start = 0o755 };
            if (f.executable) _ = try volume.apply(access, chmod);
        }
    }
    var result = shell.process(gpa, .{
        .argv = c.args,
        .name = "bash",
        .stdin = c.stdin,
        .env = try environment(arena, c, home),
        .tree = &volume,
        .access = access,
        .tmp = tmp_dir,
        .hidden = &.{"hexdump"},
        .fuel = 200_000_000,
        .memory = 256 << 20,
        .host = .{ .command = Helpers.command },
    }) catch |err| return .{
        .status = try arena.print("refused {s}", .{@errorName(err)}),
        .stdout = "",
        .stderr = "",
        .files = try snapshot(arena, &volume, c, home),
    };
    defer result.deinit();
    return .{
        .status = if (result.elapsed_ns > @as(u64, c.timeout_s) * std.time.ns_per_s)
            "timeout"
        else if (result.signal != 0)
            try arena.print("signal {d}", .{result.signal})
        else
            try arena.print("{d}", .{result.exit_code}),
        .stdout = try normalize(arena, result.stdout, home),
        .stderr = try normalize(arena, result.stderr, home),
        .files = try snapshot(arena, &volume, c, home),
    };
}

/// Joins a case-relative directory to the case directory, as a canonical volume path.
fn resolve(arena: Allocator, rel: Bytes) !Bytes {
    assert(rel.len <= max_len);
    if (std.mem.eql(u8, rel, ".")) return case_dir;
    if (rel.len > 0 and rel[0] == '/') return try arena.print("/work{s}", .{rel});
    return try arena.print("{s}/{s}", .{ case_dir, std.mem.trimEnd(u8, rel, "/") });
}

/// An entry below the case directory. A symbolic link holds its target in `data`.
/// An unreadable file or a special file is `other`, as the recorder could not read it.
/// 2026-01-01T00:00:00Z in nanoseconds, the volume's clock when a case starts.
const case_clock: i64 = 1_767_225_600 * std.time.ns_per_s;

const Found = struct {
    path: Bytes,
    dir: bool,
    data: Bytes,
    link: bool = false,
    other: bool = false,
};

fn lessFound(_: void, a: Found, b: Found) bool {
    assert(a.path.len <= max_len);
    assert(a.data.len <= max_len);
    return std.mem.lessThan(u8, a.path, b.path);
}

/// Writes what the case created or changed below its directory as golden file blocks. The
/// case's own unchanged files, and the directories that hold them, stay out.
fn snapshot(arena: Allocator, volume: *files.Volume, c: Case, home: Bytes) !Bytes {
    assert(c.script.len <= max_len);
    assert(home.len <= max_len);
    var found: std.ArrayList(Found) = .empty;
    var pending: std.ArrayList(Bytes) = .empty;
    try pending.append(arena, case_dir);
    assert(pending.items.len > 0);
    while (pending.pop()) |dir| {
        const reply = volume.apply(access, .{ .op = .list, .path = dir }) catch continue;
        if (reply.count == 0) continue;
        var names = std.mem.splitScalar(u8, try arena.dupe(u8, reply.data), 0);
        while (names.next()) |name| {
            const full = try arena.print("{s}/{s}", .{ dir, name });
            const rel = full[case_dir.len + 1 ..];
            const lst = try volume.apply(access, .{ .op = .lstat, .path = full });
            if (lst.meta.mode & files.mode_type == files.mode_link) {
                const target = (try volume.apply(access, .{ .op = .readlink, .path = full })).data;
                try found.append(arena, .{
                    .path = rel,
                    .dir = false,
                    .data = try arena.dupe(u8, target),
                    .link = true,
                });
                continue;
            }
            const st = try volume.apply(access, .{ .op = .stat, .path = full });
            const kind = lst.meta.mode & files.mode_type;
            const special = kind != files.mode_file and kind != files.mode_directory;
            if (special or (!st.whole and lst.meta.mode & 0o400 == 0)) {
                try found.append(arena, .{ .path = rel, .dir = false, .data = "", .other = true });
                continue;
            }
            if (st.whole) {
                if (std.mem.endsWith(u8, name, ".git")) continue;
                try pending.append(arena, full);
                try found.append(arena, .{ .path = rel, .dir = true, .data = "" });
                continue;
            }
            const read: files.Request = .{ .op = .read, .path = full, .end = std.math.maxInt(u32) };
            const data = try arena.dupe(u8, (try volume.apply(access, read)).data);
            try found.append(arena, .{ .path = rel, .dir = false, .data = data });
        }
    }
    std.mem.sort(Found, found.items, {}, lessFound);
    var out: std.ArrayList(u8) = .empty;
    var listed: u32 = 0;
    for (found.items) |f| {
        if (kept(c, f)) continue;
        // The recorder lists 200 entries at most, in this order: no golden holds more.
        if (listed == max_entries) break;
        listed += 1;
        if (f.other) {
            try out.print(arena, "--- other {s}\n", .{f.path});
        } else if (f.link) {
            // A link target names run paths as the recording's placeholders do.
            const target = try normalize(arena, f.data, home);
            try out.print(arena, "--- link {s} -> {s}\n", .{ f.path, target });
        } else if (f.dir) {
            try out.print(arena, "--- dir {s}\n", .{f.path});
        } else if (f.data.len > 64 * 1024) {
            const big = .{ f.path, f.data.len, fnv(f.data) };
            try out.print(arena, "--- bigfile {s} {d} {x:0>16}\n", big);
        } else {
            try out.print(arena, "--- file {s}\n", .{f.path});
            try writeBlock(arena, &out, try normalize(arena, f.data, home));
        }
    }
    return out.items;
}

/// The most file entries a golden lists.
const max_entries = 200;

fn kept(c: Case, f: Found) bool {
    assert(c.script.len <= max_len);
    assert(c.name.len <= max_len);
    if (c.tmp and f.dir and std.mem.eql(u8, f.path, "_tmp")) return true;
    for (c.files) |seeded| {
        if (!f.dir and eql(seeded.path, f.path)) return eql(seeded.contents, f.data);
        const inside = seeded.path.len > f.path.len and seeded.path[f.path.len] == '/';
        if (f.dir and inside and std.mem.startsWith(u8, seeded.path, f.path)) return true;
    }
    return false;
}

fn fnv(data: Bytes) u64 {
    assert(data.len <= max_len);
    var h: u64 = 0xcbf29ce484222325;
    for (data) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

/// The golden a case must match: BSD's for a utility case that says so, else GNU's.
fn expected(corpus: Corpus, i: u32) Golden {
    assert(corpus.cases.len <= max_len);
    assert(corpus.bsd.len <= max_len);
    const c = corpus.cases[i];
    if (c.suite == .utils and c.expect == .bsd) if (corpus.bsd[i]) |g| return g;
    return corpus.goldens[i];
}

/// One case's outcome: empty `detail` passes. `stderr` reports whether stderr matched.
const Verdict = struct { detail: Bytes, stderr: bool };

fn judge(arena: Allocator, c: Case, g: Golden, o: Observed) !Verdict {
    assert(c.script.len <= max_len);
    assert(c.name.len <= max_len);
    var detail: std.ArrayList(u8) = .empty;
    if (std.mem.startsWith(u8, o.status, "refused")) {
        try detail.appendSlice(arena, o.status);
        assert(detail.items.len >= o.status.len);
    } else if (!std.mem.eql(u8, g.status, o.status)) try detail.appendSlice(arena, "status");
    if (!c.ignore_stdout and !std.mem.eql(u8, g.stdout, o.stdout)) {
        if (detail.items.len > 0) try detail.append(arena, ',');
        try detail.appendSlice(arena, "stdout");
    }
    if (!std.mem.eql(u8, g.files, o.files)) {
        if (detail.items.len > 0) try detail.append(arena, ',');
        try detail.appendSlice(arena, "files");
    }
    return .{ .detail = detail.items, .stderr = std.mem.eql(u8, g.stderr, o.stderr) };
}

/// Runs each listed case and appends `P` or `F`, the stderr flag and the detail after each,
/// flushed, so a crash leaves every finished result behind.
fn worker(io: std.Io, arena: Allocator, root: Bytes, list: Bytes, out: Bytes) !void {
    assert(root.len <= max_len);
    assert(list.len <= max_len);
    const corpus = try load(io, arena, root);
    const repo = try loadRepo(io, arena, root);
    const ids = try std.Io.Dir.cwd().readFileAlloc(io, list, arena, .limited(16 << 20));
    var file = try std.Io.Dir.cwd().createFile(io, out, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var w = file.writerStreaming(io, &buf);
    var scratch: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer scratch.deinit();
    var it = std.mem.splitScalar(u8, ids, '\n');
    while (it.next()) |text| {
        if (text.len == 0) continue;
        assert(text.len != 0);
        _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        const i = try std.fmt.parseInt(u32, text, 10);
        const c = corpus.cases[i];
        // The case's arena keeps its pages across cases. The page allocator unmapped them
        // after every case, which spent 2m13s of 3m12s in munmap over the corpus.
        const observed = try runCase(a, a, c, repo);
        const v = try judge(a, c, expected(corpus, i), observed);
        const mark = if (v.detail.len == 0) "P" else "F";
        try w.interface.print("{s}\t{d}\t{s}\n", .{ mark, @intFromBool(v.stderr), v.detail });
        try w.interface.flush();
    }
}

/// Prints one case's script, expected and observed output.
fn showCase(io: std.Io, arena: Allocator, root: Bytes, id: Bytes) !void {
    assert(root.len <= max_len);
    assert(id.len <= max_len);
    const corpus = try load(io, arena, root);
    const repo = try loadRepo(io, arena, root);
    for (corpus.cases, 0..) |c, i| {
        if (!std.mem.eql(u8, c.id, id)) continue;
        const g = expected(corpus, @intCast(i));
        std.debug.print("=== {s}: {s}\n--- script\n{s}\n", .{ c.id, c.name, c.script });
        for (c.args) |a| std.debug.print("arg: {s}\n", .{a});
        std.debug.print("--- want status {s}\n{s}\n", .{ g.status, g.stdout });
        const o = try runCase(std.heap.smp_allocator, arena, c, repo);
        const v = try judge(arena, c, g, o);
        std.debug.print("--- status: want {s}, got {s}\n", .{ g.status, o.status });
        std.debug.print("--- stdout want\n{s}--- stdout got\n{s}", .{ g.stdout, o.stdout });
        std.debug.print("--- stderr want\n{s}--- stderr got\n{s}", .{ g.stderr, o.stderr });
        std.debug.print("--- files want\n{s}--- files got\n{s}", .{ g.files, o.files });
        const verdict = if (v.detail.len == 0) "PASS" else v.detail;
        const same = if (v.stderr) "matches" else "differs";
        std.debug.print("=== {s} stderr {s}\n", .{ verdict, same });
        return;
    }
    return error.UnknownCase;
}

const Options = struct {
    root: Bytes,
    expected: Bytes,
    self: Bytes,
    update: bool = false,
    only: Bytes = "",
    jobs: u32 = 2,
    /// The directory of each worker's kcov report, or empty to run workers directly.
    kcov: Bytes = "",
};

const Result = struct { pass: bool = false, stderr: bool = false, detail: Bytes = "not run" };

/// Merges the workers' kcov reports into `DIR/all`, which the coverage job merges again.
fn mergeCoverage(io: std.Io, arena: Allocator, options: Options) !void {
    assert(options.kcov.len != 0);
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.appendSlice(
        arena,
        &.{ "kcov", "--merge", try arena.print("{s}/all", .{options.kcov}) },
    );
    var k: u32 = 0;
    while (k < options.jobs) : (k += 1) {
        const dir = try arena.print("{s}/worker-{d}", .{ options.kcov, k });
        std.Io.Dir.cwd().access(io, dir, .{}) catch continue;
        try argv.append(arena, dir);
    }
    assert(argv.items.len >= 3);
    if (argv.items.len == 3) return error.NoCoverage;
    const result = try std.process.run(arena, io, .{ .argv = argv.items });
    if (!result.term.success()) return error.CoverageMergeFailed;
}

const tick_ms = 100;
/// Polls without progress before a worker's case counts as hung: 20 s, or 120 s under kcov,
/// which traces every line a case runs.
const stall_ticks = 200;
const stall_ticks_kcov = 1200;

const Share = struct {
    ids: []const u32,
    /// The worker's slot, which names its kcov report.
    index: u32 = 0,
    done: u32 = 0,
    pid: std.c.pid_t = 0,
    list: Bytes = "",
    /// The output of the current start. Each start writes a new file, so a worker that outlives
    /// a kill cannot shift the results of the next one.
    out: Bytes = "",
    work: Bytes = "",
    starts: u32 = 0,
    size: u64 = 0,
    stalled: u32 = 0,
    limit: u32 = stall_ticks,
};

fn startWorker(io: std.Io, arena: Allocator, options: Options, s: *Share) !void {
    assert(s.done < s.ids.len);
    var text: std.ArrayList(u8) = .empty;
    for (s.ids[s.done..]) |id| try text.print(arena, "{d}\n", .{id});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = s.list, .data = text.items });
    var argv: std.ArrayList(Bytes) = .empty;
    // kcov follows no exec, so each worker runs under its own kcov, which a restart extends.
    if (options.kcov.len != 0) {
        const src = try std.Io.Dir.cwd().realPathFileAlloc(io, "src", arena);
        try argv.appendSlice(arena, &.{
            "kcov",
            try arena.print("--include-path={s}", .{src}),
            "--exclude-pattern=.test.zig,test_host.zig",
            try arena.print("{s}/worker-{d}", .{ options.kcov, s.index }),
        });
    }
    s.out = try arena.print("{s}/out-{d}-{d}", .{ s.work, s.index, s.starts });
    s.starts += 1;
    try argv.appendSlice(arena, &.{ options.self, "--worker", options.root, s.list, s.out });
    assert(argv.items.len >= 5);
    // Its own process group, so a kill reaches the worker under kcov as well as kcov.
    const child = try std.process.spawn(io, .{ .argv = argv.items, .pgid = 0 });
    s.pid = child.id.?;
    assert(s.pid > 0);
    s.size = 0;
    s.stalled = 0;
    s.limit = if (options.kcov.len != 0) stall_ticks_kcov else stall_ticks;
}

/// Returns why a worker ended, or null while it runs and makes progress.
fn poll(io: std.Io, s: *Share) ?Bytes {
    assert(s.pid != 0);
    var status: c_int = 0;
    if (std.c.waitpid(s.pid, &status, 1) == s.pid) {
        s.pid = 0;
        return "refused crash";
    }
    const size = (std.Io.Dir.cwd().statFile(io, s.out, .{}) catch return null).size;
    if (size != s.size) {
        s.size = size;
        s.stalled = 0;
        return null;
    }
    s.stalled += 1;
    if (s.stalled < s.limit) return null;
    assert(s.stalled >= s.limit);
    std.posix.kill(-s.pid, .KILL) catch {};
    _ = std.c.waitpid(s.pid, &status, 0);
    s.pid = 0;
    return "refused hang";
}

/// Reads a worker's results. The case after the last reported one crashed or hung.
fn collect(io: std.Io, arena: Allocator, s: *Share, results: []Result, reason: Bytes) !void {
    assert(results.len <= max_len);
    assert(reason.len <= max_len);
    const text = std.Io.Dir.cwd().readFileAlloc(io, s.out, arena, .limited(64 << 20)) catch "";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len < 4 or s.done >= s.ids.len) continue;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const verdict = parts.next().?;
        const stderr = parts.next() orelse "0";
        results[s.ids[s.done]] = .{
            .pass = verdict[0] == 'P',
            .stderr = stderr[0] == '1',
            .detail = try arena.dupe(u8, parts.rest()),
        };
        s.done += 1;
    }
    if (s.done < s.ids.len) {
        results[s.ids[s.done]] = .{ .detail = reason };
        s.done += 1;
    }
}

fn drive(
    io: std.Io,
    arena: Allocator,
    options: Options,
    corpus: Corpus,
    run: []const bool,
) ![]Result {
    assert(corpus.cases.len <= max_len);
    assert(run.len <= max_len);
    const results = try arena.alloc(Result, corpus.cases.len);
    assert(results.len == corpus.cases.len);
    @memset(results, .{});
    const work = try arena.print("/tmp/zembed-shellspec-{d}", .{std.c.getpid()});
    try std.Io.Dir.cwd().createDir(io, work, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, work) catch {};
    const shares = try arena.alloc(Share, options.jobs);
    var live: u32 = 0;
    for (shares, 0..) |*s, k| {
        var ids: std.ArrayList(u32) = .empty;
        var n: u32 = 0;
        for (run, 0..) |r, i| if (r) {
            if (n % options.jobs == k) try ids.append(arena, @intCast(i));
            n += 1;
        };
        s.* = .{ .ids = ids.items, .index = @intCast(k), .work = work };
        s.list = try arena.print("{s}/list-{d}", .{ work, k });
        if (s.ids.len == 0) continue;
        try startWorker(io, arena, options, s);
        live += 1;
    }
    while (live > 0) {
        try std.Io.sleep(io, .fromMilliseconds(tick_ms), .awake);
        for (shares) |*s| {
            if (s.pid == 0) continue;
            const reason = poll(io, s) orelse continue;
            live -= 1;
            try collect(io, arena, s, results, reason);
            if (s.done >= s.ids.len) continue;
            try startWorker(io, arena, options, s);
            live += 1;
        }
    }
    return results;
}

const Tally = struct { name: Bytes, pass: u32 = 0, total: u32 = 0, stderr: u32 = 0 };

fn count(arena: Allocator, list: *std.ArrayList(Tally), name: Bytes, r: Result) !void {
    assert(name.len <= max_len);
    const t = for (list.items) |*t| {
        if (std.mem.eql(u8, t.name, name)) break t;
    } else blk: {
        try list.append(arena, .{ .name = name });
        break :blk &list.items[list.items.len - 1];
    };
    t.total += 1;
    if (r.pass) t.pass += 1;
    if (r.pass and r.stderr) t.stderr += 1;
    assert(t.pass <= t.total);
}

fn moreFailures(_: void, a: Tally, b: Tally) bool {
    assert(a.pass <= a.total);
    assert(a.stderr <= a.total);
    if (a.total - a.pass != b.total - b.pass) return a.total - a.pass > b.total - b.pass;
    return std.mem.lessThan(u8, a.name, b.name);
}

fn percent(t: Tally) u64 {
    assert(t.pass <= t.total);
    assert(t.stderr <= t.total);
    if (t.total == 0) return 0;
    return @as(u64, t.pass) * 1000 / t.total;
}

fn row(arena: Allocator, out: *std.ArrayList(u8), t: Tally) !void {
    assert(t.pass <= t.total);
    assert(t.stderr <= t.total);
    const p = percent(t);
    const cells = .{ t.name, t.pass, t.total, p / 10, p % 10, t.stderr };
    try out.print(arena, "| {s} | {d} | {d} | {d}.{d}% | {d} |\n", cells);
}

/// Writes the score: the headline, then suites, categories, the skipped cases with their
/// reasons, and the source files by failures.
fn report(arena: Allocator, corpus: Corpus, groups: []const Group, results: []const Result) !Bytes {
    assert(groups.len <= max_len);
    assert(results.len <= max_len);
    var suites: std.ArrayList(Tally) = .empty;
    var categories: std.ArrayList(Tally) = .empty;
    var areas: std.ArrayList(Tally) = .empty;
    var all: Tally = .{ .name = "all" };
    var skipped: std.ArrayList(u8) = .empty;
    for (corpus.cases, groups, results) |c, g, r| {
        switch (g) {
            .skip => |reason| {
                try skipped.print(arena, "- `{s}`: {s}\n", .{ c.id, reason });
                continue;
            },
            .category => |name| try count(arena, &categories, name, r),
            .active => try count(arena, &categories, "language", r),
        }
        all.total += 1;
        if (r.pass) all.pass += 1;
        if (r.pass and r.stderr) all.stderr += 1;
        try count(arena, &suites, @tagName(c.suite), r);
        try count(arena, &areas, try arena.print("{s}/{s}", .{ @tagName(c.suite), c.file }), r);
    }
    std.mem.sort(Tally, categories.items, {}, moreFailures);
    std.mem.sort(Tally, areas.items, {}, moreFailures);
    var out: std.ArrayList(u8) = .empty;
    const p = percent(all);
    try out.print(arena, "# Shell conformance score\n\nMatches bash 5.3: {d}/{d} ({d}.{d}%). " ++
        "Stderr also matches in {d}.\n\n" ++
        "`zig build test:shell:conformance -Dshell-update` writes this file.\n", .{
        all.pass, all.total, p / 10, p % 10, all.stderr,
    });
    const head = "| {s} | Pass | Cases | Score | Stderr too |\n" ++
        "| --- | ---: | ---: | ---: | ---: |\n";
    try out.print(arena, "\n## Suites\n\n" ++ head, .{"Suite"});
    for (suites.items) |t| try row(arena, &out, t);
    try out.print(arena, "\n## Categories\n\n" ++ head, .{"Category"});
    for (categories.items) |t| try row(arena, &out, t);
    try out.print(arena, "\n## Source files by failures\n\n" ++ head, .{"File"});
    for (areas.items) |t| try row(arena, &out, t);
    try out.print(arena, "\n## Skipped cases\n\n{s}", .{skipped.items});
    return out.items;
}

/// Reports each case whose outcome differs from the expected list. True when none does.
fn compare(
    io: std.Io,
    arena: Allocator,
    options: Options,
    corpus: Corpus,
    run: []const bool,
    results: []const Result,
) !bool {
    assert(run.len <= max_len);
    assert(results.len <= max_len);
    const text = readAll(io, arena, options.expected) catch "";
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const id = line[0 .. std.mem.findScalar(u8, line, ' ') orelse line.len];
        assert(id.len <= line.len);
        if (id.len > 0) try listed.put(arena, id, {});
    }
    var regressions: u32 = 0;
    var improvements: u32 = 0;
    for (corpus.cases, run, results) |c, r, res| {
        if (!r) continue;
        const was = listed.contains(c.id);
        if (!res.pass and !was) {
            regressions += 1;
            std.debug.print("new failure: {s}: {s}\n", .{ c.id, res.detail });
        } else if (res.pass and was) {
            improvements += 1;
            std.debug.print("now passes: {s}\n", .{c.id});
        }
    }
    std.debug.print("{d} new failures, {d} now pass\n", .{ regressions, improvements });
    return regressions == 0 and improvements == 0;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 5 and eql(args[1], "--worker")) {
        return worker(io, arena, args[2], args[3], args[4]);
    }
    if (args.len == 4 and eql(args[1], "--case")) return showCase(io, arena, args[2], args[3]);
    if (args.len < 3) {
        std.debug.print(
            "usage: shellspec ROOT EXPECTED [--update] [--only P] [--jobs N] [--kcov D]\n",
            .{},
        );
        std.process.exit(2);
    }
    var options: Options = .{ .root = args[1], .expected = args[2], .self = args[0] };
    var i: u32 = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--update")) options.update = true;
        if (i + 1 >= args.len) continue;
        if (std.mem.eql(u8, args[i], "--only")) options.only = args[i + 1];
        if (eql(args[i], "--jobs")) options.jobs = try std.fmt.parseInt(u32, args[i + 1], 10);
        if (eql(args[i], "--kcov")) options.kcov = args[i + 1];
    }
    if (options.jobs == 0) return error.InvalidJobs;
    assert(options.jobs != 0);
    if (options.kcov.len != 0) try std.Io.Dir.cwd().createDirPath(io, options.kcov);
    if (options.update and options.only.len != 0) return error.UpdateNeedsWholeRun;
    const corpus = try load(io, arena, options.root);
    const groups_path = try std.fs.path.join(arena, &.{ options.root, "groups.txt" });
    const group_text = try readAll(io, arena, groups_path);
    const rules = try parseGroups(arena, group_text);
    const groups = try arena.alloc(Group, corpus.cases.len);
    assert(groups.len == corpus.cases.len);
    const run = try arena.alloc(bool, corpus.cases.len);
    for (corpus.cases, groups, run) |c, *g, *r| {
        g.* = groupOf(rules, c);
        r.* = g.* != .skip and std.mem.startsWith(u8, c.id, options.only);
    }
    const results = try drive(io, arena, options, corpus, run);
    if (options.kcov.len != 0) try mergeCoverage(io, arena, options);
    const score = try report(arena, corpus, groups, results);
    const headline = score[0 .. std.mem.find(u8, score, "\n## Categories") orelse score.len];
    std.debug.print("{s}\n", .{headline});
    if (options.update) {
        var list: std.ArrayList(u8) = .empty;
        for (corpus.cases, run, results) |c, r, res| {
            if (r and !res.pass) try list.print(arena, "{s} {s}\n", .{ c.id, res.detail });
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = options.expected, .data = list.items });
        const score_path = try std.fs.path.join(arena, &.{ options.root, "score.md" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = score_path, .data = score });
        return;
    }
    if (!try compare(io, arena, options, corpus, run, results)) std.process.exit(1);
}
