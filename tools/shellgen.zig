//! A seeded generator of shell conformance cases for differential runs against GNU bash 5.3.
//! Each case is a short `bash -c` script in the corpus's `.test.sh` form, built from the
//! features `tests/shell` covers: words with every quoting, parameter operators, arithmetic,
//! arrays, compound commands, functions, redirections, here-documents, and pipelines through
//! the GNU utilities. The `utils` kind writes invocations of one utility with its flags,
//! operands, files and standard input.
//!
//! Every case ends within a few steps and reads no clock, entropy, process id, host name or
//! terminal, so bash's output is a fixed function of the script. Loops have constant bounds,
//! and functions do not call themselves.
//!
//! shellgen script SEED COUNT
//! shellgen utils SEED COUNT [UTILITY]
const std = @import("std");
const assert = std.debug.assert;

const max_depth = 3;
const names = [_][]const u8{ "a", "b", "s", "n", "x" };
const words = [_][]const u8{
    "foo", "bar", "a b", "",     "x*y",           "1",    "42", "-n", "a.txt",        "*.c",   "~",   "a\\b",
    "é",
    "--",  "-",   "?",   "[ab]", "line1\\nline2", "0x1f", "07", "-3", "foo bar  baz", "a:b:c", "a,b",
};
const patterns = [_][]const u8{
    "*",          "?",    "f*",  "*o", "[ab]*", "*.txt", "a*b", "[!a]*", "*[0-9]", "\\*", "?(a|b)", "+(o)",
    "@(foo|bar)", "!(x)", "*a*",
};

pub const Gen = struct {
    rng: std.Random.DefaultPrng,
    out: std.Io.Writer.Allocating,
    depth: u32 = 0,
    in_fn: bool = false,
    funcs: u32 = 0,
    loops: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, seed: u64) Gen {
        return .{ .rng = .init(seed), .out = .init(gpa) };
    }

    fn below(g: *Gen, n: u32) u32 {
        assert(n > 0);
        return g.rng.random().uintLessThan(u32, n);
    }

    fn chance(g: *Gen, n: u32) bool {
        assert(n > 0);
        return g.below(n) == 0;
    }

    fn pick(g: *Gen, list: []const []const u8) []const u8 {
        assert(list.len > 0);
        return list[g.below(@intCast(list.len))];
    }

    fn w(g: *Gen, s: []const u8) void {
        g.out.writer.writeAll(s) catch @panic("OOM");
    }

    fn p(g: *Gen, comptime fmt: []const u8, values: anytype) void {
        g.out.writer.print(fmt, values) catch @panic("OOM");
    }

    fn name(g: *Gen) []const u8 {
        return g.pick(&names);
    }

    /// A literal in one of bash's quotings. Double quotes keep `$` out of literals.
    fn literal(g: *Gen) void {
        const text = g.pick(&words);
        switch (g.below(4)) {
            0 => {
                g.w("'");
                g.w(text);
                g.w("'");
            },
            1 => {
                g.w("\"");
                for (text) |c| {
                    if (c == '"' or c == '`') g.w("\\");
                    g.out.writer.writeByte(c) catch @panic("OOM");
                }
                g.w("\"");
            },
            2 => {
                g.w("$'");
                for (text) |c| {
                    if (c == '\'') g.w("\\");
                    g.out.writer.writeByte(c) catch @panic("OOM");
                }
                g.w("'");
            },
            else => {
                // A bare word escapes what would split or expand it.
                if (text.len == 0) return g.w("''");
                for (text) |c| {
                    if (std.mem.findScalar(u8, " *?[]~\\'\"$`;&|<>(){}!#=,:", c) != null) g.w("\\");
                    g.out.writer.writeByte(c) catch @panic("OOM");
                }
            },
        }
    }

    /// A parameter expansion of a variable, with an operator.
    fn param(g: *Gen) void {
        const v = g.name();
        switch (g.below(16)) {
            0 => g.p("${s}", .{v}),
            1 => g.p("${{{s}}}", .{v}),
            2 => g.p("${{#{s}}}", .{v}),
            3 => g.p("${{{s}:-{s}}}", .{ v, g.pick(&.{ "dflt", "", "x y" }) }),
            4 => g.p("${{{s}:+set}}", .{v}),
            5 => g.p("${{{s}#{s}}}", .{ v, g.pick(&patterns) }),
            6 => g.p("${{{s}##{s}}}", .{ v, g.pick(&patterns) }),
            7 => g.p("${{{s}%{s}}}", .{ v, g.pick(&patterns) }),
            8 => g.p("${{{s}%%{s}}}", .{ v, g.pick(&patterns) }),
            9 => g.p("${{{s}/{s}/R}}", .{ v, g.pick(&patterns) }),
            10 => g.p("${{{s}//{s}/R}}", .{ v, g.pick(&.{ "o", "a", "?", "[ab]" }) }),
            11 => g.p("${{{s}:{d}:{d}}}", .{ v, g.below(4), g.below(4) }),
            12 => g.p("${{{s}^^}}", .{v}),
            13 => g.p("${{{s},}}", .{v}),
            14 => g.p("${{{s}@Q}}", .{v}),
            else => g.p("${{{s}:={s}}}", .{ v, g.pick(&.{ "new", "" }) }),
        }
    }

    /// A word: a literal, an expansion, or a concatenation, quoted or bare.
    fn word(g: *Gen) void {
        switch (g.below(10)) {
            0, 1, 2 => g.literal(),
            3 => {
                g.w("\"");
                g.param();
                g.w("\"");
            },
            4 => g.param(),
            5 => {
                g.w("\"$((");
                g.arith(0);
                g.w("))\"");
            },
            6 => {
                if (g.depth >= max_depth) return g.literal();
                g.depth += 1;
                defer g.depth -= 1;
                g.w("\"$(");
                g.simple();
                g.w(")\"");
            },
            7 => g.p("{{{s}}}", .{g.pick(&.{ "1..3", "a,b,c", "x,y", "3..1", "a..c", "01..03", "1..9..4" })}),
            8 => {
                g.literal();
                g.w("\"$");
                g.w(g.name());
                g.w("\"");
            },
            else => g.p("\"${{arr[{s}]}}\"", .{g.pick(&.{ "0", "1", "@", "*", "-1", "n" })}),
        }
    }

    fn arith(g: *Gen, depth: u32) void {
        if (depth >= 3 or g.chance(3)) {
            switch (g.below(5)) {
                0 => g.p("{d}", .{g.below(20)}),
                1 => g.w(g.name()),
                2 => g.p("0x{x}", .{g.below(256)}),
                3 => g.p("{d}#{d}", .{ g.pick(&.{ "2", "8", "16", "36" })[0] - '0' + 0, 1 }),
                else => g.p("-{d}", .{g.below(9)}),
            }
            return;
        }
        switch (g.below(6)) {
            0 => {
                g.w("(");
                g.arith(depth + 1);
                g.w(")");
            },
            1 => {
                g.arith(depth + 1);
                g.w(" ? ");
                g.arith(depth + 1);
                g.w(" : ");
                g.arith(depth + 1);
            },
            2 => {
                g.w(g.name());
                g.w(g.pick(&.{ "++", "--", " += 2", " *= 3", " = 5" }));
            },
            else => {
                g.arith(depth + 1);
                g.w(g.pick(&.{ " + ", " - ", " * ", " / 3", " % 4", " ** 2", " << 1", " >> 1", " & ", " | ", " ^ ", " < ", " >= ", " == ", " != ", " && ", " || " }));
                const op_tail = g.out.written();
                // An operator that ends with a constant needs no right operand.
                if (!std.mem.endsWith(u8, op_tail, "3") and !std.mem.endsWith(u8, op_tail, "4") and
                    !std.mem.endsWith(u8, op_tail, "2") and !std.mem.endsWith(u8, op_tail, "1"))
                    g.arith(depth + 1);
            },
        }
    }

    /// A command that prints: echo, printf, or a builtin's report.
    fn simple(g: *Gen) void {
        switch (g.below(12)) {
            0, 1, 2 => {
                g.w("echo");
                if (g.chance(5)) g.w(g.pick(&.{ " -n", " -e", " -E" }));
                var k = g.below(3) + 1;
                while (k > 0) : (k -= 1) {
                    g.w(" ");
                    g.word();
                }
            },
            3, 4 => {
                g.w("printf ");
                g.w(g.pick(&.{ "'%s\\n'", "'[%s]'", "'%d\\n'", "'%5s|%-5s|\\n'", "'%x %o\\n'", "'%q\\n'", "'%.2f\\n'", "'%c%c\\n'", "'%b\\n'", "'%03d\\n'", "'%s=%s\\n'" }));
                var k = g.below(3) + 1;
                while (k > 0) : (k -= 1) {
                    g.w(" ");
                    g.word();
                }
            },
            5 => {
                g.w(g.name());
                g.w("=");
                g.word();
                g.w("; echo \"[$");
                g.w(g.name());
                g.w("]\"");
            },
            6 => g.p("echo $(( {s} ))", .{g.pick(&.{ "n + 1", "a * 2", "x", "n / 0", "1 << 70", "-9 % 4", "2 ** -1", "b ? 1 : 2" })}),
            7 => g.pipeline(),
            8 => {
                g.w("echo \"${#arr[@]}\" \"${arr[*]}\" \"${!arr[@]}\"");
            },
            9 => {
                g.w("set -- ");
                g.word();
                g.w(" ");
                g.word();
                g.w("; echo \"$#\" \"$1\" \"$*\"");
            },
            10 => {
                if (g.funcs > 0) {
                    g.p("f{d} ", .{g.below(g.funcs)});
                    g.word();
                    g.w("; echo \"rc=$?\"");
                } else g.w("echo none");
            },
            else => g.w(g.pick(&.{ "true", "false", ":", "echo \"$?\"", "nosuchcmd", "type echo", "declare -p a", "shift", "local q", "unset a" })),
        }
    }

    /// A pipeline through utilities over a fixed input.
    fn pipeline(g: *Gen) void {
        g.w(g.pick(&.{ "printf 'b 2\\na 1\\nc 3\\na 1\\n'", "echo \"$a $b\"", "seq 5", "cat f", "printf 'x\\ty\\nfoo\\n'" }));
        var k = g.below(3) + 1;
        while (k > 0) : (k -= 1) {
            g.w(" | ");
            g.w(g.pick(&.{ "sort", "sort -r", "sort -k2n", "uniq -c", "uniq", "wc -l", "tr a-z A-Z", "tr -d ' '", "cut -d' ' -f1", "head -n 2", "tail -n 1", "sed 's/a/X/g'", "sed -n 2p", "awk '{print $1}'", "awk '{s+=$2} END {print s+0}'", "grep a", "grep -v a", "grep -c .", "rev", "tac", "nl", "paste -sd,", "fold -w3", "cat -A", "od -c" }));
        }
    }

    fn condition(g: *Gen) void {
        switch (g.below(6)) {
            0 => {
                g.w("[ ");
                g.word();
                g.w(g.pick(&.{ " = ", " != ", " -lt ", " -eq " }));
                g.word();
                g.w(" ]");
            },
            1 => {
                g.w("[[ ");
                g.word();
                g.w(g.pick(&.{ " == ", " != ", " < " }));
                g.w(g.pick(&patterns));
                g.w(" ]]");
            },
            2 => {
                g.w("[[ ");
                g.word();
                g.w(" =~ ");
                g.w(g.pick(&.{ "^a", "o+", "([a-z]+)[0-9]", "^$", "b|c", "[[:digit:]]" }));
                g.w(" ]]");
            },
            3 => {
                g.w("(( ");
                g.arith(0);
                g.w(" ))");
            },
            4 => {
                g.w(g.pick(&.{ "[ -n \"$a\" ]", "[ -z \"$s\" ]", "[ -f f ]", "[ -d d ]", "test -e nope", "[[ -v n ]]" }));
            },
            else => {
                g.w("! ");
                g.simple();
            },
        }
    }

    /// One statement, maybe compound.
    fn statement(g: *Gen) void {
        if (g.depth >= max_depth) return g.simple();
        g.depth += 1;
        defer g.depth -= 1;
        switch (g.below(16)) {
            0 => {
                g.w("if ");
                g.condition();
                g.w("; then ");
                g.statement();
                if (g.chance(2)) {
                    g.w("; elif ");
                    g.condition();
                    g.w("; then ");
                    g.statement();
                }
                if (g.chance(2)) {
                    g.w("; else ");
                    g.statement();
                }
                g.w("; fi");
            },
            1 => {
                g.p("for {s} in", .{g.name()});
                var k = g.below(4);
                while (k > 0) : (k -= 1) {
                    g.w(" ");
                    g.word();
                }
                g.w("; do ");
                g.loops += 1;
                g.statement();
                g.loops -= 1;
                g.w("; done");
            },
            2 => {
                g.p("for ((i{d} = 0; i{d} < {d}; i{d}++)); do ", .{ g.depth, g.depth, g.below(4), g.depth });
                g.loops += 1;
                g.statement();
                g.loops -= 1;
                g.w("; done");
            },
            3 => {
                g.w("case ");
                g.word();
                g.w(" in ");
                var k = g.below(3) + 1;
                while (k > 0) : (k -= 1) {
                    g.w(g.pick(&patterns));
                    if (g.chance(3)) {
                        g.w("|");
                        g.w(g.pick(&patterns));
                    }
                    g.w(") ");
                    g.statement();
                    g.w(g.pick(&.{ " ;; ", " ;& ", " ;;& " }));
                }
                g.w("esac");
            },
            4 => {
                g.w("{ ");
                g.statement();
                g.w("; ");
                g.statement();
                g.w("; }");
                g.redirect();
            },
            5 => {
                g.w("( ");
                g.statement();
                g.w("; ");
                g.statement();
                g.w(" )");
            },
            6 => {
                g.statement();
                g.w(g.pick(&.{ " && ", " || " }));
                g.statement();
            },
            7 => {
                g.p("c{d}=0; while (( c{d} < {d} )); do c{d}=$((c{d} + 1)); ", .{
                    g.depth, g.depth, g.below(4), g.depth, g.depth,
                });
                g.loops += 1;
                g.statement();
                g.loops -= 1;
                g.w("; done");
            },
            8 => {
                g.w("while read -r ");
                g.w(g.name());
                g.w(" ");
                g.w(g.name());
                g.w("; do ");
                g.statement();
                g.w("; done < f");
            },
            9 => {
                // A here-document ends its line, so only a top-level statement holds one.
                if (g.depth > 1) return g.simple();
                g.w("cat <<");
                const quoted = g.chance(2);
                g.w(if (quoted) "'EOF'\n" else "EOF\n");
                g.w("one $a ${b:-two}\n\t$(echo three) \\$x `echo four`\nEOF");
            },
            10 => {
                g.simple();
                g.redirect();
                g.w("; cat o 2>&1");
            },
            11 => {
                if (g.loops > 0) {
                    g.w(g.pick(&.{ "break", "continue", "break 2", "continue 1" }));
                } else g.simple();
            },
            12 => {
                g.w(g.name());
                g.w("+=");
                g.word();
                g.w("; arr+=(");
                g.word();
                g.w(")");
            },
            13 => {
                g.w("read -r ");
                g.w(g.name());
                g.w(" <<< ");
                g.word();
                g.w("; echo \"$");
                g.w(g.name());
                g.w("\"");
            },
            14 => {
                g.w("echo ");
                g.w(g.pick(&.{ "*", "d/*", "?.txt", "[ab]*", "*.{c,txt}", "**", "nomatch*", ".*" }));
            },
            else => g.simple(),
        }
    }

    fn redirect(g: *Gen) void {
        g.w(g.pick(&.{ " > o", " >> o", " 2> o", " > o 2>&1", " < f", " >/dev/null", " 2>&1 >o", "" }));
    }

    /// A function definition, before the statements that call it.
    fn function(g: *Gen) void {
        g.p("f{d}() {{ local {s}=", .{ g.funcs, g.name() });
        g.word();
        g.w("; ");
        g.in_fn = true;
        g.statement();
        g.w("; echo \"f:$1:$#\"; return ");
        g.p("{d}", .{g.below(4)});
        g.w("; }\n");
        g.in_fn = false;
        g.funcs += 1;
    }

    /// A whole script: a fixed setup, functions, then statements on their own lines.
    pub fn script(g: *Gen) []const u8 {
        g.out.clearRetainingCapacity();
        g.funcs = 0;
        g.w("shopt -s extglob\n");
        g.w("printf 'a 1\\nb 2\\nfoo bar\\n' > f; mkdir -p d; : > a.txt; : > b.c\n");
        g.w("a=foo b='x y' s='a.b.c' n=3 x=; arr=(one 'two 2' three)\n");
        var k = g.below(3);
        while (k > 0) : (k -= 1) g.function();
        var n = g.below(5) + 2;
        while (n > 0) : (n -= 1) {
            g.statement();
            g.w("\n");
        }
        return g.out.written();
    }

    /// A data line for a utility's file or standard input.
    fn data(g: *Gen) void {
        const lines = [_][]const u8{
            "b 2",    "a 10", "a 1",   "",    "  lead", "tab\there",   "x,y,z", "UPPER lower", "10", "9",
            "-5",     "1e3",  "a:b:c", "dup", "dup",    "foo bar baz",
            "é ü",
            "\\back", "%s",
        };
        var k = g.below(6) + 1;
        while (k > 0) : (k -= 1) {
            g.w(g.pick(&lines));
            g.w("\\n");
        }
    }

    /// One invocation of a utility over a file `f`, a second file `g`, and standard input.
    pub fn invocation(g: *Gen, utility: []const u8) []const u8 {
        g.out.clearRetainingCapacity();
        g.w("printf '");
        g.data();
        g.w("' > f; printf '");
        g.data();
        g.w("' > g\n");
        const spec = for (utilities) |u| {
            if (std.mem.eql(u8, u.name, utility)) break u;
        } else utilities[0];
        var k = g.below(3) + 1;
        while (k > 0) : (k -= 1) {
            if (g.chance(2)) {
                g.w("printf '");
                g.data();
                g.w("' | ");
            }
            g.w(spec.name);
            // date reads the clock unless -d names a time.
            if (std.mem.eql(u8, spec.name, "date")) g.p(" -d @{d}", .{g.below(4_000_000_000)});
            var m = g.below(3);
            while (m > 0) : (m -= 1) {
                g.w(" ");
                g.w(g.pick(spec.flags));
            }
            var o = g.below(3);
            while (o > 0) : (o -= 1) {
                g.w(" ");
                g.w(g.pick(spec.operands));
            }
            g.w("; echo \"st=$?\"\n");
        }
        return g.out.written();
    }
};

const Utility = struct { name: []const u8, flags: []const []const u8, operands: []const []const u8 };

const files_ops = [_][]const u8{ "f", "g", "-", "nope" };

pub const utilities = [_]Utility{
    .{ .name = "sort", .flags = &.{ "-n", "-r", "-u", "-k2", "-k1,1", "-t:", "-f", "-b", "-s", "-c", "-k2n", "-g", "-h", "-V", "-o out", "-M", "-d", "-z" }, .operands = &files_ops },
    .{ .name = "uniq", .flags = &.{ "-c", "-d", "-u", "-i", "-f1", "-s1", "-w2", "-D" }, .operands = &.{ "f", "-", "nope" } },
    .{ .name = "cut", .flags = &.{ "-d' ' -f1", "-d: -f2", "-c1-3", "-b2", "-f1,3", "-s", "--complement", "-d, -f2-", "-c-2", "--output-delimiter=+" }, .operands = &files_ops },
    .{ .name = "tr", .flags = &.{ "a-z A-Z", "-d ' '", "-s ' '", "-c a-z _", "'[:lower:]' '[:upper:]'", "-d '[:digit:]'", "-cd 'a-z\\n'", "ab xy", "'\\n' ' '" }, .operands = &.{""} },
    .{ .name = "wc", .flags = &.{ "-l", "-w", "-c", "-m", "-L" }, .operands = &files_ops },
    .{ .name = "head", .flags = &.{ "-n 2", "-n -1", "-c 3", "-1", "-q", "-v", "-n +2" }, .operands = &files_ops },
    .{ .name = "tail", .flags = &.{ "-n 2", "-n +2", "-c 3", "-1", "-q", "-v", "-n1" }, .operands = &files_ops },
    .{ .name = "nl", .flags = &.{ "-ba", "-bt", "-nln", "-nrz", "-w3", "-s:", "-v5", "-i2" }, .operands = &files_ops },
    .{ .name = "paste", .flags = &.{ "-s", "-d,", "-d':'", "-sd+" }, .operands = &files_ops },
    .{ .name = "comm", .flags = &.{ "-1", "-2", "-3", "-12", "--check-order", "--nocheck-order" }, .operands = &.{ "f g", "g f", "f -", "f nope" } },
    .{ .name = "seq", .flags = &.{ "-s,", "-w", "-f%03g", "-s ' '" }, .operands = &.{ "3", "1 3", "5 -2 1", "1 0.5 2", "0", "-1", "x", "1e2 1e2" } },
    .{ .name = "expr", .flags = &.{""}, .operands = &.{ "1 + 2", "5 / 0", "abc : 'a\\(.\\)'", "length foo", "substr hello 2 3", "index abc c", "3 \\< 10", "a = a", "0 \\| 3", "'' \\& 1", "1 - x" } },
    .{ .name = "basename", .flags = &.{ "-a", "-s .txt", "-z", "--" }, .operands = &.{ "/a/b.txt", "a/", "/", "''", ".txt", "x.txt .txt" } },
    .{ .name = "dirname", .flags = &.{ "-z", "--" }, .operands = &.{ "/a/b", "a", "/", "a//b/", "''", "../x" } },
    .{ .name = "date", .flags = &.{ "-u", "-d @0", "-d @86399", "-d '2024-02-29 12:00'", "-d '2024-02-29 12:00 +1 day'", "-R", "-I", "-Iseconds" }, .operands = &.{ "+%Y-%m-%d", "+%s", "+%j %U %a %b", "+%H:%M:%S %Z", "+%%", "+%e|%k|%l", "+%C %y %G %V", "+%N", "+%-d %_m", "+%q" } },
    .{ .name = "base64", .flags = &.{ "-d", "-w 4", "-w0", "-i", "--decode" }, .operands = &files_ops },
    .{ .name = "od", .flags = &.{ "-c", "-An", "-tx1", "-to2", "-N3", "-j1", "-w4", "-b", "-v", "-td2" }, .operands = &files_ops },
    .{ .name = "sed", .flags = &.{ "-n", "-E", "-e 's/a/b/'", "-s", "-z" }, .operands = &.{ "'s/a/X/g'", "'2d'", "'$!N;s/\\n/ /'", "'1~2p'", "'/a/,/b/d'", "'y/ab/xy/'", "'s/\\(.\\)\\(.\\)/\\2\\1/'", "'=' f", "'a\\\\\nadded'", "'/^$/d' f", "'s/x*/-/g'", "'G'", "'h;d;$!b;x'", "f", "'q1'" } },
    .{ .name = "awk", .flags = &.{ "-F:", "-F,", "-v x=1", "-F'\\t'" }, .operands = &.{ "'{print $1}'", "'{print NF, $NF}'", "'NR==2'", "'{s+=$2} END {print s}'", "'BEGIN {printf \"%5.2f\\n\", 3.14159}'", "'{print length($0)}'", "'{gsub(/a/, \"X\"); print}'", "'{print toupper($0)}'", "'{a[$1]++} END {for (k in a) n++; print n}'", "'{print substr($0, 2, 3)}'", "'{print $1 > \"out\"}'", "'BEGIN {x = 1/0}'", "'{split($0, p, \",\"); print p[2]}'", "'/a/,/b/'", "f" } },
    .{ .name = "grep", .flags = &.{ "-i", "-v", "-c", "-n", "-o", "-E", "-F", "-w", "-x", "-l", "-h", "-H", "-q", "-s", "-m1", "-A1", "-B1", "-C1", "-e a", "-r" }, .operands = &.{ "a", "'^a'", "'[0-9]+'", "'b|c'", "'\\(a\\)\\1'", "'x*'", "'['", "f", "g", "nope", "-" } },
    .{ .name = "diff", .flags = &.{ "-u", "-c", "-q", "-b", "-w", "-i", "-B", "-y", "--normal", "-U1", "-e", "-N", "-s" }, .operands = &.{ "f g", "g f", "f f", "f nope", "f -", "d d" } },
    .{ .name = "cmp", .flags = &.{ "-l", "-s", "-b", "-n 2", "-i 1" }, .operands = &.{ "f g", "f f", "f nope", "g -" } },
    .{ .name = "jq", .flags = &.{ "-r", "-c", "-n", "-s", "-e", "-S", "--arg v 1", "-j", "--tab", "--indent 1" }, .operands = &.{ "'.'", "'.a'", "'.[]'", "'keys'", "'map(.+1)'", "'.a // \"d\"'", "'length'", "'to_entries'", "'[.[] | select(. > 1)]'", "'@csv'", "'.x.y?'", "'tostring'", "'$v'", "'error(\"e\")'", "'reduce .[] as $i (0; .+$i)'", "'.. | numbers'", "'paths'", "'ascii_downcase'", "'split(\" \")'", "'test(\"a\")'" } },
    .{ .name = "fold", .flags = &.{ "-w3", "-s -w4", "-b -w2" }, .operands = &files_ops },
    .{ .name = "rev", .flags = &.{""}, .operands = &files_ops },
    .{ .name = "tac", .flags = &.{ "-s,", "-b", "-r -s 'a'" }, .operands = &files_ops },
    .{ .name = "xargs", .flags = &.{ "-n1", "-n2", "-0", "-d,", "-I{} echo [{}]", "-L1", "-t", "-r", "-P1", "echo" }, .operands = &.{ "echo", "printf '<%s>'", "-s 20 echo" } },
    .{ .name = "printf", .flags = &.{ "'%s\\n'", "'%d|%i\\n'", "'%5.1f\\n'", "'%x %X %o\\n'", "'%c\\n'", "'%b\\n'", "'%q\\n'", "'%-4s|\\n'", "'%*d\\n'", "'%e\\n'", "'%g\\n'", "'%%\\n'", "'%z\\n'", "'%(%Y)T\\n' 86400" }, .operands = &.{ "1", "abc", "-5", "0x10", "1.5", "''", "'a b'", "077", "\"'x\"", "3 4", "1e3" } },
    .{ .name = "find", .flags = &.{ ".", "d", "nope" }, .operands = &.{ "-name '*.c'", "-type f", "-type d", "-maxdepth 1", "-mindepth 1", "-empty", "-path './d*'", "-print0", "-iname 'A*'", "-newer f", "-size -1k", "-not -name f", "-o -name g", "-prune", "-printf '%p %s\\n'", "-regex '.*c'" } },
    // stat always takes a format, since its default prints inodes and times.
    .{ .name = "stat -c", .flags = &.{ "%s", "%n", "'%F'", "%a", "%s:%n" }, .operands = &.{ "f", "g", "nope", "d" } },
    .{ .name = "ls", .flags = &.{ "-1", "-a", "-A", "-d", "-R", "-r", "-S", "-p", "-F", "-m", "-x", "-C", "-1U" }, .operands = &.{ "f", "d", "nope", ".", "*" } },
    .{ .name = "mkdir", .flags = &.{ "-p", "-v", "-m 700" }, .operands = &.{ "d/x", "d", "a/b/c", "''" } },
    .{ .name = "rm", .flags = &.{ "-f", "-r", "-v", "-d", "-i" }, .operands = &.{ "f", "d", "nope", "''" } },
    .{ .name = "cp", .flags = &.{ "-r", "-v", "-n", "-i", "-T", "-p" }, .operands = &.{ "f g", "f d", "d e", "nope x", "f f" } },
    .{ .name = "mv", .flags = &.{ "-v", "-n", "-f", "-T" }, .operands = &.{ "f g", "f d", "d e", "nope x", "f f" } },
    .{ .name = "ln", .flags = &.{ "-s", "-f", "-sf", "-v", "-n" }, .operands = &.{ "f l", "f d", "nope l", "f f" } },
    .{ .name = "touch", .flags = &.{ "-c", "-d @0", "-r f", "-a", "-m" }, .operands = &.{ "f", "new", "d/x", "''" } },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) {
        std.debug.print("usage: shellgen script|utils SEED COUNT [UTILITY]\n", .{});
        std.process.exit(2);
    }
    const kind = args[1];
    const seed = try std.fmt.parseInt(u64, args[2], 10);
    const count = try std.fmt.parseInt(u32, args[3], 10);
    var g = Gen.init(gpa, seed);
    defer g.out.deinit();
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buf);
    const w = &stdout.interface;
    try w.print("# Generated by tools/shellgen.zig: {s} {d} {d}{s}{s}.\n", .{
        kind, seed, count, if (args.len > 4) " " else "", if (args.len > 4) args[4] else "",
    });
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const text = if (std.mem.eql(u8, kind, "utils")) text: {
            const u = if (args.len > 4) args[4] else utilities[g.below(utilities.len)].name;
            break :text g.invocation(u);
        } else g.script();
        try w.print("\n#### {s} {d}\n## expect: gnu\n{s}\n", .{ kind, seed +% i, std.mem.trimEnd(u8, text, "\n") });
    }
    try w.flush();
}
