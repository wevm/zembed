//! The files every shell of the benchmark starts from, generated from a fixed seed.
//!
//! `src`, `tests` and `docs` hold a TypeScript project of 24 modules with comments, imports,
//! TODO notes and logging. `logs/app.log`, `data/events.json` and `data/sales.csv` hold
//! records for text and JSON tools. `data/input.txt` is the 1,048,481-byte input of
//! just-bash's `scripts/benchmark-text-allocation.js`. `jb/data` and `jb/project` are the two
//! trees of just-bash's `src/commands/find/find.perf.test.ts`, at the revision
//! `bench/shells/README.md` pins. Every byte is ASCII, so no locale changes a result.
const std = @import("std");
const assert = std.debug.assert;

const modules = [_][]const u8{
    "auth",    "billing", "cache",  "cli",   "config",  "db",
    "events",  "files",   "http",   "jobs",  "logging", "mail",
    "metrics", "orders",  "parser", "queue", "render",  "search",
    "session", "storage", "sync",   "theme", "users",   "util",
};
const verbs = [_][]const u8{
    "load",  "parse", "build", "fetch", "save",  "check", "merge", "split",
    "write", "read",  "close", "open",  "apply", "reset", "track", "sort",
};
const nouns = [_][]const u8{
    "User",   "Order",  "Token",  "Config", "Record", "Entry", "Batch", "Event",
    "Report", "Window", "Buffer", "Schema", "Route",  "Cache", "Queue", "Field",
};
const levels = [_][]const u8{ "INFO", "INFO", "INFO", "INFO", "DEBUG", "WARN", "ERROR" };
const owners = [_][]const u8{ "ana", "ben", "chen", "dee", "eli" };
/// Files per module in `src`.
const files_per_module = 16;
const log_lines = 40_000;
const events = 8_000;
const sales = 20_000;

/// A splitmix64 generator, so every platform writes the same bytes.
const Rng = struct {
    state: u64,

    fn next(self: *Rng) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    fn below(self: *Rng, n: u64) u64 {
        assert(n > 0);
        return self.next() % n;
    }

    fn pick(self: *Rng, items: []const []const u8) []const u8 {
        assert(items.len > 0);
        return items[@intCast(self.below(items.len))];
    }
};

const Writer = struct {
    io: std.Io,
    root: std.Io.Dir,
    buf: std.Io.Writer.Allocating,
    path: [160]u8 = undefined,

    /// Writes the buffered text to `path`, creating its parents, and clears the buffer.
    fn flush(self: *Writer, path: []const u8) !void {
        assert(path.len > 0);
        if (std.fs.path.dirname(path)) |parent| try self.root.createDirPath(self.io, parent);
        try self.root.writeFile(self.io, .{ .sub_path = path, .data = self.buf.written() });
        self.buf.clearRetainingCapacity();
    }

    fn file(self: *Writer, path: []const u8, bytes: []const u8) !void {
        assert(self.buf.written().len == 0);
        try self.buf.writer.writeAll(bytes);
        try self.flush(path);
    }

    /// The path `fmt` formats, valid until the next call.
    fn name(self: *Writer, comptime fmt: []const u8, args: anytype) ![]const u8 {
        assert(fmt.len > 0);
        return std.fmt.bufPrint(&self.path, fmt, args);
    }

    /// Writes `bytes` to the path `fmt` formats.
    fn put(self: *Writer, comptime fmt: []const u8, args: anytype, bytes: []const u8) !void {
        try self.file(try self.name(fmt, args), bytes);
    }
};

/// Writes the fixture into the empty directory `dir`.
pub fn write(io: std.Io, gpa: std.mem.Allocator, dir: []const u8) !void {
    var root = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer root.close(io);
    var w: Writer = .{ .io = io, .root = root, .buf = .init(gpa) };
    defer w.buf.deinit();
    var rng: Rng = .{ .state = 0x7a656d626564 };
    try project(&w, &rng);
    try logs(&w, &rng);
    try records(&w, &rng);
    try findTrees(&w);
}

fn project(w: *Writer, rng: *Rng) !void {
    var path: [128]u8 = undefined;
    for (modules) |module| {
        for (0..files_per_module) |n| {
            try source(&w.buf.writer, rng, module, n);
            try w.flush(try std.fmt.bufPrint(&path, "src/{s}/{s}{d}.ts", .{
                module, rng.pick(&verbs), n,
            }));
        }
        const out = &w.buf.writer;
        try out.print("import {{ describe, it }} from 'vitest'\n" ++
            "import * as m from '../src/{s}'\n\n", .{module});
        for (0..12) |n| try out.print(
            "describe('{s} {d}', () => {{\n  it('keeps {s}', () => {{\n" ++
                "    expect(m).toBeDefined()\n  }})\n}})\n\n",
            .{ module, n, rng.pick(&nouns) },
        );
        try w.flush(try std.fmt.bufPrint(&path, "tests/{s}.test.ts", .{module}));
    }
    for (0..20) |n| {
        const out = &w.buf.writer;
        try out.print("# {s} guide {d}\n\n", .{ rng.pick(&nouns), n });
        for (0..30) |_| try out.print(
            "The {s} module calls {s}{s} before it returns. See src/{s} for details.\n",
            .{ rng.pick(&modules), rng.pick(&verbs), rng.pick(&nouns), rng.pick(&modules) },
        );
        try w.flush(try std.fmt.bufPrint(&path, "docs/guide-{d:0>2}.md", .{n}));
    }
    try w.file("package.json",
        \\{
        \\  "name": "acme-app",
        \\  "version": "2.4.1",
        \\  "type": "module",
        \\  "scripts": { "build": "tsc", "test": "vitest" },
        \\  "dependencies": { "zod": "4.1.0", "pino": "9.0.0" }
        \\}
        \\
    );
    try w.file("README.md", "# acme-app\n\nOrders, billing and users for the ACME store.\n");
    try w.file("tsconfig.json",
        \\{ "compilerOptions": { "strict": true, "target": "es2024" } }
        \\
    );
}

fn source(out: *std.Io.Writer, rng: *Rng, module: []const u8, n: usize) !void {
    try out.print("// The {s} module, part {d}.\n", .{ module, n });
    for (0..1 + rng.below(3)) |_| try out.print(
        "import {{ {s}{s} }} from '../{s}/index'\n",
        .{ rng.pick(&verbs), rng.pick(&nouns), rng.pick(&modules) },
    );
    try out.writeAll("\n");
    for (0..3 + rng.below(8)) |f| {
        const verb = rng.pick(&verbs);
        const noun = rng.pick(&nouns);
        try out.print("export type {s}{d} = " ++
            "{{ id: number; name: string; size: number }}\n\n", .{ noun, f });
        try out.print("export function {s}{s}(input: {s}{d}, limit = {d}): number {{\n", .{
            verb, noun, noun, f, 10 + rng.below(990),
        });
        switch (rng.below(6)) {
            0 => try out.print("  // TODO({s}): handle an empty {s}\n", .{
                rng.pick(&owners), noun,
            }),
            1 => try out.print("  // FIXME: {s} can exceed limit\n", .{noun}),
            2 => try out.print("  console.log('{s}', input.id)\n", .{verb}),
            3 => try out.print(
                "  if (input.size > limit) throw new Error('{s} too large')\n",
                .{noun},
            ),
            else => {},
        }
        for (0..2 + rng.below(6)) |k| try out.print(
            "  const v{d} = input.size * {d} + input.id\n",
            .{ k, 1 + rng.below(97) },
        );
        try out.print("  return v0 % limit\n}}\n\n", .{});
    }
}

fn logs(w: *Writer, rng: *Rng) !void {
    const out = &w.buf.writer;
    const paths = [_][]const u8{
        "/api/users", "/api/orders", "/api/login", "/health", "/api/cart",
    };
    const codes = [_][]const u8{ "200", "200", "200", "201", "304", "401", "404", "500" };
    for (0..log_lines) |n| {
        const level = rng.pick(&levels);
        try out.print("2026-11-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z " ++
            "{s} {s} {s} status={s} latency_ms={d} user=u{d}\n", .{
            1 + n * 28 / log_lines, rng.below(24),      rng.below(60),    rng.below(60),
            level,                  rng.pick(&modules), rng.pick(&paths), rng.pick(&codes),
            rng.below(900) + 1,     rng.below(500),
        });
    }
    try w.flush("logs/app.log");
}

fn records(w: *Writer, rng: *Rng) !void {
    const out = &w.buf.writer;
    const kinds = [_][]const u8{ "view", "click", "purchase", "refund", "signup" };
    try out.writeAll("[\n");
    for (0..events) |n| {
        try out.print(
            "  {{\"id\": {d}, \"user\": \"u{d}\", \"type\": \"{s}\", " ++
                "\"amount\": {d}.{d:0>2}, \"tags\": [\"{s}\", \"{s}\"], \"ok\": {s}}}{s}\n",
            .{
                n,                                rng.below(500),
                rng.pick(&kinds),                 rng.below(300),
                rng.below(100),                   rng.pick(&modules),
                rng.pick(&modules),               if (rng.below(5) == 0) "false" else "true",
                if (n + 1 == events) "" else ",",
            },
        );
    }
    try out.writeAll("]\n");
    try w.flush("data/events.json");
    try out.writeAll("date,region,product,units,price\n");
    const regions = [_][]const u8{ "north", "south", "east", "west" };
    for (0..sales) |n| try out.print("2026-{d:0>2}-{d:0>2},{s},{s},{d},{d}.{d:0>2}\n", .{
        1 + n % 12,        1 + rng.below(28), rng.pick(&regions), rng.pick(&nouns),
        1 + rng.below(20), rng.below(200),    rng.below(100),
    });
    try w.flush("data/sales.csv");
    // just-bash: "aaabbbccc\n".repeat(104_849).slice(0, 1_048_481).
    var left: usize = 1_048_481;
    while (left > 0) {
        const line = "aaabbbccc\n";
        const take = @min(left, line.len);
        try out.writeAll(line[0..take]);
        left -= take;
    }
    try w.flush("data/input.txt");
}

/// The trees of find.perf.test.ts: createLargeFilesystem and createProjectFilesystem.
fn findTrees(w: *Writer) !void {
    for (1..6) |org| for (1..11) |repo| {
        const base = .{ org, repo };
        const at = "jb/data/org{d}/repo{d}/";
        for (1..6) |pr| {
            try w.buf.writer.print("{{\"pr\": {d}}}", .{pr});
            try w.flush(try w.name(at ++ "pulls/{d}.json", base ++ .{pr}));
        }
        for (1..4) |pr| {
            try w.put(at ++ "pulls/archive/2024/pr{d}.json", base ++ .{pr}, "{\"archived\": true}");
        }
        for (1..4) |issue| {
            try w.buf.writer.print("{{\"issue\": {d}}}", .{issue});
            try w.flush(try w.name(at ++ "issues/{d}.json", base ++ .{issue}));
        }
        try w.put(at ++ "src/index.ts", base, "export {}");
        try w.put(at ++ "src/lib/utils.ts", base, "export const util = 1;");
        try w.put(at ++ "src/lib/helpers.ts", base, "export const helper = 1;");
        try w.put(at ++ "package.json", base, "{}");
        try w.put(at ++ "README.md", base, "# Repo");
    };
    for ([_][2][]const u8{
        .{ "package.json", "{}" },
        .{ "tsconfig.json", "{}" },
        .{ ".eslintrc.js", "module.exports = {}" },
        .{ ".prettierrc", "{}" },
        .{ "jest.config.js", "module.exports = {}" },
        .{ "README.md", "# Project" },
        .{ ".git/config", "" },
        .{ ".git/HEAD", "ref: refs/heads/main" },
        .{ ".git/objects/pack/pack-1.pack", "" },
        .{ ".git/objects/pack/pack-1.idx", "" },
        .{ "public/logo.png", "" },
        .{ "public/banner.jpg", "" },
        .{ "public/icon.gif", "" },
        .{ "public/sprite.svg", "" },
        .{ "public/favicon.ico", "" },
    }) |f| try w.put("jb/project/{s}", .{f[0]}, f[1]);
    const p = "jb/project/";
    for (1..11) |i| {
        try w.put(p ++ "src/module{d}/index.ts", .{i}, "export {}");
        try w.put(p ++ "src/module{d}/utils.ts", .{i}, "export const x = 1");
        try w.put(p ++ "src/module{d}/index.test.ts", .{i}, "test('x', () => {})");
        try w.put(p ++ "src/module{d}/utils.spec.ts", .{i}, "describe('x', () => {})");
        try w.put(p ++ ".git/objects/ab/object{d}", .{i}, "");
        for ([_][]const u8{ "index.js", "index.js.map", "index.d.ts" }) |name|
            try w.put(p ++ "dist/module{d}/{s}", .{ i, name }, "");
    }
    for (1..6) |i| try w.put(p ++ "src/__tests__/integration{d}.test.ts", .{i}, "test()");
    for (1..21) |pkg| {
        try w.put(p ++ "node_modules/package{d}/index.js", .{pkg}, "");
        try w.put(p ++ "node_modules/package{d}/lib/util.js", .{pkg}, "");
        try w.put(p ++ "node_modules/package{d}/package.json", .{pkg}, "{}");
        const nested = p ++ "node_modules/package{d}/node_modules/dep{d}/index.js";
        for (1..4) |dep| try w.put(nested, .{ pkg, dep }, "");
    }
}
