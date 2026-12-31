//! Compiles seeded token sequences as TypeScript and as JavaScript, most of which are no program.
//! A leading throw keeps an accepted one from running, as in tests/typescript.zig. Built on
//! record.zig, so `conform --replay` compares each error's text, position and fuel.
//!
//! syntax [FIRST] [COUNT]
const std = @import("std");
const backend = @import("cell");

const tokens = [_][]const u8{
    "a",                            "b",               "T",                      "U",        "f",         "#p",        "0",       "1n",
    "'s'",                          "`t${",            "}`",                     "/r/g",     "/",         "(",         ")",       "[",
    "]",                            "{",               "}",                      "<",        ">",         ">>",        "=",       "=>",
    "==",                           "!",               "?",                      "?.",       ":",         ";",         ",",       ".",
    "...",                          "|",               "&",                      "+",        "++",        "-",         "*",       "**",
    "%",                            "~",               "@",                      "\n",       "//c\n",     "/*c*/",     "\\u0061", "=1",
    "as",                           "async",           "await",                  "break",    "case",      "catch",     "class",   "const",
    "continue",                     "declare",         "default",                "delete",   "do",        "else",      "enum",    "export",
    "extends",                      "finally",         "for",                    "from",     "function",  "get",       "if",      "implements",
    "import",                       "in",              "infer",                  "is",       "interface", "keyof",     "let",     "namespace",
    "new",                          "null",            "of",                     "private",  "public",    "readonly",  "return",  "satisfies",
    "set",                          "static",          "super",                  "switch",   "this",      "throw",     "try",     "type",
    "typeof",                       "undefined",       "unknown",                "var",      "void",      "while",     "with",    "yield",
    "abstract",                     "using",           "x: T",                   "(x)",      "() => ",    "<T>(x: T)", "f<T>(x)", "let x = ",
    "class C { ",                   "return x",        "type T = ",              "{ a: 1 }", "[a, b]",    "as const",  "x!",      "x?: T",
    "for (let i = 0; i < 2; i++) ", "function f() { ", "async function* g() { ", "if (a) ",  "\u{e9}",    "\xff",
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const count = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1000;
    var cell = try backend.Cell.open(.{ .memory_bytes = 4 << 20, .seed = 1 });
    defer cell.close();
    var accepted: u64 = 0;
    for (first..first + count) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rng = prng.random();
        var source: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&source);
        try w.writeAll("throw 0;\n");
        for (0..rng.intRangeAtMost(u32, 1, 24)) |_| {
            try w.writeAll(tokens[rng.uintLessThan(u32, tokens.len)]);
            if (rng.uintLessThan(u32, 3) > 0) try w.writeByte(' ');
        }
        for ([_]backend.Language{ .ts, .js }) |language| {
            try cell.recycle();
            if (cell.startWithLanguage(backend.empty_context, w.buffered(), language) != .failed) return error.Diverged;
            accepted += @intFromBool(std.mem.indexOf(u8, cell.report(), "SyntaxError") == null);
        }
    }
    std.debug.print("syntax: {d} sources from seed {d}, {d} compiled\n", .{ count * 2, first, accepted });
}
