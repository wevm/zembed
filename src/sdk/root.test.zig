//! Drive `root.zig` through the public `sdk` module: owners, views, actions, fresh runs,
//! cells, sessions and host files. The build runs it on the default and Node images.
const std = @import("std");
const sdk = @import("sdk");
const config = @import("config");
const intl_locales = @import("intl_locales");
const host = @import("test_host.zig");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Runtime = sdk.Runtime;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectEqualSlices = testing.expectEqualSlices;
const expectError = testing.expectError;
const expectExecError = host.expectExecError;

// The build compiles one binary from this root. Each test file sits beside its module.
test {
    _ = @import("guest_files.test.zig");
    _ = @import("github.test.zig");
    _ = @import("stores.test.zig");
    _ = @import("sqlite.test.zig");
}

const default_limits = .{ .fuel = 100_000_000, .memory_bytes = 64 << 20 };

fn expectDefaults(capabilities: Runtime.Capabilities) !void {
    try expectEqualStrings("/work", capabilities.cwd.?);
    const roots = capabilities.permissions.?;
    try expectEqual(1, roots.read.len);
    try expectEqualStrings("/work", roots.read[0]);
    try expectEqualStrings("/work", roots.write[0]);
    try expectEqual(default_limits.fuel, capabilities.limits.fuel);
    try expectEqual(default_limits.memory_bytes, capabilities.limits.memory_bytes);
    try expectEqual(0, capabilities.env.len);
    try expectEqual(0, capabilities.net.len);
    try expectEqual(1, capabilities.languages.len);
    try expectEqualStrings("js", capabilities.languages[0]);
}

test "create: shares default tools with guests without widening views" {
    const choices = [_][]const Runtime.Tool{
        &.{}, &.{sdk.fs(.{})}, &.{ sdk.javascript(.{}), sdk.fs(.{}) },
    };
    for (choices) |tools| {
        var box = try Runtime.create(gpa, io, .{ .tools = tools });
        defer box.deinit();
        try expectDefaults(box.capabilities);
        try expectEqual(0, box.capabilities.tools.len);
        _ = try box.fs.writeText(.{ .target = .{ .path = "x" }, .text = "private" });
        try host.expectRun(box.js, "text(await tools.fs.readFile('x', 'utf8'))", "private");
        const disabled = try box.scope(.{ .tools = &.{} });
        try expectEqual(0, disabled.capabilities.languages.len);
        try expect(disabled.capabilities.permissions == null);
        var buf: [8]u8 = undefined;
        const read: Runtime.Files.Read = .{ .path = "x", .buffer = &buf };
        try expectError(error.Denied, disabled.fs.readFile(read));
        try expectError(error.Denied, disabled.scope(.{ .tools = &.{"fs"} }));
        try expectExecError(error.Denied, disabled.js.exec("text(1)", .{}));
    }
}

test "create: grants 100 million units of fuel unless the host raises it to 10 billion" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    try expectEqual(100_000_000, box.capabilities.limits.fuel);
    try expectError(error.Limit, box.scope(.{ .limits = .{ .fuel = 100_000_001 } }));
    var busy = try Runtime.create(gpa, io, .{ .limits = .{ .fuel = 10_000_000_000 } });
    defer busy.deinit();
    try expectEqual(10_000_000_000, busy.capabilities.limits.fuel);
    const over: Runtime.Create = .{ .limits = .{ .fuel = 10_000_000_001 } };
    try expectError(error.Limit, Runtime.create(gpa, io, over));
}

test "create: lite installs only the named tools" {
    var empty = try Runtime.createLite(gpa, io, .{});
    defer empty.deinit();
    try expect(empty.capabilities.cwd == null);
    try expect(empty.capabilities.permissions == null);
    try expectEqual(0, empty.capabilities.languages.len);
    try expectError(error.Denied, empty.scope(.{ .tools = &.{"js"} }));
    try expectError(error.Denied, empty.scope(.{ .tools = &.{"fs"} }));
    try expectError(error.CapabilityDenied, empty.js.session.create(.{}));
    try expectError(error.CapabilityDenied, empty.js.spawn("text(1)", .{}));
    try expectExecError(error.Denied, empty.js.exec("text(1)", .{}));
    var buf: [1]u8 = undefined;
    try expectError(error.Denied, empty.fs.readFile(.{ .path = "x", .buffer = &buf }));
    // A view of a volume needs the volume.
    try expectError(error.Unsupported, empty.scope(.{ .cwd = "/work" }));

    var js = try Runtime.createLite(gpa, io, .{ .tools = &.{sdk.javascript(.{})} });
    defer js.deinit();
    try expect(js.capabilities.permissions == null);
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Denied, js.js.exec("await tools.fs.readFile('x')", .{
        .diagnostics = &diag,
    }));
    try expectEqualStrings("fs.readFile", diag.tool.?);

    var files = try Runtime.createLite(gpa, io, .{
        .tools = &.{sdk.fs(.{})},
        .files = &.{.{ .path = "/work/a", .data = "A" }},
    });
    defer files.deinit();
    try expectEqual(0, files.capabilities.languages.len);
    try expectEqualStrings("A", try files.fs.readFile(.{ .path = "a", .buffer = &buf }));
    try expectExecError(error.Denied, files.js.exec("text(1)", .{}));
}

test "create: rejects duplicate tools and unsupported options" {
    const Case = struct { options: Runtime.Create, lite: bool = false };
    const actions = &[_]Runtime.Action{.{ .name = "price", .run = host.price }};
    const bad = &[_]Runtime.Action{.{ .name = "", .run = host.price }};
    const twice = &[_]Runtime.Action{
        .{ .name = "price", .run = host.price },
        .{ .name = "price", .run = host.price },
    };
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    const backend: Runtime.Filesystem.Backend = undefined;
    const cases = [_]Case{
        .{ .options = .{ .tools = &.{ sdk.javascript(.{}), sdk.javascript(.{}) } } },
        .{ .options = .{ .tools = &.{ sdk.fs(.{}), sdk.fs(.{}) } } },
        .{ .options = .{ .tools = &.{sdk.tool(.{ .name = "market", .actions = bad })} } },
        .{ .options = .{ .tools = &.{sdk.tool(.{ .name = "market", .actions = twice })} } },
        .{ .options = .{ .tools = &.{sdk.tool(.{ .name = "market", .actions = &.{} })} } },
        .{ .options = .{ .tools = &.{sdk.tool(.{ .name = "invoke", .actions = actions })} } },
        .{ .options = .{ .tools = &.{sdk.tool(.{ .name = "then", .actions = actions })} } },
        .{ .options = .{ .tools = &.{sdk.tool(.{ .name = "9lives", .actions = actions })} } },
        .{ .options = .{ .tools = &.{sdk.tool(.{ .name = "a-b", .actions = actions })} } },
        .{ .options = .{ .tools = &.{
            sdk.tool(.{ .name = "market", .actions = actions }),
            sdk.tool(.{ .name = "market", .actions = actions }),
        } } },
        .{ .options = .{ .id = "work" } },
        .{ .options = .{ .store = &store, .tools = &.{sdk.fs(.{ .backend = backend })} } },
        .{ .options = .{ .files = &.{.{ .path = "/work/a", .data = "" }} }, .lite = true },
        .{ .options = .{ .store = &store }, .lite = true },
        .{ .options = .{ .env = &.{.{ .name = "A=B", .value = "x" }} } },
        .{ .options = .{ .env = &.{.{ .name = "", .value = "x" }} } },
        .{ .options = .{ .env = &.{.{ .name = "A", .value = "x\x00" }} } },
        .{ .options = .{ .env = &.{ .{ .name = "A", .value = "1" }, .{ .name = "A", .value = "2" } } } },
        .{ .options = .{ .permissions = .{ .net = &.{"Bad Host"} } } },
        .{ .options = .{ .permissions = .{ .net = &.{ "a.org", "a.org" } } } },
        .{ .options = .{ .permissions = .{ .net = &.{""} } } },
        // A host grant without a registered transport could never send.
        .{ .options = .{ .permissions = .{ .net = &.{"a.org"} } } },
        .{ .options = .{ .tools = &.{ sdk.network(.{ .send = Site.send }), sdk.network(.{ .send = Site.send }) } } },
    };
    for (cases) |case| {
        const result = if (case.lite)
            Runtime.createLite(gpa, io, case.options)
        else
            Runtime.create(gpa, io, case.options);
        try expectError(error.Unsupported, result);
    }
    try expectError(error.Unsupported, Runtime.restore(gpa, io, .{}));
    try expectError(error.Unsupported, Runtime.restoreLite(gpa, io, .{ .store = &store }));
    try expectError(error.Unsupported, Runtime.restore(gpa, io, .{
        .store = &store,
        .files = &.{.{ .path = "/work/a", .data = "" }},
    }));
    try expectError(error.InvalidPath, Runtime.create(gpa, io, .{
        .permissions = .{ .read = &.{"/work\x00/tmp"} },
    }));
}

test "create: links only the libraries of the image" {
    const supported: []const Runtime.Library = if (config.node)
        &.{ .esnext, .web, .node, .@"esnext.intl", .@"esnext.temporal" }
    else
        &.{.esnext};
    for (supported) |library| {
        var box = try Runtime.create(gpa, io, .{
            .tools = &.{sdk.javascript(.{ .lib = &.{library} })},
        });
        box.deinit();
    }
    const missing: []const Runtime.Library = if (config.node)
        &.{}
    else
        &.{ .web, .node, .@"esnext.intl", .@"esnext.temporal" };
    for (missing) |library| try expectError(error.Unsupported, Runtime.create(gpa, io, .{
        .tools = &.{sdk.javascript(.{ .lib = &.{library} })},
    }));
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    const want = if (config.node) "function|object" else "undefined|undefined";
    try host.expectRun(box.js, "text([typeof require, typeof process].join('|'))", want);
}

test "create: adds Intl and Temporal to the image that links them" {
    if (!config.intl) return error.SkipZigTest;
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{sdk.javascript(.{ .lib = &.{ .node, .@"esnext.intl" } })},
    });
    defer box.deinit();
    // Expected values follow ECMA-402 and the Temporal proposal for the UTC epoch. A runtime
    // given no locale files formats de-DE in English, its fallback locale.
    var run = try box.js.exec(
        \\const date = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', dateStyle: 'long' })
        \\text([date.format(0), new Intl.NumberFormat('de-DE').format(1234.5),
        \\  Temporal.PlainDate.from('2026-12-31').add({ days: 1 }).toString(),
        \\  require('node:path').join('a', 'b')].join('|'))
    , .{});
    defer run.deinit();
    try host.expectOnly(run, "January 1, 1970|1,234.5|2027-01-01|a/b");
}

test "images: add a locale beyond the default to a setup image" {
    if (!config.intl) return error.SkipZigTest;
    const image = try sdk.images.build(gpa, .{ .scripts = &.{@embedFile("intl_de")} });
    defer gpa.free(image);
    var german = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{
        .image = image,
        .locales = &.{.{ .tag = "de", .bytes = localeFile("de") }},
    })} });
    defer german.deinit();
    var english = try Runtime.create(gpa, io, .{});
    defer english.deinit();
    // Expected values follow ECMA-402 and CLDR's de data: phonebook order sorts ä as ae. A
    // runtime serves English and the locales its host supplies, so the plain one formats
    // English, as ResolveLocale's fallback to the default locale does, and the root order
    // sorts ä before ad.
    const probe =
        \\const utc = { timeZone: 'UTC', dateStyle: 'long' }
        \\text([new Intl.NumberFormat('de-DE').format(1234.5),
        \\  new Intl.DateTimeFormat('de-DE', utc).format(0),
        \\  ['ä', 'ad'].sort(new Intl.Collator('de-DE-u-co-phonebk').compare).join(),
        \\  Intl.DateTimeFormat.supportedLocalesOf('de-DE').length].join('|'))
    ;
    try host.expectRun(german.js, probe, "1.234,5|1. Januar 1970|ad,ä|1");
    try host.expectRun(english.js, probe, "1,234.5|January 1, 1970|ä,ad|0");
}

/// Every locale file, as a host supplies them.
fn allLocales(list: *[intl_locales.all.len]Runtime.Locale) []const Runtime.Locale {
    inline for (intl_locales.all, 0..) |file, i| list[i] = .{ .tag = file[0], .bytes = file[1] };
    std.debug.assert(list.len > 1);
    return list;
}

/// The file of `tag`, as a host supplies it.
fn localeFile(comptime tag: []const u8) []const u8 {
    inline for (intl_locales.all) |file| if (comptime std.mem.eql(u8, file[0], tag)) return file[1];
    @compileError("no locale file " ++ tag);
}

test "create: formats a supplied locale and binds it into snapshots" {
    if (!config.intl) return error.SkipZigTest;
    const de = localeFile("de");
    const german: []const Runtime.Tool = &.{sdk.javascript(.{
        .lib = &.{.@"esnext.intl"},
        .locales = &.{.{ .tag = "de", .bytes = de }},
    })};
    var box = try Runtime.create(gpa, io, .{ .tools = german });
    defer box.deinit();
    // CLDR's de data groups thousands with a period and marks decimals with a comma.
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    {
        var cell = try box.js.spawn("const f = new Intl.NumberFormat('de-DE')\n" ++
            "text([f.format(1234.5), f.resolvedOptions().locale].join('|'))\n" ++
            "text(f.format(await tools.price()))", .{});
        defer cell.deinit();
        try host.expectEvent(cell.state().events, 0, "1.234,5|de-DE");
        try snapshotOf(&cell, &bytes);
    }
    var same = try Runtime.create(gpa, io, .{ .tools = german });
    defer same.deinit();
    var restored = try same.js.restore(bytes.written());
    defer restored.deinit();
    try restored.resolve(.{ .id = restored.state().pending[0].id, .value = "5678.25" });
    try host.expectEvent(restored.state().events, 0, "5.678,25");
    // A file under the same tag with another body, its SHA-256 updated, refuses it as well.
    const edited = try gpa.dupe(u8, de);
    defer gpa.free(edited);
    edited[edited.len - 1] ^= 1;
    std.crypto.hash.sha2.Sha256.hash(edited[96..], edited[40..][0..32], .{});
    var changed = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{
        .lib = &.{.@"esnext.intl"},
        .locales = &.{.{ .tag = "de", .bytes = edited }},
    })} });
    defer changed.deinit();
    try expectError(error.StaleSnapshot, changed.js.restore(bytes.written()));
    try expectEqualStrings("locale de differs", changed.localeRefusal());
    // A runtime without the file refuses the snapshot and names the locale it lacks.
    var plain = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .lib = &.{.@"esnext.intl"} })} });
    defer plain.deinit();
    try expectError(error.StaleSnapshot, plain.js.restore(bytes.written()));
    try expectEqualStrings("locale de missing", plain.localeRefusal());
    try host.expectRun(plain.js, "text([new Intl.NumberFormat('de-DE').format(1234.5), " ++
        "Intl.NumberFormat.supportedLocalesOf('de-DE').length].join('|'))", "1,234.5|0");
    // A file under another tag's key fails creation, so no runtime serves it as that locale.
    const mislabeled: Runtime.Create = .{ .tools = &.{sdk.javascript(.{
        .lib = &.{.@"esnext.intl"},
        .locales = &.{.{ .tag = "fr", .bytes = de }},
    })} };
    try expectError(error.InvalidLocale, Runtime.create(gpa, io, mislabeled));
}

/// A snapshot of a cell waiting on `tools.price` in a runtime with `locales`.
fn priceSnapshot(locales: []const Runtime.Locale, bytes: *std.Io.Writer.Allocating) !void {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{localeTool(locales)} });
    defer box.deinit();
    const source = if (config.intl)
        "text(new Intl.NumberFormat('de-DE').format(await tools.price()))"
    else
        "text(await tools.price())";
    var cell = try box.js.spawn(source, .{});
    defer cell.deinit();
    try snapshotOf(&cell, bytes);
}

/// The JavaScript tool with `locales`, on the Intl image where the suite links it.
fn localeTool(locales: []const Runtime.Locale) Runtime.Tool {
    const intl: []const Runtime.Library = &.{.@"esnext.intl"};
    return sdk.javascript(.{ .lib = if (config.intl) intl else &.{}, .locales = locales });
}

/// Restores `bytes` in a runtime with `locales` and returns its refusal, or "" once it resumes.
fn refusalUnder(locales: []const Runtime.Locale, bytes: []const u8, out: *[32]u8) ![]const u8 {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{localeTool(locales)} });
    defer box.deinit();
    var cell = box.js.restore(bytes) catch |err| switch (err) {
        error.StaleSnapshot => {
            const text = box.localeRefusal();
            @memcpy(out[0..text.len], text);
            return out[0..text.len];
        },
        else => return err,
    };
    defer cell.deinit();
    try cell.resolve(.{ .id = cell.state().pending[0].id, .value = "5678.25" });
    // CLDR's de data groups thousands with a period and marks decimals with a comma.
    if (config.intl) try host.expectEvent(cell.state().events, 0, "5.678,25");
    return "";
}

test "create: serves the built-in locales natively and binds them as the same files by hand" {
    // The build lists the same tags in the same order (src/intl/tags.zig through build.zig).
    try expectEqual(intl_locales.all.len, sdk.locales.builtin.len);
    inline for (intl_locales.all, 0..) |file, i| try expectEqualStrings(file[0], sdk.locales.builtin[i].tag);
    var list: [intl_locales.all.len]Runtime.Locale = undefined;
    const by_hand = allLocales(&list);
    if (config.intl) {
        var box = try Runtime.create(gpa, io, .{ .tools = &.{localeTool(sdk.locales.builtin)} });
        defer box.deinit();
        try host.expectRun(box.js, "const f = new Intl.NumberFormat('de-DE')\n" ++
            "text([f.format(1234.5), f.resolvedOptions().locale,\n" ++
            "  Intl.NumberFormat.supportedLocalesOf(['uk', 'zh-HK', 'fr-CA']).length].join('|'))", "1.234,5|de-DE|3");
    }
    var buffer: [32]u8 = undefined;
    var shortcut: std.Io.Writer.Allocating = .init(gpa);
    defer shortcut.deinit();
    try priceSnapshot(sdk.locales.builtin, &shortcut);
    try expectEqualStrings("", try refusalUnder(by_hand, shortcut.written(), &buffer));
    try expectEqualStrings("", try refusalUnder(sdk.locales.builtin, shortcut.written(), &buffer));
    var hand: std.Io.Writer.Allocating = .init(gpa);
    defer hand.deinit();
    try priceSnapshot(by_hand, &hand);
    try expectEqualStrings("", try refusalUnder(sdk.locales.builtin, hand.written(), &buffer));
    // The tags sort with `ar` first, so a runtime with fewer files misses it first.
    try expectEqualStrings("locale ar missing", try refusalUnder(&.{}, shortcut.written(), &buffer));
    const de: []const Runtime.Locale = &.{.{ .tag = "de", .bytes = localeFile("de") }};
    try expectEqualStrings("locale ar missing", try refusalUnder(de, shortcut.written(), &buffer));
    // One built-in entry in a list of its own binds as its file by hand.
    const at = for (sdk.locales.builtin, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.tag, "de")) break i;
    } else unreachable;
    var german: std.Io.Writer.Allocating = .init(gpa);
    defer german.deinit();
    try priceSnapshot(de, &german);
    try expectEqualStrings("", try refusalUnder(sdk.locales.builtin[at .. at + 1], german.written(), &buffer));
    try expectEqualStrings("locale ar extra", try refusalUnder(sdk.locales.builtin, german.written(), &buffer));
    // A by-hand de file with another body and its SHA-256 updated differs from the built-in one.
    const edited = try gpa.dupe(u8, localeFile("de"));
    defer gpa.free(edited);
    edited[edited.len - 1] ^= 1;
    std.crypto.hash.sha2.Sha256.hash(edited[96..], edited[40..][0..32], .{});
    list[at].bytes = edited;
    try expectEqualStrings("locale de differs", try refusalUnder(&list, shortcut.written(), &buffer));
}

/// Whether `id` is a line of the departures list, before any `#` comment.
fn departs(list: []const u8, id: []const u8) bool {
    var lines = std.mem.splitScalar(u8, list, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        const end = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
        if (std.mem.eql(u8, line[0..end], id)) return true;
    }
    std.debug.assert(count <= list.len + 1);
    return false;
}

test "create: formats numbers, plurals, locales, collation and dates as Node does" {
    if (!config.intl) return error.SkipZigTest;
    var list: [intl_locales.all.len]Runtime.Locale = undefined;
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{sdk.javascript(.{ .lib = &.{ .node, .@"esnext.intl" }, .locales = allLocales(&list) })},
        .limits = .{ .fuel = 10_000_000_000 },
    });
    defer box.deinit();
    // Each case's expected text is Node's, recorded as a SHA-256 by tests/intl/record.mjs from
    // djs's parity suites. tests/intl/departures.txt lists the cases Zembed formats otherwise.
    const departures = @embedFile("intl_departures");
    // Each case compacts the Intl image's heap several times, so Verify runs every eighth case
    // and `zig build test:zig:intl-parity` runs all of them with ZEMBED_INTL_PARITY_ALL set.
    const all = try std.testing.environ.containsUnempty(gpa, "ZEMBED_INTL_PARITY_ALL");
    var lines = std.mem.splitScalar(u8, @embedFile("intl_parity"), '\n');
    _ = lines.next();
    var failed: u32 = 0;
    var cases: u32 = 0;
    var ran: u32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        cases += 1;
        if (!all and (cases - 1) % 8 != 0) continue;
        ran += 1;
        const Case = struct { id: []const u8, sha256: []const u8, src: []const u8 };
        const parsed = try std.json.parseFromSlice(Case, gpa, line, .{});
        defer parsed.deinit();
        const case = parsed.value;
        var run = try box.js.exec(case.src, .{});
        defer run.deinit();
        var digest: [32]u8 = undefined;
        const text = if (run.output.len == 1 and run.output[0] == .text) run.output[0].text else "";
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        const same = std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), case.sha256);
        if (same == departs(departures, case.id)) {
            std.log.err("{s}: {s}", .{ case.id, if (same) "listed but matches Node" else "differs from Node" });
            failed += 1;
        }
    }
    try expectEqual(553, cases);
    try expectEqual(@as(u32, if (all) 553 else 70), ran);
    try expectEqual(0, failed);
}

test "create: keeps tools under runtime so no tool name clashes with a global" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{sdk.tool(.{
            .name = "fetch",
            .actions = &.{.{ .name = "get", .run = host.price }},
        })},
    });
    defer box.deinit();
    const want = if (config.node) "[\"function\",\"undefined\",21]" else "[\"undefined\",\"undefined\",21]";
    try host.expectRun(box.js, "text([typeof fetch, typeof globalThis.fs, " ++
        "await tools.fetch.get()])", want);
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var first = try session.exec("var fetch = 1; var fs = 2", .{});
    first.deinit();
    var next = try session.exec("text([fetch, fs, await tools.fetch.get()])", .{});
    defer next.deinit();
    try host.expectOnly(next, "[1,2,21]");
}

test "create: runs typed source unless JavaScript opts out" {
    const source =
        \\const n: number = 21
        \\await tools.fs.writeText({ path: 'n', text: String(n * 2) })
        \\text((await tools.fs.readText({ path: 'n' })).text)
    ;
    var owner = try Runtime.create(gpa, io, .{});
    defer owner.deinit();
    try host.expectRun(owner.js, source, "42");
    var plain = try Runtime.create(gpa, io, .{
        .tools = &.{sdk.javascript(.{ .typescript = false })},
    });
    defer plain.deinit();
    try expectExecError(error.Failed, plain.js.exec(source, .{}));
    try host.expectRun(plain.js, "text(42)", "42");
}

test "create: narrows variables and hosts but cannot add one" {
    var site: Site = .{};
    defer site.sent.deinit(gpa);
    var box = try Runtime.create(gpa, io, .{
        .env = &.{ .{ .name = "NODE_ENV", .value = "test" }, .{ .name = "SECRET", .value = "x" } },
        .permissions = .{ .net = &.{ "api.example.org", "cdn.example.org" } },
        .tools = &.{ sdk.javascript(.{}), sdk.network(.{ .context = &site, .send = Site.send }) },
    });
    defer box.deinit();
    try expectEqual(2, box.capabilities.env.len);
    try expectEqual(2, box.capabilities.net.len);
    const narrow = try box.scope(.{ .permissions = .{
        .env = &.{"NODE_ENV"},
        .net = &.{"api.example.org"},
    } });
    try expectEqual(1, narrow.capabilities.env.len);
    try expectEqual(1, narrow.capabilities.net.len);
    // A scope that names only variables and hosts keeps the file roots.
    try expectEqualStrings("/work", narrow.capabilities.permissions.?.write[0]);
    try expectError(error.Denied, narrow.scope(.{ .permissions = .{ .env = &.{"SECRET"} } }));
    try expectError(error.Denied, box.scope(.{ .permissions = .{ .env = &.{"HOME"} } }));
    try expectError(error.Denied, narrow.scope(.{ .permissions = .{ .net = &.{"cdn.example.org"} } }));
    try expectError(error.Unsupported, box.scope(.{ .permissions = .{ .env = &.{ "SECRET", "SECRET" } } }));
    try expectError(error.Unsupported, box.scope(.{ .permissions = .{ .net = &.{ "a", "a" } } }));
    if (!config.node) return;
    const read = "text([process.env.NODE_ENV ?? null, process.env.SECRET ?? null])";
    try host.expectRun(narrow.js, read, "[\"test\",null]");
    try host.expectRun(box.js, read, "[\"test\",\"x\"]");
}

/// A real transport over a fixed site map. Redirect targets are hand-picked per path.
const Site = struct {
    sent: std.ArrayList(u8) = .empty,

    fn send(context: ?*anyopaque, _: std.Io, hop: Runtime.Network.Hop) std.Io.Cancelable!Runtime.Network.Reply {
        const self: *Site = @ptrCast(@alignCast(context.?));
        self.sent.print(gpa, "{s}\n", .{hop.url}) catch return .{ .message = "Tool failed" };
        const prefix = "https://api.example.org";
        std.debug.assert(std.mem.startsWith(u8, hop.url, prefix));
        const path = hop.url[prefix.len..];
        const Moved = struct { path: []const u8, status: u16, location: []const u8 };
        const moves = [_]Moved{
            .{ .path = "/away", .status = 302, .location = "https://evil.example.org/steal" },
            .{ .path = "/hop", .status = 307, .location = "/price" },
            .{ .path = "/loop", .status = 301, .location = "/loop" },
            .{ .path = "/slash", .status = 302, .location = "https://api.example.org\\@evil.com/" },
        };
        // The request left, then the connection dropped: the reply is lost.
        if (std.mem.eql(u8, path, "/lost")) return .{ .message = "Tool failed" };
        for (moves) |move| if (std.mem.eql(u8, path, move.path)) {
            const location = hop.allocator.dupe(u8, move.location) catch return .{ .message = "Tool failed" };
            return .{ .response = .{ .status = move.status, .location = location } };
        };
        const size: usize = if (std.mem.eql(u8, path, "/big")) hop.max_body + 1 else 2;
        const body = hop.allocator.alloc(u8, size) catch return .{ .message = "Tool failed" };
        @memset(body, 'x');
        if (size == 2) @memcpy(body, "21");
        return .{ .response = .{ .status = 200, .body = body } };
    }
};

test "network: checks every hop against the grant before the transport sees it" {
    var site: Site = .{};
    defer site.sent.deinit(gpa);
    var box = try Runtime.create(gpa, io, .{
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{ sdk.javascript(.{}), sdk.network(.{ .context = &site, .send = Site.send }) },
    });
    defer box.deinit();
    try expectEqual(1, box.capabilities.tools.len);
    try expectEqualStrings("net", box.capabilities.tools[0]);
    // A relative redirect on the granted host is followed. A redirect off it never leaves.
    const paths =
        \\const out = []
        \\for (const path of ['/hop', '/away', '/big', '/loop', '/slash'])
        \\  out.push(await tools.net.fetch({ url: 'https://api.example.org' + path })
        \\    .then((r) => r.status + ':' + r.body, (e) => e.message))
        \\text(out.join(','))
    ;
    try host.expectRun(box.js, paths, "200:21,Denied,Limit,Denied,Denied");
    const loop = "https://api.example.org/loop\n";
    try expectEqualStrings("https://api.example.org/hop\nhttps://api.example.org/price\n" ++
        "https://api.example.org/away\nhttps://api.example.org/big\n" ++
        loop ++ loop ++ loop ++ loop ++ loop ++ loop ++
        "https://api.example.org/slash\n", site.sent.items);
    site.sent.clearRetainingCapacity();
    const direct =
        \\const out = []
        \\for (const input of [null, { url: 1 }, { url: 'http://api.example.org/price' },
        \\    { url: 'https://api.example.org:8443/price' },
        \\    { url: 'https://user:secret@api.example.org/price' },
        \\    { url: 'https://sub.api.example.org/price' },
        \\    { url: 'https://api.example.org\\@evil.com/' },
        \\    { url: 'https://api.example.org /price' },
        \\    { url: 'https://api.example.org\t/price' }])
        \\  out.push(await tools.net.fetch(input).then(() => 'fetched', (e) => e.message))
        \\text(out.join(','))
    ;
    const denied = "Denied,Denied,Denied,Denied,Denied,Denied,Denied,Denied,Denied";
    try host.expectRun(box.js, direct, denied);
    // A narrower view loses the host or the whole tool. Neither reaches the transport.
    const offline = try box.scope(.{ .permissions = .{ .net = &.{} } });
    const price = "text(await tools.net.fetch({ url: 'https://api.example.org/price' }).catch((e) => e.message))";
    try host.expectRun(offline.js, price, "Denied");
    const plain = try box.scope(.{ .tools = &.{"js"} });
    try expectEqual(0, plain.capabilities.tools.len);
    try expectExecError(error.Denied, plain.js.exec(price, .{}));
    try expectEqual(0, site.sent.items.len);
    try expectError(error.Denied, box.invoke(.{ .name = "net.fetch", .input = "{}" }));
    if (!config.node) return;
    const guest = "text(await (await fetch('https://api.example.org/hop')).text())";
    try host.expectRun(box.js, guest, "21");
}

test "network: git pushes only to a repository on the volume, never through the transport" {
    var site: Site = .{};
    defer site.sent.deinit(gpa);
    var box = try Runtime.create(gpa, io, .{
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{ sdk.fs(.{}), sdk.sh(), sdk.network(.{ .context = &site, .send = Site.send }) },
    });
    defer box.deinit();
    // The expected text is git 2.55.0's without its remote helpers or ssh. A missing path
    // inside the repository names no remote, where a walk up to the repository pushed to it.
    try expectScript(box.sh,
        \\export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@b GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@b
        \\git init -q -b main r && cd r && echo a > f && git add f && git commit -qm a
        \\git remote add origin https://api.example.org/r.git
        \\git push origin main; echo $?
        \\git push git@api.example.org:r.git main; echo $?
        \\git push missing main; echo $?
    , 0, "128\n128\n128\n",
        \\git: 'remote-https' is not a git command. See 'git --help'.
        \\fatal: remote helper 'https' aborted session
        \\error: cannot run ssh: No such file or directory
        \\fatal: unable to fork
        \\fatal: 'missing' does not appear to be a git repository
        \\fatal: Could not read from remote repository.
        \\
        \\Please make sure you have the correct access rights
        \\and the repository exists.
        \\
    );
    try expectEqual(0, site.sent.items.len);
}

test "network: saves each hop of a named run and never resends a lost reply" {
    var site: Site = .{};
    defer site.sent.deinit(gpa);
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    const options: Runtime.Create = .{
        .store = &store,
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{sdk.network(.{ .context = &site, .send = Site.send })},
    };
    const source =
        \\const out = []
        \\for (const path of ['/hop', '/lost'])
        \\  out.push(await tools.net.fetch({ url: 'https://api.example.org' + path })
        \\    .then((r) => r.body, (e) => e.message))
        \\text(out.join(','))
    ;
    const hop = "https://api.example.org/hop\nhttps://api.example.org/price\n";
    const all = hop ++ "https://api.example.org/lost\n";
    var first = try Runtime.create(gpa, io, options);
    try host.expectRun(first.js, source, "21,Tool failed");
    var named = try first.js.exec(source, .{ .id = "job-1" });
    defer named.deinit();
    try expectEqualStrings("21,Tool failed", named.output[0].text);
    try expectEqualStrings(all ++ all, site.sent.items);
    // A rerun replays both saved hops and refuses the one whose reply was lost.
    var again = try first.js.exec(source, .{ .id = "job-1" });
    defer again.deinit();
    try expectEqualStrings("21,Uncertain", again.output[0].text);
    // The receipts live in the head, so a new owner after takeover reads the same ones.
    var second = try Runtime.restore(gpa, io, options);
    defer second.deinit();
    // The takeover fences the first owner's receipts with its files: neither commits again.
    const price = "text(await tools.net.fetch({ url: 'https://api.example.org/price' }).catch((e) => e.message))";
    var fenced = try first.js.exec(price, .{ .id = "job-2" });
    defer fenced.deinit();
    try expectEqualStrings("OwnershipLost", fenced.output[0].text);
    try expectError(error.OwnershipLost, first.fs.writeFile(.{ .path = "n", .data = "1" }));
    first.deinit();
    var restored = try second.js.exec(source, .{ .id = "job-1" });
    defer restored.deinit();
    try expectEqualStrings("21,Uncertain", restored.output[0].text);
    try expectEqualStrings(all ++ all, site.sent.items);
    var other = try second.js.exec(price, .{ .id = "job-1" });
    defer other.deinit();
    try expectEqualStrings("Conflict", other.output[0].text);
    try expectEqualStrings(all ++ all, site.sent.items);
    try expectExecError(error.Unsupported, second.js.exec(price, .{ .id = "a\nb" }));
    var volatile_box = try Runtime.create(gpa, io, .{ .tools = options.tools });
    defer volatile_box.deinit();
    // Without a store the name only starts operation IDs, so the run sends again.
    var unstored = try volatile_box.js.exec(price, .{ .id = "job-1" });
    defer unstored.deinit();
    try expect(!std.mem.eql(u8, unstored.output[0].text, "Conflict"));
    try expectError(error.Unsupported, volatile_box.net.uncertain(gpa));
}

// The effect ID is the hex SHA-256 of the run name, the fetch call and the hop, one per line.
fn effectId(text: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "network: a new owner settles a lost reply only from evidence, never by resending" {
    var site: Site = .{};
    defer site.sent.deinit(gpa);
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const options: Runtime.Create = .{
        .store = &store,
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{sdk.network(.{ .context = &site, .send = Site.send })},
    };
    const source = "text(await tools.net.fetch({ url: 'https://api.example.org/lost' })" ++
        ".then((r) => r.body, (e) => e.message))";
    var first = try Runtime.create(gpa, io, options);
    try host.expectRun(first.js, source, "Tool failed");
    var lost = try first.js.exec(source, .{ .id = "job-1" });
    defer lost.deinit();
    try expectEqualStrings("Tool failed", lost.output[0].text);
    // The live owner may still finish its own claim, so it neither lists nor settles it.
    const job1 = effectId("job-1\n0\n0");
    try expectEqual(0, (try first.net.uncertain(arena.allocator())).len);
    try expectError(error.Denied, first.net.reconcile(&job1, null));
    first.deinit();

    var second = try Runtime.restore(gpa, io, options);
    const listed = try second.net.uncertain(arena.allocator());
    try expectEqual(1, listed.len);
    try expectEqualStrings(&job1, listed[0].id);
    try expectEqualStrings("job-1", listed[0].run.?);
    try expectEqual(0, listed[0].sequence.?);
    try expectEqual(0, listed[0].hop.?);
    try expectEqualStrings("https://api.example.org/lost", listed[0].url.?);
    try expectEqual(1, listed[0].generation);
    try expectError(error.NotFound, second.net.reconcile(&effectId("job-1\n1\n0"), null));
    try expectError(error.Unsupported, second.net.reconcile("job-1", null));
    // The provider's own record of the reply settles the hop, so a rerun reads it.
    try second.net.reconcile(&job1, .{ .status = 200, .body = "34" });
    try expectError(error.AlreadyExists, second.net.reconcile(&job1, null));
    try host.expectRun(second.js, source, "Tool failed");
    var settled = try second.js.exec(source, .{ .id = "job-1" });
    defer settled.deinit();
    try expectEqualStrings("34", settled.output[0].text);
    var job3 = try second.js.exec(source, .{ .id = "job-3" });
    defer job3.deinit();
    second.deinit();

    // Evidence that a request never left releases it, and only then may a run send it again.
    var third = try Runtime.restore(gpa, io, options);
    defer third.deinit();
    const left = try third.net.uncertain(arena.allocator());
    try expectEqual(1, left.len);
    try expectEqual(2, left[0].generation);
    try third.net.reconcile(&effectId("job-3\n0\n0"), null);
    try expectEqual(0, (try third.net.uncertain(arena.allocator())).len);
    var again = try third.js.exec(source, .{ .id = "job-3" });
    defer again.deinit();
    try expectEqualStrings("Tool failed", again.output[0].text);
    const one = "https://api.example.org/lost\n";
    try expectEqualStrings(one ++ one ++ one ++ one ++ one, site.sent.items);
}

const Quote = struct {
    symbol: []const u8,
    units: u32,

    fn run(_: ?*anyopaque, _: std.Io, _: sdk.Invocation, input: Quote) std.Io.Cancelable!sdk.Answer {
        std.debug.assert(input.symbol.len != 0);
        return .{ .value = if (input.units == 2) "42" else "0" };
    }
};

fn expectScript(view: Runtime.Shell, source: []const u8, code: u8, stdout: []const u8, stderr: []const u8) !void {
    var result = try view.exec(source);
    defer result.deinit();
    try expectEqualStrings(stdout, result.stdout);
    try expectEqualStrings(stderr, result.stderr);
    try expectEqual(code, result.exit_code);
}

test "sh: runs pipelines and redirections on the private files" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh() },
        .files = &.{.{ .path = "/work/names", .data = "Zoe\nAda\n" }},
    });
    defer box.deinit();
    try expectEqual(2, box.capabilities.languages.len);
    try expectEqualStrings("sh", box.capabilities.languages[1]);
    // The file holds the sorted names after exit zero, and the pipe drains before EOF.
    try expectScript(box.sh, "sort names > sorted", 0, "", "");
    var buf: [16]u8 = undefined;
    try expectEqualStrings("Ada\nZoe\n", try box.fs.readFile(.{ .path = "sorted", .buffer = &buf }));
    try expectScript(box.sh, "printf 'b\\na\\nb\\n' | sort -u | wc -l", 0, "2\n", "");
    // GNU expr exits 2 on division by zero. The list continues after a failed command.
    try expectScript(box.sh, "printf x; expr 1 / 0; exit 7; printf y", 7, "x", "expr: division by zero\n");
    try expectScript(box.sh, "printf a | grep b || echo none", 0, "none\n", "");
    // A JavaScript write is visible to the next script, and an append sends only its suffix.
    try host.expectRun(box.js, "await tools.fs.writeFile('log', 'A'); text('ok')", "ok");
    try expectScript(box.sh, "printf B >> log; cat log", 0, "AB", "");
}

test "sh: inspect reports each command and its verdicts without running any" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // `./ls` names a utility only in /bin, and the write grant ends at /work.
    var inspection = try box.sh.inspect(
        \\cd /bin && ./ls -a
        \\grep --bogus x /work/a.txt > /etc/out
        \\deploy
    , .{});
    defer inspection.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try inspection.report.write(&out.writer);
    try expectEqualStrings("{\"complete\":true,\"runnable\":false,\"syntax\":null,\"commands\":[" ++
        "{\"line\":1,\"name\":\"cd\",\"argv\":[\"cd\",\"/bin\"],\"kind\":\"builtin\"," ++
        "\"reason\":null,\"options\":null,\"paths\":[],\"urls\":[]}," ++
        "{\"line\":1,\"name\":\"./ls\",\"argv\":[\"./ls\",\"-a\"],\"kind\":\"utility\"," ++
        "\"reason\":null,\"options\":true,\"paths\":[],\"urls\":[]}," ++
        "{\"line\":2,\"name\":\"grep\",\"argv\":[\"grep\",\"--bogus\",\"x\",\"/work/a.txt\"]," ++
        "\"kind\":\"utility\",\"reason\":null,\"options\":false," ++
        "\"paths\":[{\"path\":\"/etc/out\",\"access\":\"write\",\"allowed\":false}],\"urls\":[]}," ++
        "{\"line\":3,\"name\":\"deploy\",\"argv\":[\"deploy\"],\"kind\":\"unknown\"," ++
        "\"reason\":null,\"options\":null,\"paths\":[],\"urls\":[]}]}", out.written());
    // Inspection runs nothing, so the redirection creates no file. A view without `sh`
    // refuses it.
    var again = try box.sh.inspect("echo x > /work/out", .{});
    again.deinit();
    var buf: [4]u8 = undefined;
    try expectError(error.NotFound, box.fs.readFile(.{ .path = "/work/out", .buffer = &buf }));
    const files = try box.scope(.{ .tools = &.{"fs"} });
    try expectError(error.Denied, files.sh.inspect("true", .{}));
}

test "sh: inspect reports python -c as spawn and exec run it" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh(), sdk.python() } });
    defer box.deinit();
    // A Python write may create `./python3`, so the host's command comes first.
    const source = "python3 -V || python3 -c 'print(6 * 7)'";
    // Spawn sends `python3 -V`, an option the runtime does not take, to the host, and runs
    // `python3 -c` in the runtime.
    var spawned = try box.sh.inspect(source, .{});
    defer spawned.deinit();
    try expectEqual(.unknown, spawned.report.commands[0].kind);
    try expectEqual(.utility, spawned.report.commands[1].kind);
    var cell = try box.sh.spawn(source, .{});
    defer cell.deinit();
    const wait = (try cell.next()).?;
    try expectEqual(1, wait.pending.len);
    try expect(std.mem.containsAtLeast(u8, wait.pending[0].input, 1, "[\"python3\",\"-V\"]"));
    try expectEqualStrings("sh.command", wait.pending[0].tool);
    try cell.resolve(.{ .id = wait.pending[0].id, .value = "{\"status\":1}" });
    try expect(try cell.next() == null);
    var result = try cell.result(null);
    defer result.deinit();
    try expectEqualStrings("{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"42\\n\"}", result.value.?);
    // Exec runs `python3 -c` too, and its host answers no command, so `python3 -V` is missing.
    var executed = try box.sh.inspect(source, .{ .exec = true });
    defer executed.deinit();
    try expectEqual(.unknown, executed.report.commands[0].kind);
    try expectEqual(.utility, executed.report.commands[1].kind);
    try expectScript(box.sh, source, 0, "42\n", "sh: line 1: python3: command not found\n");
}

test "sh: inspect reports a listed command as spawn sends it to the host" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{}), sdk.sh(), sdk.python(), sdk.network(.{ .send = Refuses.send }) },
        .permissions = .{ .net = &.{"api.example.org"} },
    });
    defer box.deinit();
    const names: []const []const u8 = &.{ "grep", "python3", "curl", "wc", "echo" };
    // The script's own `wc` and its builtins stay in the runtime though listed.
    // No command writes to /, so none can put a file before a utility there.
    const source = "cd /; wc() { :; }; wc; echo a; grep x; curl https://api.example.org/; python3 -c 1";
    var plain = try box.sh.inspect(source, .{});
    defer plain.deinit();
    var listed = try box.sh.inspect(source, .{ .host_commands = names });
    defer listed.deinit();
    const Kind = @TypeOf(listed.report.commands[0].kind);
    const before = [_]Kind{ .builtin, .builtin, .function, .builtin, .utility, .utility, .utility };
    const after = [_]Kind{ .builtin, .builtin, .function, .builtin, .unknown, .unknown, .unknown };
    try expectEqual(before.len, plain.report.commands.len);
    try expectEqual(after.len, listed.report.commands.len);
    for (before, plain.report.commands) |want, c| try expectEqual(want, c.kind);
    for (after, listed.report.commands) |want, c| try expectEqual(want, c.kind);
    // The run waits on the same three commands.
    var cell = try box.sh.spawn(source, .{ .host_commands = names });
    defer cell.deinit();
    for ([_][]const u8{ "[\"grep\"", "[\"curl\"", "[\"python3\"" }) |argv| {
        const call = (try cell.next()).?.pending[0];
        try expectEqualStrings("sh.command", call.tool);
        try expect(std.mem.containsAtLeast(u8, call.input, 1, argv));
        try cell.resolve(.{ .id = call.id, .value = "{\"status\":0}" });
    }
    try expect(try cell.next() == null);
    // `exec` leaves nothing to the host, and both sides of the bound match `spawn`.
    try expectError(error.Unsupported, box.sh.inspect("grep x", .{ .exec = true, .host_commands = names }));
    const many: [65][]const u8 = @splat("grep");
    var full = try box.sh.inspect("true", .{ .host_commands = many[0..64] });
    full.deinit();
    try expectError(error.Unsupported, box.sh.inspect("true", .{ .host_commands = &many }));
}

test "sh: keeps the per-command variables through a grown variable table" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // One `eval` fills the table, so `export` of a name it holds grows it and moves every entry.
    const source = "x=1; for i in $(seq 1 60); do eval \"v$i=1\"; export x; echo; done | wc -l";
    try expectScript(box.sh, source, 0, "60\n", "");
}

test "sh: reports failed commands as bash does" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{}), sdk.sh() },
        .files = &.{
            .{ .path = "/work/log", .data = "" },
            .{ .path = "/work/secret/key", .data = "k" },
        },
    });
    defer box.deinit();
    // No host PATH: an unknown command exits 127 after the append ran, as `bash -c` does.
    try expectScript(box.sh, "printf A >> log; cargo build", 127, "", "sh: line 1: cargo: command not found\n");
    try expectScript(box.sh, "printf 'A", 2, "", "sh: -c: line 1: unexpected EOF while looking for matching `''\n");
    // A narrower view loses the secret, so the read fails and the list goes on.
    const narrow = try box.scope(.{ .permissions = .{ .read = &.{"/work/log"}, .write = &.{"/work"} } });
    try expectScript(narrow.sh, "cat secret/key; printf B >> log", 0, "", "cat: secret/key: Permission denied\n");
    var buf: [4]u8 = undefined;
    try expectEqualStrings("AB", try box.fs.readFile(.{ .path = "log", .buffer = &buf }));
    try expectScript(narrow.sh, "cat log", 0, "AB", "");
    // Without fs a script keeps its utilities but names no file. Without sh it cannot run.
    const streams = try box.scope(.{ .tools = &.{"sh"} });
    try expectScript(streams.sh, "echo hi | tr a-z A-Z", 0, "HI\n", "");
    try expectScript(streams.sh, "cat log", 1, "", "cat: log: Permission denied\n");
    const files = try box.scope(.{ .tools = &.{"fs"} });
    try expectEqual(0, files.capabilities.languages.len);
    try expectError(error.Denied, files.sh.exec("echo hi"));
    // The shell grant exposes the manual action but no JavaScript interpreter.
    const text = try streams.declarations(gpa);
    defer gpa.free(text);
    try expect(std.mem.find(u8, text, "  sh: {") != null);
    try expect(std.mem.find(u8, text, "  js: {") == null);
}

test "sh: every command, subshell and nested run sees the view's variables and directory" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python() },
        .files = &.{.{ .path = "/work/app/src/main.c", .data = "int main;\n" }},
        .cwd = "/work/app",
        .env = &.{ .{ .name = "STAGE", .value = "prod" }, .{ .name = "TOKEN", .value = "t0" } },
    });
    defer box.deinit();
    // A subshell, a nested shell and `env` inherit both exported variables, and a `cd`
    // reaches the subshell and the nested shell after it.
    try expectScript(box.sh,
        \\echo "$STAGE $TOKEN"; (echo "sub $STAGE"); sh -c 'echo "nested $TOKEN"'
        \\env | grep -c -e STAGE= -e TOKEN=; cd src; (pwd); sh -c pwd
    , 0, "prod t0\nsub prod\nnested t0\n2\n/work/app/src\n/work/app/src\n", "");
    try expectPython(box.py, "import os\nprint(os.environ['STAGE'], os.getcwd())", 0, "prod /work/app\n", "");
    // A scope that keeps one variable exports only that one to scripts, Python and nested runs.
    const narrow = try box.scope(.{ .permissions = .{ .env = &.{"STAGE"} } });
    try expectScript(narrow.sh, "echo \"$STAGE:${TOKEN-unset}\"", 0, "prod:unset\n", "");
    try expectPython(narrow.py, "import os\nprint(os.environ.get('TOKEN'))", 0, "None\n", "");
    try host.expectRun(narrow.js,
        \\const r = await tools.sh.exec('echo "$STAGE:${TOKEN-unset}"')
        \\text(r.stdout)
    , "prod:unset\n");
    // A command the host answers receives the exported variables with its request.
    var cell = try box.sh.spawn("deploy", .{});
    defer cell.deinit();
    const wait = (try cell.next()).?;
    try expect(std.mem.find(u8, wait.pending[0].input, "\"STAGE\":\"prod\"") != null);
    try expect(std.mem.find(u8, wait.pending[0].input, "\"TOKEN\":\"t0\"") != null);
}

test "sh: every redirection checks the view's write grant when it opens" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{}), sdk.sh() },
        .files = &.{
            .{ .path = "/work/app/out", .data = "" },
            .{ .path = "/work/etc/hosts", .data = "kept\n" },
        },
    });
    defer box.deinit();
    const view = try box.scope(.{ .permissions = .{
        .read = &.{ "/work/app", "/work/etc" },
        .write = &.{"/work/app"},
    }, .cwd = "/work/app" });
    // A link inside the write grant names a file outside it, so each open through the
    // link, a descriptor, a duplicate or a substitution fails, and the file keeps its bytes.
    const denied = "sh: line {d}: {s}: Permission denied\n";
    var want: [512]u8 = undefined;
    const stderr = try std.fmt.bufPrint(&want, denied ++ denied ++ denied ++ denied ++ denied ++
        "sh: line 8: 3: Bad file descriptor\n" ++ "tee: /work/etc/hosts: Permission denied\n", .{
        2, "link", 3, "link", 4, "/work/etc/hosts", 7, "/work/etc/hosts", 8, "/work/etc/hosts",
    });
    try expectScript(view.sh,
        \\ln -s /work/etc/hosts link
        \\echo pwn > link
        \\echo pwn >> link
        \\cat > /work/etc/hosts <<EOF
        \\pwn
        \\EOF
        \\cat <<< pwn > /work/etc/hosts
        \\echo pwn > >(cat 2>/dev/null >/work/etc/hosts); exec 3>/work/etc/hosts; echo pwn >&3
        \\exec 4>out 5>&4; echo kept >&5; echo pwn | tee /work/etc/hosts >/dev/null; cat out
    , 0, "kept\n", stderr);
    var buf: [8]u8 = undefined;
    try expectEqualStrings("kept\n", try box.fs.readFile(.{ .path = "/work/etc/hosts", .buffer = &buf }));
}

test "sh: a write past the volume's file cap fails with EFBIG and the script goes on" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    const data = try gpa.alloc(u8, 9 << 20);
    defer gpa.free(data);
    @memset(data, 'a');
    _ = try box.fs.writeFile(.{ .path = "nine", .data = data });
    // Two copies pass the 16 MiB cap, so the second write fails and the file keeps the first.
    try expectScript(box.sh, "cat nine nine > big; echo $?; wc -c < big; echo end >> big; echo $?", 0, "1\n9437184\n0\n", "cat: write error: File too large\n");
}

test "sh: a pipe holds an eighth of the view's memory and a run past it fails at the bound" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh() },
    });
    defer box.deinit();
    // 16 MiB of memory bounds each pipe at 2 MiB, so 2 MiB passes and one byte more cannot.
    const view = try box.scope(.{ .limits = .{ .memory_bytes = 16 << 20 } });
    const cap = 2 << 20;
    const data = try gpa.alloc(u8, 9 << 20);
    defer gpa.free(data);
    @memset(data, 'a');
    _ = try box.fs.writeFile(.{ .path = "at", .data = data[0..cap] });
    _ = try box.fs.writeFile(.{ .path = "over", .data = data[0 .. cap + 1] });
    // `tail` leaves its last N bytes unread in its pipe, so a window of the whole stream fits
    // the pipe at 2 MiB and fails one byte past it.
    try expectScript(view.sh, "cat at | tail -c 2097152 | wc -c", 0, "2097152\n", "");
    try expectError(error.Limit, view.sh.exec("cat over | tail -c 2097153 | wc -c"));
    // A smaller window streams a run past the bound, from either end. The pipe also holds
    // up to a block that `tail` read and the pipe has not dropped, so a whole window fails.
    try expectScript(view.sh, "seq 1 2000000 | tail -c 1048576 | wc -c", 0, "1048576\n", "");
    try expectError(error.Limit, view.sh.exec("seq 1 2000000 | tail -c 2097152 | wc -c"));
    try expectScript(view.sh, "yes | head -c 9000000 | tail -c 4", 0, "y\ny\n", "");
    try expectScript(view.sh, "seq 1 3000000 | grep -n 7 | tail -n 1", 0, "2999997:2999997\n", "");
    try expectScript(view.sh, "seq 1 1000000 | tail -n +999999", 0, "999999\n1000000\n", "");
    // A reader that needs only a prefix ends the writer, as SIGPIPE ends it in bash.
    try expectScript(view.sh, "yes | head -c 2097152 | wc -c", 0, "2097152\n", "");
    // A reader that leaves bytes, and `cat` that SIGPIPE ends before `head`, need no more.
    try expectScript(view.sh, "yes | cat | head -n 2; echo first | cat - over | { read -r x; echo $x; }", 0, "y\ny\nfirst\n", "");
    // At 64 MiB a pipe holds 8 MiB. `sort` reads all it receives before it writes, so
    // the prefix that SIGPIPE leaves it cannot stand in for its output.
    _ = try box.fs.writeFile(.{ .path = "nine", .data = data });
    try expectError(error.Limit, box.sh.exec("cat nine nine | sort | head -c 1"));
    // A stage that runs as a process has 2 MiB of scratch, and meeting it ends the run, as
    // the main shell's bound does, instead of dropping the stage's output.
    try expectScript(box.sh, "{ x=$(printf %300000s); echo ${#x}; } | cat", 0, "300000\n", "");
    try expectError(error.Limit, box.sh.exec("{ x=$(printf %3000000s); echo ${#x}; } | cat; echo after"));
    // A spawned script and a guest's nested script meet the same bound, and the guest reads
    // it by name as it reads a denial.
    try expectError(error.Limit, box.sh.spawn("cat nine | sort | wc -c", .{}));
    try host.expectRun(box.js,
        \\text(await tools.sh.exec('cat nine | sort | wc -c').then(() => 'ran', e => e.message))
    , "Limit");
}

test "sh: a loop parks on a full pipe while its reader takes each line" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // At 16 MiB a pipe holds 2 MiB, and the loop writes 4 MiB of 1 KiB lines.
    const view = try box.scope(.{ .limits = .{ .memory_bytes = 16 << 20 } });
    try expectScript(view.sh,
        \\l=$(printf %01023d 0)
        \\for ((i=0;i<4096;i++)); do echo $l; done | { while read -r x; do n=$((n+1)); done; echo $n; }
    , 0, "4096\n", "");
    // `sort` reads only at the end, so the loop goes on to the pipe's bound and no further.
    try expectScript(view.sh,
        \\l=$(printf %01023d 0); for ((i=0;i<2048;i++)); do echo $l; done | sort | wc -l
    , 0, "2048\n", "");
    try expectError(error.Limit, view.sh.exec(
        \\l=$(printf %01023d 0); for ((i=0;i<2049;i++)); do echo $l; done | sort | wc -l
    ));
    // Until a stage parks, it runs before the next one, as when stages ran one after another.
    try expectScript(view.sh, "{ echo a >&2; } | { echo b >&2; }", 0, "", "a\nb\n");
    // A loop that never ends stops at the write after its reader leaves, as SIGPIPE ends it.
    try expectScript(view.sh,
        \\while :; do echo y; done | { read a; read b; echo $a$b; }; echo ${PIPESTATUS[@]}
    , 0, "yy\n141 0\n", "");
}

test "sh: seq, yes and cat park mid-stream on a full pipe" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // At 16 MiB a pipe holds 2 MiB. Each writer sends 2,100 lines of 1,001 bytes, and the
    // reader checks that every number follows the one before, so a resume that repeats or
    // skips output fails.
    const view = try box.scope(.{ .limits = .{ .memory_bytes = 16 << 20 } });
    const check = "{ while read -r x; do [ $((10#$x)) = $((p+1)) ] || echo gap; p=$((10#$x));" ++
        " done; echo $p; }";
    try expectScript(view.sh, "seq -f %01000g 1 2100 | " ++ check, 0, "2100\n", "");
    try expectScript(view.sh, "seq -f %01000g 1 2100 | cat | " ++ check, 0, "2100\n", "");
    try expectScript(view.sh, "seq -f %01000g 1 2100 > big; cat big | " ++ check, 0, "2100\n", "");
    // `sort` reads only at the end, so `seq` goes on to the pipe's bound of 2,097,152 bytes.
    try expectScript(view.sh, "seq -f %01023g 1 2048 | sort | wc -l", 0, "2048\n", "");
    try expectError(error.Limit, view.sh.exec("seq -f %01023g 1 2049 | sort | wc -l"));
    try expectScript(view.sh,
        \\yes | { read a; read b; echo $a$b; }; echo ${PIPESTATUS[@]}
    , 0, "yy\n141 0\n", "");
    try expectScript(view.sh, "seq 3 | cat; echo ${PIPESTATUS[@]}", 0, "1\n2\n3\n0 0\n", "");
}

test "sh: wc, head and grep read a pipe as it fills" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // At 16 MiB a pipe holds 2 MiB, and each stream below is larger. `cat` reads a file in
    // 262,144-byte chunks, which split the 6-byte lines `ab cd` mid-word.
    const view = try box.scope(.{ .limits = .{ .memory_bytes = 16 << 20 } });
    try expectScript(view.sh, "seq -f %01023g 1 4096 | wc -l", 0, "4096\n", "");
    try expectScript(view.sh, "yes 'ab cd' | head -n 500000 > words; cat words | wc -w", 0, "1000000\n", "");
    try expectScript(view.sh, "seq 1 1000000 | head -n 700000 | wc -l", 0, "700000\n", "");
    try expectScript(view.sh, "yes | head -c 3000000 | wc -c", 0, "3000000\n", "");
    // Of 1 to 999,999, 9^6 - 1 = 531,440 hold no 7, so 468,559 do.
    try expectScript(view.sh, "seq 1 1000000 | grep -c 7", 0, "468559\n", "");
    try expectScript(view.sh, "seq 1 1000000 | grep 7 | wc -l", 0, "468559\n", "");
    try expectScript(view.sh, "seq 1 1000000 | head -n 700000 | grep -n 699999", 0, "699999:699999\n", "");
    try expectScript(view.sh, "seq 1 1000000 | grep -m 2 99; echo ${PIPESTATUS[@]}", 0, "99\n199\n141 0\n", "");
    try expectScript(view.sh, "seq 1 1000000 | grep -q 999999; echo $?", 0, "0\n", "");
}

fn expectPython(view: Runtime.Python, source: []const u8, code: u8, stdout: []const u8, stderr: []const u8) !void {
    var result = try view.exec(source, .{});
    defer result.deinit();
    try expectEqualStrings(stdout, result.stdout);
    try expectEqualStrings(stderr, result.stderr);
    try expectEqual(code, result.exit_code);
}

test "py: a nested interpreter spends its parent's fuel and memory" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .fuel = 5_000_000, .memory_bytes = 32 << 20 } });
    // Each start pays for the realm image it copies, so the loop ends on the parent's fuel.
    try expectError(error.Limit, view.py.exec(
        \\import gc, sys
        \\_native = gc._native
        \\for i in range(1000):
        \\    _native.run_python([sys.executable, '-c', 'pass'], '/work', [], b'', False, [])
    , .{}));
    // The child's heap is the part of its parent's above the parent's live cells.
    try expectPython(view.py,
        \\import gc, sys
        \\_native = gc._native
        \\keep = bytes(16 << 20)
        \\child = 'x = bytes(20 << 20)'
        \\r = _native.run_python([sys.executable, '-c', child], '/work', [], b'', False, [])
        \\print(r[0], r[2].splitlines()[-1].decode())
    , 0, "1 MemoryError\n", "");
}

// A shell loop of 40,000 rounds and a Python loop of 110,000. Each needs more than 400,000
// fuel and fits in 1,000,000, as the first checks of the test below show.
const sh_rounds = "i=0; while [ $i -lt 40000 ]; do i=$((i+1)); done";
const py_rounds = "for i in range(110000): pass";

test "nested: a cell's shell and Python runs share its fuel" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python() },
    });
    defer box.deinit();
    const small = try box.scope(.{ .limits = .{ .fuel = 400_000 } });
    const large = try box.scope(.{ .limits = .{ .fuel = 1_000_000 } });
    try expectError(error.Limit, small.sh.exec(sh_rounds));
    try expectError(error.Limit, small.py.exec(py_rounds, .{}));
    try expectScript(large.sh, sh_rounds, 0, "", "");
    try expectPython(large.py, py_rounds, 0, "", "");
    // A cell granted 2,000,000 fuel pays for every round its scripts run, so at most five of
    // its sixteen loops end, siblings started together included. With a budget per script,
    // all sixteen would. The first borrows half the cell's fuel, which suffices.
    const view = try box.scope(.{ .limits = .{ .fuel = 2_000_000 } });
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    const source = "const sh = '" ++ sh_rounds ++ "', py = '" ++ py_rounds ++ "'\n" ++
        \\const done = () => text('.')
        \\for (let i = 0; i < 4; i++) {
        \\  await tools.sh.exec(sh).then(done, () => {})
        \\  await tools.py.exec(py).then(done, () => {})
        \\}
        \\const all = Array.from({ length: 4 }, (_, i) => tools[i % 2 ? 'py' : 'sh'].exec(i % 2 ? py : sh))
        \\for (const r of await Promise.allSettled(all)) if (r.status === 'fulfilled') done()
    ;
    const ended: usize = if (view.js.exec(source, .{ .diagnostics = &diag })) |result| blk: {
        var run = result;
        defer run.deinit();
        break :blk run.output.len;
    } else |err| blk: {
        try expectEqual(error.Limited, err);
        try expectEqual(sdk.Limit.fuel, diag.limit.?);
        break :blk diag.output.len;
    };
    try expect(ended >= 1);
    try expect(ended <= 5);
}

test "nested: a script past its bound rejects with Limit and its cell continues" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python() },
    });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .fuel = 2_000_000 } });
    // The cell keeps the half of its fuel the scripts could not borrow, so it settles both.
    try host.expectRun(view.js,
        \\const why = e => e.message
        \\const a = await tools.sh.exec('while :; do :; done').catch(why)
        \\const b = await tools.py.exec('while True: pass').catch(why)
        \\text(a + '/' + b)
    , "Limit/Limit");
}

test "nested: shell and Python levels count toward the depth bound of 16" {
    var box = try Runtime.create(gpa, io, .{
        .limits = .{ .fuel = 10_000_000_000 },
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python() },
    });
    defer box.deinit();
    // The cell at `n` starts a copy of itself at `n - 1` and passes up its text or stop. The
    // cell at 0 runs the leaf script one level further down. A cell 16 levels down stops at
    // its first call, a script's as a child cell's, so neither runs at level 17.
    // Seventeen Node realms exceed the tree's 64 MiB, so only the default image runs it.
    if (config.node) return error.SkipZigTest;
    try host.expectRun(box.js, "const chain = " ++ chain ++ "\n" ++
        \\const level = async (n, leaf) => {
        \\  const r = await tools.js.exec(chain, { context: { chain, n: n - 1, leaf } })
        \\  return r.status === 'ok' ? r.output[0].text : r.status
        \\}
        \\text([await level(15, 'sh'), await level(16, 'sh'), await level(15, 'py'), await level(16, 'py'), await level(16, 'js'), await level(17, 'js')].join())
    , "sh,limited:operations,py,limited:operations,js,limited:operations");
}

// The source of each cell in a chain, as a JavaScript string literal. A cell 16 levels below
// the root holds about 152,000 of the root's 10,000,000,000 fuel, enough for its leaf.
const chain =
    \\`import * as cell from 'zembed:cell'
    \\const c = cell.context
    \\const why = e => e.message
    \\if (c.n > 0) {
    \\  const r = await tools.js.exec(c.chain, { context: { ...c, n: c.n - 1 } })
    \\  text(r.status === 'ok' ? r.output[0].text : r.status + ':' + r.limit)
    \\} else if (c.leaf === 'js') text('js')
    \\else if (c.leaf === 'sh') text(await tools.sh.exec('echo sh').then(r => r.stdout.trim(), why))
    \\else text(await tools.py.exec('print("py")').then(r => r.stdout.trim(), why))`
;

const Stopper = struct {
    gate: host.Gate = .{},
    outcome: [16]u8 = undefined,
    len: usize = 0,

    // Run an endless Python loop through the handler's view until revocation stops it.
    fn spin(ctx: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Stopper = @ptrCast(@alignCast(ctx.?));
        self.gate.started.set(io);
        const name = if (call.runtime.py.exec("while True: pass", .{})) |result| blk: {
            var ran = result;
            ran.deinit();
            break :blk "ran";
        } else |err| @errorName(err);
        @memcpy(self.outcome[0..name.len], name);
        self.len = name.len;
        return .{ .message = "stopped" };
    }
};

test "nested: revoking a view stops a script deep in its call tree" {
    var stopper: Stopper = .{};
    var owner = try Runtime.create(gpa, io, .{
        .limits = .{ .fuel = 10_000_000_000 },
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.python(), sdk.tool(.{
            .name = "job",
            .actions = &.{.{ .name = "spin", .run = Stopper.spin, .context = &stopper }},
        }) },
    });
    defer owner.deinit();
    const parent = try owner.scope(.{});
    const child = try parent.scope(.{});
    // The child cell starts a nested cell, whose handler runs Python on its view.
    var active = try io.concurrent(Runtime.Scoped.exec, .{
        child.js, "await tools.js.exec('await tools.job.spin()')", .{},
    });
    defer if (active.cancel(io)) |run| {
        var owned = run;
        owned.deinit();
    } else |_| {};
    try stopper.gate.entered(io);
    parent.revoke();
    try expectError(error.Canceled, active.await(io));
    try expectEqualStrings("Closed", stopper.outcome[0..stopper.len]);
}

test "nested: a script entered in its cell charges its reply to the call tree" {
    // Each round's call takes 98 bytes of input and its reply 524,326: 2^19 letters of stdout
    // in `{"exitCode":0,"stderr":"","stdout":"..."}`. The tree's 67,108,864 bytes of exchange
    // fit 127 rounds, and the 128th admits its input but rejects its reply with `Limit`. An
    // automatic run answers each script from the machine, and a manual cell runs it in the
    // cell, so both paths charge the same tree.
    var box = try Runtime.create(gpa, io, .{
        .limits = .{ .fuel = 10_000_000_000 },
        .tools = &.{ sdk.javascript(.{}), sdk.sh() },
    });
    defer box.deinit();
    const source =
        \\const letters = 's=a; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19; do s=$s$s; done; printf %s "$s"'
        \\let n = 0, why = 'ok'
        \\for (let i = 0; i < 160; i++) {
        \\  const r = await tools.sh.exec(letters).catch(e => e.message)
        \\  if (typeof r === 'string') { why = r; break }
        \\  n++
        \\}
        \\text(n + '/' + why)
    ;
    try host.expectRun(box.js, source, "127/Limit");
    var cell = try box.js.spawn(source, .{});
    defer cell.deinit();
    try expect(try cell.next() == null);
    var result = try cell.result(null);
    defer result.deinit();
    try expectEqualStrings("127/Limit", result.output[0].text);
}

test "nested: a shell's python -c spends the shell's fuel" {
    // One Python loop fits in the 1,000,000 fuel of a manual shell, but three cannot, since
    // each costs more than 400,000 and pays from the same budget.
    var view = try Runtime.create(gpa, io, .{
        .limits = .{ .fuel = 1_000_000 },
        .tools = &.{ sdk.fs(.{}), sdk.sh(), sdk.python() },
    });
    defer view.deinit();
    var once = try view.sh.spawn("python -c '" ++ py_rounds ++ "'; echo one", .{});
    defer once.deinit();
    try expect(try once.next() == null);
    try expect(std.mem.indexOf(u8, once.state().value.?, "one") != null);
    const three = "for n in 1 2 3; do python -c '" ++ py_rounds ++ "'; done; echo three";
    try expectError(error.Limit, view.sh.spawn(three, .{}));
}

test "py: runs on the files JavaScript and the shell see" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python() },
        .files = &.{.{ .path = "/work/names", .data = "Zoe\nAda\n" }},
    });
    defer box.deinit();
    try expectEqual(3, box.capabilities.languages.len);
    try expectEqualStrings("py", box.capabilities.languages[2]);
    // A relative path starts at /work, and the shell reads what Python wrote.
    try expectPython(box.py, "open('sorted', 'w').write(''.join(sorted(open('names'))))", 0, "", "");
    try expectScript(box.sh, "cat /work/sorted", 0, "Ada\nZoe\n", "");
    try host.expectRun(box.js, "await tools.fs.appendFile('sorted', 'Bo\\n'); text('ok')", "ok");
    try expectPython(box.py, "import os\nprint(os.listdir('.'), open('sorted').read().split())", 0, "['names', 'sorted'] ['Ada', 'Zoe', 'Bo']\n", "");
    // An uncaught exception prints its traceback and exits 1, as `python -c` does.
    try expectPython(box.py, "print('a')\n1/0", 1, "a\n",
        \\Traceback (most recent call last):
        \\  File "<string>", line 2, in <module>
        \\ZeroDivisionError: division by zero
        \\
    );
    try expectPython(box.py, "import sys\nsys.exit(3)", 3, "", "");
    var piped = try box.py.exec("import sys\nprint(sys.argv, sys.stdin.read().upper())", .{ .stdin = "hi", .argv = &.{"x"} });
    defer piped.deinit();
    try expectEqualStrings("['-c', 'x'] HI\n", piped.stdout);
    // Fifteen arguments follow `-c`, and a sixteenth refuses before the run starts.
    const many: [16][]const u8 = @splat("a");
    var full = try box.py.exec("import sys\nprint(len(sys.argv))", .{ .argv = many[0..15] });
    defer full.deinit();
    try expectEqualStrings("16\n", full.stdout);
    try expectError(error.Unsupported, box.py.exec("print(1)", .{ .argv = &many }));
    // A source that is not UTF-8 refuses to compile, as CPython's does, so no string ends
    // inside a code point (a fuzzed `strip` read past one).
    var bad = try box.py.exec("print('a\xe2'.strip())", .{});
    defer bad.deinit();
    try expectEqual(1, bad.exit_code);
    try expect(std.mem.endsWith(u8, bad.stderr, "SyntaxError: Non-UTF-8 code starting with '\\xe2' " ++
        "on line 1, but no encoding declared; see https://peps.python.org/pep-0263/ for details\n"));
    // The traceback shows the refused line with U+FFFD, as CPython's does.
    var lone = try box.py.exec("\x9d", .{});
    defer lone.deinit();
    try expectEqual(1, lone.exit_code);
    try expect(std.mem.startsWith(u8, lone.stderr, "  File \"<string>\", line 1\n    \u{FFFD}\n"));
}

test "py: checks file grants at each call" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{}), sdk.python() },
        .files = &.{
            .{ .path = "/work/log", .data = "" },
            .{ .path = "/work/secret/key", .data = "k" },
        },
    });
    defer box.deinit();
    // A narrower view loses the secret, so the read raises and the next write lands.
    const narrow = try box.scope(.{ .permissions = .{ .read = &.{"/work/log"}, .write = &.{"/work"} } });
    const probe =
        \\try:
        \\    open('secret/key')
        \\except PermissionError as e:
        \\    print(e)
        \\open('log', 'a').write('B')
    ;
    try expectPython(narrow.py, probe, 0, "[Errno 13] Permission denied: 'secret/key'\n", "");
    var buf: [4]u8 = undefined;
    try expectEqualStrings("B", try box.fs.readFile(.{ .path = "log", .buffer = &buf }));
    try expectPython(box.py, "print(open('secret/key').read())", 0, "k\n", "");
    try expectPython(box.py, "open('/etc/passwd')", 1, "",
        \\Traceback (most recent call last):
        \\  File "<string>", line 1, in <module>
        \\PermissionError: [Errno 13] Permission denied: '/etc/passwd'
        \\
    );
    // Without fs a source computes but names no file. Without py it cannot run.
    const compute = try box.scope(.{ .tools = &.{"py"} });
    try expectPython(compute.py, "print(sum(range(10)))", 0, "45\n", "");
    try expectPython(compute.py, "import os\nprint(os.path.exists('log'))", 0, "False\n", "");
    const files = try box.scope(.{ .tools = &.{"fs"} });
    try expectEqual(0, files.capabilities.languages.len);
    try expectError(error.Denied, files.py.exec("print(1)", .{}));
    // A view's fuel limit stops a loop that never ends.
    const short = try box.scope(.{ .limits = .{ .fuel = 1_000_000 } });
    try expectError(error.Limit, short.py.exec("while True: pass", .{}));
    // A call whose result outgrows the room after a collection retries with a larger heap,
    // and one larger than the whole heap raises MemoryError instead of retrying forever.
    try expectPython(compute.py, "print(len(('1,2,' * 100000).split(',')))", 0, "200001\n", "");
    // The interpreter's own program reads as an empty file, as `platform` expects, and
    // `/dev/null` discards writes, both through the standard library's `_io`.
    try expectPython(box.py,
        \\import sys
        \\print(open(sys.executable, 'rb').read())
        \\print(open('/dev/null', 'w').write('abc'), open('/dev/null').read() == '')
    , 0, "b''\n3 True\n", "");
    try expectPython(compute.py,
        \\try:
        \\    ('a,' * 10000000).split(',')
        \\except MemoryError:
        \\    print('MemoryError')
    , 0, "MemoryError\n", "");
    // Guests see `py.exec` in the declarations of a view that grants it.
    const text = try compute.declarations(gpa);
    defer gpa.free(text);
    try expect(std.mem.find(u8, text, "  py: {") != null);
    try expect(std.mem.find(u8, text, "  js: {") == null);
}

test "py: guests run Python with their own view" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.python() },
        .files = &.{.{ .path = "/work/prices.csv", .data = "apple,3\npear,5\n" }},
    });
    defer box.deinit();
    const source =
        \\const run = await tools.py.exec(
        \\  "print(sum(int(r.split(',')[1]) for r in open('prices.csv')))")
        \\text(JSON.stringify(run))
    ;
    try host.expectRun(box.js, source, "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"8\\n\"}");
    try host.expectRun(box.js, "const r = await tools.py.exec('print(input())', { stdin: 'hi' }); text(r.stdout)", "hi\n");
    // A view without py denies the call.
    const js_only = try box.scope(.{ .tools = &.{ "js", "fs" } });
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Denied, js_only.js.exec("await tools.py.exec('print(1)')", .{
        .diagnostics = &diag,
    }));
    try expectEqualStrings("py.exec", diag.tool.?);
}

test "sh: mkfifo reads its mode as GNU coreutils 9.7 does" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // Each mode and message is what GNU `mkfifo` made or printed for the same arguments.
    try expectScript(box.sh,
        \\mkfifo -m 600 a; mkfifo -m601 b; mkfifo --mode=640 c; mkfifo --mode 604 d
        \\mkfifo e -m 611; mkfifo -m 600 -m 644 f; mkfifo -m u=rw,g= g; mkfifo -- -m; mkfifo h i
        \\umask 077; mkfifo j; mkfifo -m go+r k; mkfifo -m +x l; mkfifo -m =r m
        \\stat -c '%n %a' *
        \\[ -p a ] && [ -p m ] && echo pipes
    , 0,
        \\-m 644
        \\a 600
        \\b 601
        \\c 640
        \\d 604
        \\e 611
        \\f 644
        \\g 606
        \\h 644
        \\i 644
        \\j 600
        \\k 666
        \\l 766
        \\m 400
        \\pipes
        \\
    , "");
    const help = "Try 'mkfifo --help' for more information.\n";
    const bits = "mkfifo: mode must specify only file permission bits\n";
    for ([_][2][]const u8{
        .{ "mkfifo -m 999 x", "mkfifo: invalid mode\n" },
        .{ "mkfifo -m 1600 x", bits },
        .{ "mkfifo -m o+t x", bits },
        .{ "mkfifo x -m", "mkfifo: option requires an argument -- 'm'\n" ++ help },
        .{ "mkfifo x --mode", "mkfifo: option '--mode' requires an argument\n" ++ help },
        .{ "mkfifo -q x", "mkfifo: invalid option -- 'q'\n" ++ help },
        .{ "mkfifo --bogus x", "mkfifo: unrecognized option '--bogus'\n" ++ help },
        .{ "mkfifo -m 600", "mkfifo: missing operand\n" ++ help },
    }) |case| try expectScript(box.sh, case[0], 1, "", case[1]);
    // An empty name once reached an assertion.
    const none = "sh: line 1: mkfifo: cannot create fifo '': No such file or directory\n";
    try expectScript(box.sh, "mkfifo ''", 1, "", none);
    try expectScript(box.sh, "[ -e x ] || echo none", 0, "none\n", "");
}

test "sh: guests run scripts as sh.exec does with their own view" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh() },
        .files = &.{.{ .path = "/work/log", .data = "A\n" }},
    });
    defer box.deinit();
    // An unknown command ends with bash's 127, since a fresh run yields nothing to a host.
    try host.expectRun(box.js,
        \\const r = await tools.sh.exec('echo B >> log; cat log; nosuch')
        \\text(JSON.stringify(r))
    , "{\"exitCode\":127,\"stderr\":\"sh: line 1: nosuch: command not found\\n\",\"stdout\":\"A\\nB\\n\"}");
    try host.expectRun(box.js, "try { await tools.sh.exec(1) } catch (e) { text(e.message) }", "Tool failed");
    // A view without sh denies the call.
    const js_only = try box.scope(.{ .tools = &.{ "js", "fs" } });
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Denied, js_only.js.exec("await tools.sh.exec('true')", .{
        .diagnostics = &diag,
    }));
    try expectEqualStrings("sh.exec", diag.tool.?);
}

test "py: a frame that Python refers to outlives its return" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A returning frame at the heap top gives its cell back. Each collection moves a dead
    // traceback off a frame that `own` or `caller` refers to, and the later calls reuse any
    // such frame cell given back on return.
    try expectPython(box.py,
        \\import gc
        \\def own_frame():
        \\    global own
        \\    try:
        \\        raise ValueError
        \\    except ValueError as x:
        \\        own = x.__traceback__.tb_frame
        \\    gc.collect()
        \\def caller_frame():
        \\    global caller
        \\    try:
        \\        raise ValueError
        \\    except ValueError as x:
        \\        caller = x.__traceback__.tb_frame.f_back
        \\def outer():
        \\    caller_frame()
        \\    gc.collect()
        \\def inc(n):
        \\    return n + 1
        \\own_frame()
        \\outer()
        \\print(sum([inc(i) for i in range(9)]), own.f_code.co_name, caller.f_code.co_name)
    , 0, "45 own_frame outer\n", "");
}

test "py: comprehensions run inline in their frame as CPython 3.12 runs them" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // PEP 709 restores the outer `i` after an exception, gives each lambda a fresh cell, hides
    // `k` and `__class__` from the class, shows only the comprehension's names to a class's
    // `locals()` and its own `x` to a function's. CPython 3.14.7 printed the expected output.
    try expectPython(box.py,
        \\i = 'outer'
        \\try:
        \\    [1 / (i - 1) for i in range(3)]
        \\except ZeroDivisionError:
        \\    print(i, [f() for f in [lambda: j for j in range(3)]], 'j' in globals())
        \\class K:
        \\    n = 3
        \\    sq = [k * k for k in range(n)]
        \\    seen = [sorted(locals()) for k in [1]]
        \\    try:
        \\        [__class__ for _ in [1]]
        \\    except NameError as e:
        \\        print(e)
        \\def h():
        \\    x, a = 'cell', 1
        \\    def get(): return x
        \\    r = [[lambda: a + b for b in range(2)] for x in 'ab']
        \\    a = 10
        \\    return [g() for g in r[0]], x, get(), [locals()['x'] for x in 'z']
        \\print(K.sq, K.seen, hasattr(K, 'k'), h())
    , 0,
        \\outer [2, 2, 2] False
        \\name '__class__' is not defined
        \\[0, 1, 4] [['k']] False ([11, 11], 'cell', 'cell', ['z'])
        \\
    , "");
}

test "py: a frame reports the line of a store while its setter runs" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The caller stands at `P().v = 1` on line 6, not at the next statement, as CPython
    // 3.14.7 printed.
    try expectPython(box.py,
        \\import sys
        \\class P:
        \\    v = property(lambda self: 0)
        \\    @v.setter
        \\    def v(self, x): print('line', sys._getframe(1).f_lineno)
        \\P().v = 1
        \\done = True
    , 0, "line 6\n", "");
}

test "py: set operators compare keys through their __eq__" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each operator finds an equal key through `K.__eq__`, as CPython 3.15 printed, including
    // one inside a tuple key.
    try expectPython(box.py,
        \\class K:
        \\    def __init__(s, v): s.v = v
        \\    def __eq__(s, o): return isinstance(o, K) and s.v == o.v
        \\    def __hash__(s): return hash(s.v)
        \\a = {K(1), K(2)}
        \\b = set(a)
        \\b |= {K(2)}
        \\print(len(a | {K(1)}), len(a & {K(1)}), len(a - {K(1)}), len(a ^ {K(1)}), len(b))
        \\print({K(1)} <= a, a == {K(2), K(1)}, a.isdisjoint({K(1)}), len({(K(1), 2)} | {(K(1), 2)}))
    , 0, "2 1 1 1 2\nTrue True False 1\n", "");
}

test "py: csv reads a quoted field across lines of a file opened with newline=''" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // The record keeps the field's \r\n and counts both of its lines, and strict mode refuses
    // a character after a closing quote, as CPython 3.15 printed.
    try expectPython(box.py,
        \\import csv
        \\open('t.csv', 'w', newline='').write('id,note\r\n1,"two\r\nlines, ""quoted"""\r\n2,\r\n')
        \\with open('t.csv', newline='') as f:
        \\    r = csv.reader(f)
        \\    for row in r:
        \\        print(r.line_num, row)
        \\try:
        \\    next(csv.reader(['"a"b'], strict=True))
        \\except csv.Error as e:
        \\    print(e)
    , 0, "1 ['id', 'note']\n3 ['1', 'two\\r\\nlines, \"quoted\"']\n4 ['2', '']\n" ++
        "',' expected after '\"'\n", "");
}

test "py: operators, hashes, properties and generators enter Python frames directly" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each dunder runs in its own frame with no prelude frame between. NotImplemented
    // resumes the protocol, a hash result converts as `slot_tp_hash` converts it, a property
    // getter and a generator resume run without `exec`, and a deleted global shadows its
    // builtin again when restored. CPython 3.14 printed each line.
    try expectPython(box.py,
        \\class V:
        \\    def __init__(s, v): s.v = v
        \\    def __add__(s, o): return NotImplemented if s.v < 0 else V(s.v + o.v)
        \\    def __iadd__(s, o): return NotImplemented if o.v == 9 else V(s.v - o.v)
        \\    def __radd__(s, o): return 'radd'
        \\    def __eq__(s, o): return NotImplemented if s.v == 7 else s.v == o.v
        \\    def __hash__(s): return {0: -1, 1: 2**64, 2: True}.get(s.v, s.v)
        \\    @property
        \\    def twice(s): return s.v * 2
        \\class W(V):
        \\    def __radd__(s, o): return 'W.radd'
        \\a = V(5); a += V(9); b = V(5); b += V(2)
        \\print((V(1) + V(2)).v, V(1) + W(2), a.v, b.v, V(7) == V(7), V(7) != V(7), V(3).twice)
        \\print([hash(V(i)) for i in range(4)], len({V(0), V(0), V(1), V(2), V(2)}))
        \\for r in (None, 1.5):
        \\    V.__hash__ = lambda s, r=r: r
        \\    try: hash(V(4))
        \\    except TypeError as e: print(e)
        \\try: V(-1) + V(1)
        \\except TypeError as e: print(e)
        \\def gen(n):
        \\    for i in range(n):
        \\        x = yield i
        \\        if x: yield -x
        \\def chain():
        \\    r = yield from gen(3)
        \\    return r
        \\g = chain()
        \\print(next(g), g.send(10), list(g), sum(x for x in gen(5) if x & 1))
        \\len = lambda x: 'own'
        \\for i in range(3):
        \\    t = len([1])
        \\    del len
        \\    print(t, len([1, 2]))
        \\    len = lambda x: 'own'
    , 0,
        \\3 W.radd 14 3 False True 6
        \\[-2, 8, 1, 3] 3
        \\__hash__ method should return an integer
        \\__hash__ method should return an integer
        \\unsupported operand type(s) for +: 'V' and 'V'
        \\0 -10 [1, 2] 4
        \\own 2
        \\own 2
        \\own 2
        \\
    , "");
}

test "py: cached sites, quick instructions and native sorts keep CPython's results" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // One attribute site reads three classes, a fused `super()` refuses a foreign receiver,
    // a dict probe defers to a key's Python `__eq__`, a builtin class call runs a Python
    // `__init__`, and a keyed sort of 40 items keeps equal keys in order. CPython 3.14
    // printed each line.
    try expectPython(box.py,
        \\class A:
        \\    def f(s): return 'A'
        \\class B(A):
        \\    def f(s): return 'B' + super().f()
        \\class C:
        \\    def __init__(s, v): s.v = v
        \\class D(C): pass
        \\class E:
        \\    __slots__ = ('v',)
        \\    def __init__(s, v): s.v = v
        \\class K(str):
        \\    def __eq__(s, o): return True
        \\    def __hash__(s): return hash('y')
        \\class N(Exception):
        \\    def __init__(s, a): super().__init__(a * 2)
        \\objs = [C(1), D(2), E(3), C(4), D(5), E(6)]
        \\print([o.v for o in objs], [type(o).__name__ for o in objs][:3])
        \\try: B.f(A())
        \\except TypeError as e: print(type(e).__name__)
        \\print([B().f() for _ in range(2)], len('abc'), len({1: 2}), len(range(5)))
        \\s = {1, 'a'}; d = {'k': 1, 2: 'two'}
        \\print('a' in s, 3 not in s, 2 in d, 'z' in d, d['k'], d[2])
        \\d[2] = 'II'; d['new'] = 0
        \\try: d[3]
        \\except KeyError as e: print('KeyError', e)
        \\p = {K('x'): 1}
        \\print('y' in p, 'y' in {'x': 1})
        \\t = (1, 2, 3); a, b, c = t; x, y = [y for y in 'pq']
        \\print(a + b + c, x, y, (a, b) == (1, 2))
        \\try: a, b = t
        \\except ValueError as e: print(e)
        \\print(str(12), float(3), int('7'), tuple([1]), N(4).args, repr(KeyError('k')))
        \\pairs = [(2, 'b'), (1, 'z'), (2, 'a'), (1, 'y')]
        \\print(sorted(pairs), sorted(pairs, key=lambda q: q[0]))
        \\print(sorted(range(40), key=lambda i: -(i % 3))[10:20])
        \\try: sorted([(1, 2), (1, 'x')])
        \\except TypeError as e: print(e)
        \\print('ÉÀß€'.upper(), 'ŒÉ'.lower(), 'xyabcdefghijklmnopqrstuabcz'.find('abcz'))
        \\print('a' * 40 + 'b' in 'a' * 80 + 'b', 'a' * 40 + 'c' in 'a' * 80 + 'b')
    , 0,
        \\[1, 2, 3, 4, 5, 6] ['C', 'D', 'E']
        \\TypeError
        \\['BA', 'BA'] 3 1 5
        \\True True True False 1 two
        \\KeyError 3
        \\True False
        \\6 p q True
        \\too many values to unpack (expected 2, got 3)
        \\12 3.0 7 (1,) (8,) KeyError('k')
        \\[(1, 'y'), (1, 'z'), (2, 'a'), (2, 'b')] [(1, 'z'), (1, 'y'), (2, 'b'), (2, 'a')]
        \\[32, 35, 38, 1, 4, 7, 10, 13, 16, 19]
        \\'<' not supported between instances of 'str' and 'int'
        \\ÉÀSS€ œé 23
        \\True False
        \\
    , "");
}

test "py: native sorts order str and tuple keys by their prefixes as CPython does" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // 300 seeded sorts of strs that share seven bytes or hold NULs, numbers of every kind
    // with -0.0, and tuples of zero to three items, each forward and reversed. CPython 3.14
    // printed the digest of their orders.
    try expectPython(box.py,
        \\import hashlib
        \\seed = 12345
        \\def rnd(n):
        \\    global seed
        \\    seed = (seed * 1103515245 + 12345) % 2147483648
        \\    return seed % n
        \\def rstr():
        \\    base = ['abcdefg', 'abcdefgh', 'abc', '', 'abcdefg\x00', 'ab\x00'][rnd(6)]
        \\    return base + ''.join(['a', 'b', '\x00', 'é', '日', 'z'][rnd(6)] for _ in range(rnd(4)))
        \\def rnum():
        \\    k = rnd(6)
        \\    if k == 0: return rnd(7) - 3
        \\    if k == 1: return (rnd(7) - 3) * 0.5
        \\    if k == 2: return -0.0 if rnd(2) else 0.0
        \\    if k == 3: return bool(rnd(2))
        \\    if k == 4: return (rnd(3) - 1) * (2 ** 43 - 1)
        \\    return float(rnd(5) - 2)
        \\shapes = [lambda: rstr(), lambda: (rstr(), rnum()), lambda: (rnum(), rstr(), rnd(3)),
        \\          lambda: tuple(rnum() for _ in range(rnd(3))), lambda: tuple(rstr() for _ in range(rnd(3)))]
        \\out = []
        \\for trial in range(300):
        \\    n = rnd(60) + 2
        \\    shape = shapes[rnd(5)]
        \\    keys = [shape() for _ in range(n)]
        \\    rev = bool(rnd(2))
        \\    out.append(repr(sorted(range(n), key=lambda i: keys[i], reverse=rev)))
        \\    out.append(repr(sorted(keys, reverse=rev)))
        \\print(hashlib.sha256('\n'.join(out).encode()).hexdigest())
    , 0, "85b98d5446e5b10e14d2c210984e5cd96c76ba3bd063cdd448569d190b1091b0\n", "");
}

test "py: upper and lower map latin-1 text sixteen bytes at a time as CPython does" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // 400 seeded strs mix ASCII, Latin-1 letters with µ, ß, ÿ, × and ÷, CJK, a four-byte
    // character and fullwidth letters, so chunks end inside sequences and fall back. CPython
    // 3.14 printed the digest of their cases and lengths.
    try expectPython(box.py,
        \\import hashlib
        \\seed = 777
        \\def rnd(n):
        \\    global seed
        \\    seed = (seed * 1103515245 + 12345) % 2147483648
        \\    return seed % n
        \\pool = 'aZ ïéüÿßµ×÷ÀÞàþ日本語€ĀŁωЖ𝄞ｆＦı\x7f\x80'
        \\out = []
        \\for t in range(400):
        \\    s = ''.join(pool[rnd(len(pool))] if rnd(3) else 'abcXYZ'[rnd(6)] for _ in range(rnd(70)))
        \\    out.append(s.upper()); out.append(s.lower())
        \\    out.append(str(len(s.upper())) + ',' + str(len(s.lower())))
        \\print(hashlib.sha256('\n'.join(out).encode()).hexdigest())
    , 0, "6b01614eea2d2d5ae16e85c864ef41cff84ee68ae2cdcaa5c606a63bf5174c67\n", "");
}

test "py: inline attributes keep their order when an instance takes a dict" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Instances leave their inline values through a delete, a key out of the shared order and
    // a write through `__dict__` before a class change. One keeps an attribute inline that
    // shadows the method its site cached for the class. Reads, stores and methods follow
    // each, as CPython 3.14 printed.
    try expectPython(box.py,
        \\class P:
        \\    def __init__(s, x, y, m=None):
        \\        s.x = x; s.y = y
        \\        if m: s.m = m
        \\    def m(s): return 'm'
        \\class Q(P):
        \\    def m(s): return 'q' + super().m()
        \\for i in range(5):
        \\    p = Q(i, -i) if i in (0, 4) else P(i, -i, (lambda: 'own') if i == 2 else None)
        \\    if i == 1: del p.x; p.x = 9
        \\    if i == 3: p.z = 1
        \\    if i == 4: p.__dict__['z'] = 0; p.__class__ = P
        \\    print(p.m(), p.x, p.y, list(vars(p)))
        \\class S:
        \\    __slots__ = ('a',)
        \\s = S()
        \\for i in range(2):
        \\    try: print(s.a)
        \\    except AttributeError as e: print(e); s.a = i
    , 0,
        \\qm 0 0 ['x', 'y']
        \\m 9 -1 ['y', 'x']
        \\own 2 -2 ['x', 'y', 'm']
        \\m 3 -3 ['x', 'y', 'z']
        \\m 4 -4 ['x', 'y', 'z']
        \\'S' object has no attribute 'a'
        \\0
        \\
    , "");
}

test "py: small dicts call __eq__ in CPython's order and 200,000 records fit 64 MiB" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .fuel = 100_000_000, .memory_bytes = 64 << 20 } });
    // Keys of one hash meet `__eq__` in probe order. An insert after a delete takes the
    // deleted key's slot, as CPython's `find_empty_slot` reuses it, so a dict that grows its
    // table without that slot calls `__eq__` on a key CPython never reaches. The records
    // needed 409 bytes each with an index table per dict and ran out of the heap. CPython
    // 3.14 printed every line.
    try expectPython(view.py,
        \\log = []
        \\class K:
        \\    def __init__(self, n): self.n = n
        \\    def __hash__(self): return 7
        \\    def __eq__(self, o):
        \\        log.append((self.n, o.n))
        \\        return self.n == o.n
        \\a, b, c, d = K(1), K(2), K(3), K(4)
        \\m = {a: 1, b: 2, c: 3}
        \\del m[b]
        \\m[d] = 4
        \\log.clear()
        \\print(K(4) in m, log)
        \\m = {a: 1, b: 2}
        \\del m[a]
        \\m[a] = 5
        \\log.clear()
        \\print(K(1) in m, log, list(m.values()))
        \\e = {}
        \\for i in range(8):
        \\    e["k%d" % i] = i
        \\    if i % 3 == 2:
        \\        del e["k%d" % (i - 1)]
        \\print(e, e.popitem(), len(e))
        \\def f(**kw): return sorted(kw.items())
        \\h = {"x": 1, "y": 2}
        \\del h["x"]
        \\print(f(**h, **{"z": 3}), f(**{"p": 1}, **h))
        \\recs = [{"id": i, "name": "u" + str(i), "tags": [i % 3, i % 5]}
        \\        for i in range(200000)]
        \\print(len(recs), sum(r["id"] for r in recs if 2 in r["tags"]))
    , 0,
        \\True [(1, 4), (4, 4)]
        \\True [(1, 1)] [2, 5]
        \\{'k0': 0, 'k2': 2, 'k3': 3, 'k5': 5, 'k6': 6} ('k7', 7) 5
        \\[('y', 2), ('z', 3)] [('p', 1), ('y', 2)]
        \\200000 9333153334
        \\
    , "");
}

test "py: repeated concatenation keeps every string it made" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each `s += t` past 64 bytes appends to a shared buffer. Two strings that extend one
    // kept prefix must not overwrite each other, and a collection must keep the buffer. The
    // output is CPython 3.15's.
    try expectPython(box.py,
        \\import gc
        \\s = ""
        \\keep = []
        \\for i in range(300):
        \\    s += "ab" if i % 7 else "é"
        \\    if i % 100 == 99:
        \\        keep.append(s)
        \\fork_x = keep[1] + "x"
        \\fork_y = keep[1] + "y"
        \\gc.collect()
        \\print(len(s), s[-4:], s.count("abé"), [len(k) for k in keep], fork_x[-2:], fork_y[-2:])
        \\print(fork_x == keep[1][:] + "x", hash(fork_x) == hash(keep[1][:] + "x"), (s + "") is s)
    , 0, "557 abab 42 [185, 371, 557] bx by\nTrue True True\n", "");
}

test "py: str methods keep CPython's results on their native paths" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Case mapping writes in one pass and gives back unused bytes, replace and split count
    // before they write, and short needles scan for their last byte. ASCII and other text
    // take different paths, so each line mixes both. The output is CPython 3.15's.
    try expectPython(
        box.py,
        \\s = "Straße naïve ÿµ 日本 FOX fox " * 3
        \\print(s.upper()[:40], s.lower()[:40], s.replace("FOX", "cat").count("cat"))
        \\print(s.find("日本"), s.find("日本", 30), s.rfind("ÿ"), s.startswith("ß", 4))
        \\w = "a b"
        \\print(w.split()[0] is chr(97), w.split(",")[0] is w, "-".join(["x", "y", ""]))
        \\print("naïve €".encode(), len(("é" * 70 + "x").upper()), s.replace("o", "")[:20])
        \\print(f"{1234:05d}|{2.675:.2f}|{0.125:.2f}|{1e22:.1f}|{5e-324:.3f}|{hex(255)}")
    ,
        0,
        "STRASSE NAÏVE ŸΜ 日本 FOX FOX STRASSE NAÏV " ++
            "straße naïve ÿµ 日本 fox fox straße naïve  3\n" ++
            "16 43 67 True\n" ++
            "True True x-y-\n" ++
            "b'na\\xc3\\xafve \\xe2\\x82\\xac' 71 Straße naïve ÿµ 日本 F\n" ++
            "01234|2.67|0.12|10000000000000000000000.0|0.000|0xff\n",
        "",
    );
}

test "py: builtins carry CPython's docstrings, text signatures and help" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Docstrings and text signatures come from the table of CPython's, keyed by the class that
    // defines each native, so an instance, a subclass and a bound method find the same record.
    // A bound method's help drops its receiver. The output is CPython 3.14's and 3.15's.
    try expectPython(box.py,
        \\print(int.__doc__.splitlines()[0], (7).__doc__ == int.__doc__, bool.__doc__[:7])
        \\print(int.bit_length.__doc__.splitlines()[0], int.bit_length.__text_signature__)
        \\print(int.to_bytes.__text_signature__, int.from_bytes.__text_signature__)
        \\print(int.real.__doc__, len.__text_signature__, int.__getnewargs__.__doc__)
        \\print((1).__sizeof__(), (2**30).__sizeof__(), int.__text_signature__)
        \\print(bool.__text_signature__, True.bit_length.__doc__ == int.bit_length.__doc__)
        \\help((5).bit_length)
    , 0, "int([x]) -> integer True Returns\n" ++
        "Number of bits necessary to represent self in binary. ($self, /)\n" ++
        "($self, /, length=1, byteorder='big', *, signed=False) " ++
        "($type, /, bytes, byteorder='big', *, signed=False)\n" ++
        "the real part of a complex number ($module, obj, /) None\n" ++
        "28 32 None\n(object=False, /) True\n" ++
        "Help on built-in function bit_length:\n\n" ++
        "bit_length() method of builtins.int instance\n" ++
        "    Number of bits necessary to represent self in binary.\n\n" ++
        "    >>> bin(37)\n    '0b100101'\n    >>> (37).bit_length()\n    6\n\n", "");
}

test "py: split keeps the rest's trailing space and formats keep CPython's text" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // After maxsplit pieces, the rest keeps its trailing whitespace. Percent formats of nan
    // and inf keep the percent sign, and `_x` groups hexadecimal letters. A `%` width of 30
    // digits raises ValueError instead of overflowing. The output is CPython 3.15's.
    try expectPython(box.py,
        \\print("  a  b\tc\n".split(None, 1), "x  y ".split(maxsplit=1), "a,b,,c".split(",", 2))
        \\print(f"{float('nan'):%}|{float('-inf'):.1%}|{-2**64 + 1:_x}|{2**70:_b}"[:60])
        \\try:
        \\    "x%0100000000000000000000000000000d" % 1
        \\except ValueError as e:
        \\    print(e)
    , 0, "['a', 'b\\tc\\n'] ['x', 'y '] ['a', 'b', ',c']\n" ++
        "nan%|-inf%|-ffff_ffff_ffff_ffff|100_0000_0000_0000_0000_0000\n" ++
        "width too big at position 1\n", "");
}

test "py: enumerate, tuple sorts, tuple heaps and min and max match CPython" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this output. The native enumerate, the tuple-key sort, the heap
    // natives over tuples and `minmax_fast` each meet a case they hand to Python too.
    try expectPython(box.py,
        \\import heapq
        \\def show(f):
        \\    try: print(f())
        \\    except TypeError as e: print("TypeError:", e)
        \\show(lambda: enumerate())
        \\show(lambda: enumerate(5, 'a'))
        \\show(lambda: enumerate([], start=1, x=2))
        \\show(lambda: enumerate(start=1))
        \\class Y:
        \\    def __index__(s): return 3
        \\class E(enumerate):
        \\    def __next__(s):
        \\        n, v = super().__next__()
        \\        return n * 10, v
        \\def g():
        \\    yield 'p'
        \\    yield 'q'
        \\print(list(enumerate('ab', Y())), list(E('abc', start=True)))
        \\print(list(enumerate(g(), 2**62)))
        \\calls = []
        \\def key(i):
        \\    calls.append(i)
        \\    return (i % 2, -i)
        \\print(sorted(range(6), key=key, reverse=True), calls)
        \\print(sorted([(1, 'b'), (1.0, 'a'), (True, 'c'), (0.5, 'd'), (1, 'b', 0)]))
        \\h = []
        \\for t in [(5, 'e'), (1, 'b'), (3, 'c'), (1, 'a')]:
        \\    heapq.heappush(h, t)
        \\print([heapq.heappop(h) for _ in range(4)], heapq.heappop([NotImplemented]))
        \\print(max([(1, 'b'), (1, 'c')]), min(3, 1.5))
        \\print(max([1, float('nan'), 2]), max([True, 1]))
        \\show(lambda: max([1, 'a']))
    , 0,
        \\TypeError: enumerate() missing required argument 'iterable'
        \\TypeError: 'str' object cannot be interpreted as an integer
        \\TypeError: enumerate() takes at most 2 arguments (3 given)
        \\TypeError: 'start' is an invalid keyword argument for enumerate()
        \\[(3, 'a'), (4, 'b')] [(10, 'a'), (20, 'b'), (30, 'c')]
        \\[(4611686018427387904, 'p'), (4611686018427387905, 'q')]
        \\[1, 3, 5, 0, 2, 4] [0, 1, 2, 3, 4, 5]
        \\[(0.5, 'd'), (1.0, 'a'), (1, 'b'), (1, 'b', 0), (True, 'c')]
        \\[(1, 'a'), (1, 'b'), (3, 'c'), (5, 'e')] NotImplemented
        \\(1, 'c') 1.5
        \\2 True
        \\TypeError: '>' not supported between instances of 'str' and 'int'
    ++ "\n", "");
}

test "py: dunder protocols and Counter call methods as CPython does" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this output: each method once, in the protocol's order, and two
    // `__eq__` calls for a repeated Counter key, one for the lookup and one for the store.
    try expectPython(box.py,
        \\from collections import Counter, defaultdict
        \\log = []
        \\class A:
        \\    def __init__(s, v): s.v = v
        \\    def __add__(s, o):
        \\        log.append('A.add')
        \\        return A(s.v + o.v) if isinstance(o, A) else NotImplemented
        \\    def __radd__(s, o):
        \\        log.append('A.radd')
        \\        return NotImplemented
        \\    def __eq__(s, o):
        \\        log.append('A.eq')
        \\        return NotImplemented
        \\class B(A):
        \\    def __radd__(s, o):
        \\        log.append('B.radd')
        \\        return B(o.v * 10 + s.v)
        \\    def __getitem__(s, k): return ('item', k)
        \\    def __setitem__(s, k, v): log.append(('set', k, v))
        \\print((A(1) + A(2)).v, (A(1) + B(2)).v, A(1) == A(1), A(1) != B(2))
        \\print(log)
        \\log.clear()
        \\try:
        \\    A(1) + 3
        \\except TypeError as e: print(e, log)
        \\b = B(0)
        \\b['k'] = 1
        \\print(b[1:2], log)
        \\hc = []
        \\class K:
        \\    def __init__(s, v): s.v = v
        \\    def __hash__(s):
        \\        hc.append(s.v)
        \\        return hash(s.v)
        \\    def __eq__(s, o):
        \\        hc.append(('eq', s.v))
        \\        return isinstance(o, K) and s.v == o.v
        \\c = Counter(['a', K(1), 'b', K(1), 'a'])
        \\print(sorted(c.values()), hc)
        \\d = defaultdict(list)
        \\for i, w in enumerate('abcab'):
        \\    d[w].append(i)
        \\print(sorted(d.items()), sorted(set(range(10, 0, -3))))
    , 0,
        \\3 12 False True
        \\['A.add', 'B.radd', 'A.eq', 'A.eq', 'A.eq', 'A.eq']
        \\unsupported operand type(s) for +: 'A' and 'int' ['A.add']
        \\('item', slice(1, 2, None)) ['A.add', ('set', 'k', 1)]
        \\[1, 2, 2] [1, 1, ('eq', 1), ('eq', 1)]
        \\[('a', [0, 3]), ('b', [1, 4]), ('c', [2])] [1, 4, 7, 10]
    ++ "\n", "");
}

test "py: big integers keep CPython's results on 64-bit limbs" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Divisors with all-ones and high-bit limbs reach algorithm D's corrections, and each sign
    // pair floors. A seed of 101 bits takes four 32-bit key words, as CPython splits it, and
    // getrandbits fills limbs from 32-bit words. CPython 3.14 printed this output.
    try expectPython(box.py,
        \\a = (1 << 192) - 1
        \\b = (1 << 128) - (1 << 64) + 1
        \\for x, y in ((a, b), (-a, b), (a, -b), (-a, -b)):
        \\    print(*divmod(x, y))
        \\print(3**200 // 7**50)
        \\print(-(3**200) % 7**50, (2**130 + 1) // 2**65, 10**40 // -(2**64 - 1))
        \\x = 2**64 * 3 + 5
        \\print(x * x * x - 1)
        \\print((x << 100) >> 37, -x >> 3, ~x, x & -(2**70), x ^ -x)
        \\print(str(7**300)[:30], str(-(2**130)), int("123456789" * 5) % 1000003)
        \\print(int("-" + "f" * 30, 16), hash(2**100), hash(-(2**64)), 0 / -(2**70))
        \\print(2**200 / 3**100, float(2**64 - 1), (2**80 + 3).to_bytes(12, "little").hex())
        \\print(int.from_bytes(b"\xff" * 9, "big", signed=True), (2**100 - 1).bit_count())
        \\print(round(2**70 + 2**60, -18))
        \\import _random
        \\g = _random.Random(2**100 + 7)
        \\print(g.getrandbits(100), g.getrandbits(64), g.getrandbits(33), g.random())
    , 0,
        \\18446744073709551616 340282366920938463444927863358058659839
        \\-18446744073709551617 2
        \\-18446744073709551617 -2
        \\18446744073709551616 -340282366920938463444927863358058659839
        \\147689269781346654697366079240021362541982658661987020
        \\755410807900735363553565675570880206995228 36893488147419103232 -542101086242752217034
        \\169481746855440380669504433960933685806469686420402289508476
        \\510423550381407695241178771331926196224 -6917529027641081857 -55340232221128654854 0 -2
        \\338385702007491040936883121913 -1361129467683753853853498429727072845824 515497
        \\-1329227995784915872903807060280344575 549755813888 -8 -0.0
        \\3117982410207.942 1.8446744073709552e+19 030000000000000000000100
        \\-1 100
        \\1182000000000000000000
        \\659714289339529211156401075212 6461569250279683806 7417509224 0.45461192411481055
    ++ "\n", "");
}

test "py: throw enters the innermost await and return awaits __aexit__" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The thrown KeyError runs the inner coroutine's `finally` before the outer `except`,
    // and the return awaits `__aexit__`, as CPython 3.14 and 3.15 printed.
    try expectPython(box.py,
        \\class Wait:
        \\    def __await__(self):
        \\        yield self
        \\class CM:
        \\    async def __aenter__(self): return self
        \\    async def __aexit__(self, *exc): print('exit', exc[0])
        \\async def inner(log):
        \\    try:
        \\        await Wait()
        \\    finally:
        \\        log.append('inner finally')
        \\async def outer(log):
        \\    try:
        \\        await inner(log)
        \\    except KeyError:
        \\        log.append('outer caught')
        \\    async with CM():
        \\        return 'done'
        \\log = []
        \\c = outer(log)
        \\c.send(None)
        \\try:
        \\    c.throw(KeyError())
        \\except StopIteration as e:
        \\    print(e.value, log)
    , 0, "exit None\ndone ['inner finally', 'outer caught']\n", "");
}

test "py: a loop's generator turns StopIteration into RuntimeError and throw ends yield from" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The loop reports the RuntimeError of PEP 479, and the StopIteration that the
    // subiterator's `throw` raises ends the `yield from` with its value, as CPython printed.
    try expectPython(box.py,
        \\def gen():
        \\    yield 1
        \\    raise StopIteration
        \\try:
        \\    for x in gen():
        \\        print(x)
        \\except RuntimeError as e:
        \\    print(e)
        \\class Source:
        \\    def __iter__(self): return self
        \\    def __next__(self): return 1
        \\    def throw(self, exc):
        \\        raise StopIteration('rest')
        \\def reader():
        \\    rest = yield from Source()
        \\    yield rest
        \\r = reader()
        \\next(r)
        \\print(r.throw(KeyError))
    , 0, "1\ngenerator raised StopIteration\nrest\n", "");
}

test "py: asyncio orders wakeups, cancellations and timeouts as CPython does" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Sleeps pass on the runtime clock. The lost exception reaches the handler right after
    // its task's step, as CPython 3.14 and 3.15 printed.
    try expectPython(box.py,
        \\import asyncio
        \\async def job(name, delay, log):
        \\    try:
        \\        await asyncio.sleep(delay)
        \\        log.append(name)
        \\        return name
        \\    except asyncio.CancelledError:
        \\        log.append('cancel ' + name)
        \\        raise
        \\async def boom():
        \\    raise ValueError('lost')
        \\async def main():
        \\    loop = asyncio.get_running_loop()
        \\    loop.set_exception_handler(lambda loop, ctx: print('handler', repr(ctx['exception'])))
        \\    log = []
        \\    print(await asyncio.gather(job('a', 0.2, log), job('b', 0.1, log)))
        \\    t = asyncio.create_task(job('c', 1, log))
        \\    await asyncio.sleep(0)
        \\    t.cancel()
        \\    try:
        \\        await asyncio.wait_for(job('d', 1, log), 0.05)
        \\    except TimeoutError:
        \\        print('timeout', log)
        \\    async with asyncio.TaskGroup() as tg:
        \\        tg.create_task(job('e', 0.01, log))
        \\    asyncio.create_task(boom())
        \\    await asyncio.sleep(0)
        \\    print('end', log, t.cancelled())
        \\asyncio.run(main())
    , 0,
        \\['a', 'b']
        \\timeout ['b', 'a', 'cancel c', 'cancel d']
        \\handler ValueError('lost')
        \\end ['b', 'a', 'cancel c', 'cancel d', 'e'] True
        \\
    , "");
}

test "py: csv reads and writes rows and warnings records a deprecation" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A quoted field keeps its comma, QUOTE_NONNUMERIC quotes strings and None, and the
    // deprecated `__version__` reaches `warnings`. CPython 3.15 printed this output.
    try expectPython(box.py,
        \\import csv, io, warnings
        \\rows = list(csv.DictReader(io.StringIO('city,qty\nLisbon,3\n"Porto, PT",4\n')))
        \\print(rows, sum(int(r['qty']) for r in rows))
        \\out = io.StringIO()
        \\csv.writer(out, quoting=csv.QUOTE_NONNUMERIC).writerow(['a,b', 2, None])
        \\print(repr(out.getvalue()))
        \\with warnings.catch_warnings(record=True) as seen:
        \\    warnings.simplefilter('always')
        \\    csv.__version__
        \\print(seen[0].category.__name__, seen[0].message)
    , 0,
        \\[{'city': 'Lisbon', 'qty': '3'}, {'city': 'Porto, PT', 'qty': '4'}] 7
        \\'"a,b",2,""\r\n'
        \\DeprecationWarning '__version__' is deprecated and slated for removal in Python 3.20
    ++ "\n", "");
}

test "py: tokenize lexes f-strings and a warning prints its source line" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // linecache reads the module through `tokenize.open`, so the warning shows line 3. The
    // tokens split the f-string at its replacement field. CPython 3.15 printed this output.
    try expectPython(box.py,
        \\import io, sys, tokenize
        \\body = "def total(rows):\n    warnings.warn('total() is slow')\n    return sum(rows)\n"
        \\open('legacy.py', 'w').write("import warnings\n" + body)
        \\sys.path.insert(0, '.')
        \\import legacy
        \\print(legacy.total([1, 2]))
        \\src = 'price = f"{qty * 2:>4}"  # total\n'
        \\for t in tokenize.generate_tokens(io.StringIO(src).readline):
        \\    print(tokenize.tok_name[t.exact_type], repr(t.string), t.start, t.end)
    , 0,
        \\3
        \\NAME 'price' (1, 0) (1, 5)
        \\EQUAL '=' (1, 6) (1, 7)
        \\FSTRING_START 'f"' (1, 8) (1, 10)
        \\LBRACE '{' (1, 10) (1, 11)
        \\NAME 'qty' (1, 11) (1, 14)
        \\STAR '*' (1, 15) (1, 16)
        \\NUMBER '2' (1, 17) (1, 18)
        \\COLON ':' (1, 18) (1, 19)
        \\FSTRING_MIDDLE '>4' (1, 19) (1, 21)
        \\RBRACE '}' (1, 21) (1, 22)
        \\FSTRING_END '"' (1, 22) (1, 23)
        \\COMMENT '# total' (1, 25) (1, 32)
        \\NEWLINE '\n' (1, 32) (1, 33)
        \\ENDMARKER '' (2, 0) (2, 0)
    ++ "\n",
        \\/work/legacy.py:3: UserWarning: total() is slow
        \\  warnings.warn('total() is slow')
    ++ "\n");
}

test "py: a source that starts with a byte order mark compiles" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The lexer starts past the mark, in exec and in eval mode. CPython 3.15 printed this.
    try expectPython(box.py,
        \\exec(compile(b'\xef\xbb\xbfqty = 6\n', 'order.py', 'exec'))
        \\print(eval(compile(b'\xef\xbb\xbfqty * 7', 'order.py', 'eval')))
    , 0, "42\n", "");
}

test "py: a merge retried after a collection, spec quotes, comprehension yields and weakrefs" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // `dict(**kw)` collects mid-merge and runs again, so it must not see its own keys. A spec
    // field may quote a brace, a comprehension rejects `yield`, an array extends by itself,
    // `str(o)` keeps no root to `o`, and one collection finalizes more objects than its
    // queue of 256 holds. CPython 3.15 printed this.
    try expectPython(box.py,
        \\import gc, weakref
        \\from array import array
        \\kw = {'k%d' % i: i for i in range(230)}
        \\keep, bad = [], 0
        \\for pad in range(3000):
        \\    keep.append([pad] * 7)
        \\    try:
        \\        bad += len(dict(**kw)) != 230
        \\    except TypeError:
        \\        bad += 1
        \\print('merge', bad)
        \\print('spec', eval("f'{3:{\"}\"}>10}'"))
        \\try:
        \\    compile("def f(y):\n    return [(yield x) for x in y]\n", "comp.py", "exec")
        \\except SyntaxError as e:
        \\    print('yield', e.msg)
        \\a = array('b', b'ab')
        \\a.extend(a)
        \\print('extend', a.tobytes())
        \\class Order: pass
        \\o = Order()
        \\r = weakref.ref(o)
        \\str(o)
        \\del o
        \\gc.collect()
        \\print('weakref', r())
        \\dels = []
        \\class Slip:
        \\    def __del__(self): dels.append(1)
        \\slips = [Slip() for i in range(300)]
        \\del slips
        \\gc.collect()
        \\print('finalized', len(dels))
    , 0, "merge 0\nspec }}}}}}}}}3\nyield 'yield' inside list comprehension\n" ++
        "extend b'abab'\nweakref None\nfinalized 300\n", "");
}

test "py: print follows a replaced sys.stdout and stat tells files apart" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // Two files have two inode numbers, so `samefile` holds only for one, and `utime` sets the
    // volume's times. CPython 3.15 printed this.
    try expectPython(box.py,
        \\import io, os, posix, sys
        \\buf = io.StringIO()
        \\old, sys.stdout = sys.stdout, buf
        \\print('total', 42)
        \\sys.stdout = old
        \\print(repr(buf.getvalue()))
        \\open('/work/a.txt', 'w').write('1')
        \\open('/work/b.txt', 'w').write('1')
        \\posix.utime('/work/b.txt', ns=(5_000_000_000, 7_000_000_000))
        \\a, b = os.stat('/work/a.txt'), os.stat('/work/b.txt')
        \\print(a.st_ino != b.st_ino, a.st_ino == os.stat('/work/./a.txt').st_ino, b.st_mtime_ns)
    , 0, "'total 42\\n'\nTrue True 7000000000\n", "");
}

test "py: putenv leaves the startup environ, chmod sets the mode and stdout keeps one buffer" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // `posix.environ` is the snapshot that `os.environ` wraps and deletes from, so `putenv`
    // leaves it alone. CPython 3.15 printed this.
    try expectPython(box.py,
        \\import posix, sys
        \\posix.putenv('ZEMBED_B', '2')
        \\print(b'ZEMBED_B' in posix.environ)
        \\open('/work/mode.txt', 'w').write('1')
        \\posix.chmod('/work/mode.txt', 0o555)
        \\print(oct(posix.stat('/work/mode.txt').st_mode), sys.stdout.buffer is sys.stdout.buffer)
    , 0, "False\n0o100555 True\n", "");
}

test "py: a descriptor reads its range and writes inside a file" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // A read takes only the bytes from the descriptor's position, and a write before the end
    // replaces bytes in place. CPython 3.15 printed this.
    try expectPython(box.py,
        \\import posix
        \\fd = posix.open('/work/f.bin', posix.O_RDWR | posix.O_CREAT | posix.O_TRUNC)
        \\posix.write(fd, b'hello world')
        \\posix.lseek(fd, 6, 0)
        \\posix.write(fd, b'WORLD')
        \\posix.lseek(fd, 2, 0)
        \\print(posix.read(fd, 3), posix.read(fd, 100), posix.lseek(fd, 0, 2))
        \\posix.close(fd)
        \\print(open('/work/f.bin', 'rb').read())
    , 0, "b'llo' b' WORLD' 11\nb'hello WORLD'\n", "");
}

test "py: a file object has a descriptor and sees writes through others" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // A file opened by `open` answers `fileno`, writes after another descriptor truncated it,
    // and an unlinked descriptor keeps its bytes. CPython 3.15 printed this.
    try expectPython(box.py,
        \\import posix as os
        \\p = '/work/m.txt'
        \\f = open(p, 'w+')
        \\f.write('hello\n')
        \\f.flush()
        \\print(os.fstat(f.fileno()).st_size)
        \\g = open(p, 'rb+')
        \\os.close(os.open(p, os.O_WRONLY | os.O_TRUNC))
        \\g.write(b'new')
        \\g.close()
        \\print(open(p).read())
        \\fd = os.open(p, os.O_RDWR)
        \\os.unlink(p)
        \\os.write(fd, b'!')
        \\os.lseek(fd, 0, 0)
        \\print(os.read(fd, 10), os.access(p, os.F_OK))
        \\os.close(fd)
        \\f.close()
    , 0, "6\nnew\nb'!ew' False\n", "");
}

test "py: posix makes links and sets modes on the volume" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // Symbolic and hard links, `chmod` and the umask reach the volume's entries. CPython 3.15
    // printed this.
    try expectPython(box.py,
        \\import posix as os
        \\d = '/work'
        \\open(d + '/a.txt', 'w').write('data')
        \\os.symlink('a.txt', d + '/l')
        \\st = os.lstat(d + '/l')
        \\print(os.readlink(d + '/l'), oct(st.st_mode)[:4], os.stat(d + '/l').st_size)
        \\os.chmod(d + '/a.txt', 0o600)
        \\print(oct(os.stat(d + '/a.txt').st_mode & 0o777))
        \\os.link(d + '/a.txt', d + '/b.txt')
        \\print(os.stat(d + '/b.txt').st_nlink)
        \\old = os.umask(0o077)
        \\os.mkdir(d + '/sub')
        \\os.umask(old)
        \\print(oct(os.stat(d + '/sub').st_mode & 0o777))
        \\try:
        \\    os.readlink(d + '/a.txt')
        \\except OSError as e:
        \\    print(e.errno)
    , 0, "a.txt 0o12 4\n0o600\n2\n0o700\n22\n", "");
}

test "py: _lzma reads and writes xz streams and binascii codes base85" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The xz stream is CPython 3.15's `lzma.compress(b'hello')`, and a changed byte fails its
    // check. CPython 3.15 printed this.
    try expectPython(box.py,
        \\import _lzma, binascii
        \\real = binascii.a2b_base64(b'/Td6WFoAAATm1rRGAgAhARYAAAB0L+WjAQAEaGVsbG8AAAAAsTe52+XaHpsAAR0FuC2Arx+2830BAAAAAARZWg==')
        \\d = _lzma.LZMADecompressor()
        \\print(d.decompress(real[:20]), d.needs_input, d.decompress(real[20:]), d.eof, d.check)
        \\c = _lzma.LZMACompressor(check=_lzma.CHECK_SHA256)
        \\packed = c.compress(b'tzdata ' * 3) + c.flush()
        \\print(packed[:6], _lzma.LZMADecompressor().decompress(packed))
        \\try:
        \\    _lzma.LZMADecompressor().decompress(real.replace(b'hello', b'jello'))
        \\except _lzma.LZMAError as e:
        \\    print(e)
        \\print(binascii.b2a_base85(b'zone'), binascii.a2b_base85(b'b7FKZ'))
    , 0, "b'' True b'hello' True 4\n" ++ "b'\\xfd7zXZ\\x00' b'tzdata tzdata tzdata '\n" ++
        "Corrupt input data\nb'dT(xJ' b'sbt.'\n", "");
}

test "py: putenv leaves posix.environ and format takes self as a field" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // `putenv` changes the environment a child receives, not the copy taken at start. CPython
    // 3.15 printed this.
    try expectPython(box.py,
        \\import posix
        \\posix.putenv('REGION', 'eu')
        \\print(b'REGION' in posix.environ)
        \\print('{self}-{0}'.format('sku', self='cart'))
    , 0, "False\ncart-sku\n", "");
}

test "py: eval of a generator's code makes the generator" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The output is CPython 3.13's.
    try expectPython(box.py,
        \\def orders(): yield 'A-1'
        \\async def ship(): return 'sent'
        \\made = eval(orders.__code__), eval(ship.__code__)
        \\print([(type(m).__name__, m.__name__) for m in made], next(made[0]))
        \\try:
        \\    made[1].send(None)
        \\except StopIteration as e:
        \\    print(e.value, exec(orders.__code__))
    , 0, "[('generator', 'orders'), ('coroutine', 'ship')] A-1\nsent None\n", "");
}

test "py: a guest cannot import _native, and its functions refuse wrong arguments" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A library module's globals still hold `_native`, so each function gets each value in
    // each number of arguments. The last line prints only if none of them stopped the host.
    try expectPython(box.py,
        \\import gc, importlib, sys
        \\for load in (lambda: __import__('_native'), lambda: importlib.import_module('_native')):
        \\    try:
        \\        load()
        \\    except ModuleNotFoundError as e:
        \\        print(e)
        \\print('_native' in sys.modules, '_type_call' in sorted.__globals__)
        \\class Price(int): pass
        \\values = [None, 7, -1, 1 << 70, 2.5, 'sku', b'sku', bytearray(3), [], [1, 'a'], (), (1, 2),
        \\          {}, {1}, Price, Price(5), len, (lambda: 1), (lambda: 1).__code__, iter([1]),
        \\          (n for n in 'a'), sys._getframe(), KeyError(1), enumerate('a'), range(3)]
        \\native = gc._native
        \\calls = 0
        \\for name, f in list(vars(native).items()):
        \\    if not callable(f) or name.startswith(('__', 'thread_', 'trace_')):
        \\        continue
        \\    for count in range(7):
        \\        for value in values:
        \\            calls += 1
        \\            try:
        \\                f(*[value] * count)
        \\            except Exception:
        \\                pass
        \\print(calls > 30_000)
    , 0, "No module named '_native'\nNo module named '_native'\nFalse False\nTrue\n", "");
}

test "py: code that a guest forges for marshal is refused" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The bytecode of `lambda: 42` with one more byte, under the tag of the original. CPython
    // has no tag, and reads this library's code no more than this library reads CPython's.
    try expectPython(box.py,
        \\import gc, marshal
        \\parts = gc._native.code_parts((lambda: 42).__code__)
        \\print(eval(gc._native.code_make(parts)))
        \\try:
        \\    gc._native.code_make((parts[0] + b'\0',) + parts[1:])
        \\except ValueError as e:
        \\    print(e)
        \\print(hasattr(marshal, '_KEY'))
    , 0, "42\nbad marshal data (code from another process)\nFalse\n", "");
}

test "py: marshal writes a module of many functions" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The bound on nested code counts depth, so functions beside one another never reach it.
    try expectPython(box.py,
        \\import marshal
        \\source = ''.join(f'def f{i}():\n    return lambda: {i}\n' for i in range(300))
        \\code = marshal.loads(marshal.dumps(compile(source, 'price.py', 'exec')))
        \\scope = {}
        \\exec(code, scope)
        \\print(sum(scope[f'f{i}']()() for i in range(300)))
    , 0, "44850\n", "");
}

test "py: a damaged struct or csv state raises instead of stopping the host" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    try expectPython(box.py,
        \\import csv, struct
        \\s = struct.Struct('<iq')
        \\said = set()
        \\for codes in (b'', b'\1' + b'i' * 25, b'\7' + s._codes[1:], s._codes[:-1]):
        \\    s._codes = codes
        \\    for use in (lambda: s.pack(1, 2), lambda: s.unpack(bytes(12))):
        \\        try:
        \\            use()
        \\        except ValueError as e:
        \\            said.add(str(e))
        \\print(said)
        \\rows = csv.reader(['sku,price', '"a,1'])
        \\for i in range(len(rows._st)):
        \\    held = rows._st[i]
        \\    rows._st[i] = 'damaged'
        \\    try:
        \\        next(rows)
        \\    except (TypeError, StopIteration):
        \\        pass
        \\    rows._st[i] = held
        \\print('done')
    , 0, "{'bad struct codes'}\ndone\n", "");
}

test "py: marshal signs code without its hash module" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The machine signs the code, as CPython's C marshal needs no import. CPython
    // 3.15 printed this.
    try expectPython(box.py,
        \\import marshal, sys
        \\sys.modules['_sha2'] = None
        \\print(eval(marshal.loads(marshal.dumps(compile('6 * 7', 'price', 'eval')))))
    , 0, "42\n", "");
}

test "py: importlib hashes a source while the hash module cannot be imported" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython's `source_hash` is C and imports nothing, so a hash-based `.pyc` is written and
    // checked while a program blocks imports. The hash is the first 8 bytes of SHA-256 over the
    // key's 8 little-endian bytes and the source, which CPython's `hashlib` computed.
    try expectPython(box.py,
        \\import _imp, sys
        \\sys.modules['_sha2'] = None
        \\print(_imp.source_hash(0x1234, b'price = 6 * 7\n').hex())
    , 0, "6d8f51f5bfca2d49\n", "");
}

test "py: posix resolves a relative path against a directory descriptor" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each call names its file relative to `orders`, not the working directory. CPython 3.15
    // printed this.
    try expectPython(box.py,
        \\import posix
        \\posix.mkdir('orders')
        \\fd = posix.open('orders', posix.O_RDONLY)
        \\w = posix.open('jan.csv', posix.O_WRONLY | posix.O_CREAT, dir_fd=fd)
        \\posix.write(w, b'id,total\n')
        \\posix.close(w)
        \\print(posix.listdir(fd), posix.stat('jan.csv', dir_fd=fd).st_size)
        \\posix.rename('jan.csv', 'feb.csv', src_dir_fd=fd, dst_dir_fd=fd)
        \\print([(e.name, e.is_file()) for e in posix.scandir(fd)])
        \\posix.unlink('feb.csv', dir_fd=fd)
        \\print(posix.listdir('orders'), 'HAVE_OPENAT' in posix._have_functions)
    , 0, "['jan.csv'] 9\n[('feb.csv', True)]\n[] True\n", "");
}

test "py: stdin reports that it has read no newlines" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A `TextIOWrapper` reports `newlines` as None before it reads one. CPython 3.15 printed
    // this.
    try expectPython(box.py, "import sys\nprint(sys.stdin.newlines)", 0, "None\n", "");
}

test "py: posix reads at an offset, keeps inheritance and checks its arguments" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // `pread` leaves the position at the end of the write. CPython 3.15 printed this.
    try expectPython(box.py,
        \\import posix
        \\fd = posix.open('ledger.txt', posix.O_RDWR | posix.O_CREAT)
        \\posix.write(fd, b'credit debit')
        \\print(posix.pread(fd, 3, 0), posix.lseek(fd, 0, 1), posix.get_inheritable(fd))
        \\posix.set_inheritable(fd, True)
        \\print(posix.get_inheritable(fd), posix.stat_result.__module__)
        \\for call in (lambda: posix.putenv('A=B', '1'), lambda: posix.dup2(fd, -1)):
        \\    try:
        \\        call()
        \\    except (ValueError, OSError) as e:
        \\        print(type(e).__name__, e)
    , 0, "b'cre' 12 False\nTrue os\nValueError illegal environment variable name\n" ++
        "OSError [Errno 9] Bad file descriptor\n", "");
}

test "py: _bz2 reads libbzip2's streams and writes its own" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The stream is CPython 3.15's `bz2.compress(b'hello')`, and a changed byte of its block
    // CRC fails the check. CPython 3.15 printed this.
    try expectPython(box.py,
        \\import _bz2
        \\c = _bz2.BZ2Compressor(1)
        \\packed = c.compress(b'invoice ' * 40) + c.flush()
        \\d = _bz2.BZ2Decompressor()
        \\print(packed[:4], d.decompress(packed[:20]), d.needs_input)
        \\print(d.decompress(packed[20:]) == b'invoice ' * 40, d.eof)
        \\real = bytes.fromhex('425a68393141592653591931653d00000081000244a000219a68334d07338bb9229c28480c98b29e80')
        \\d = _bz2.BZ2Decompressor()
        \\print(d.decompress(real + b'tail'), d.unused_data)
        \\try:
        \\    _bz2.BZ2Decompressor().decompress(real[:10] + bytes([real[10] ^ 1]) + real[11:])
        \\except OSError as e:
        \\    print(e)
    , 0, "b'BZh1' b'' True\nTrue True\nb'hello' b'tail'\nInvalid data stream\n", "");
}

test "py: a file keeps its bytes name and truncate extends it" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // `truncate` at a position past the end fills the gap with zeros. CPython 3.15 printed
    // this.
    try expectPython(box.py,
        \\with open(b'stock.bin', 'wb') as f:
        \\    f.write(b'ab')
        \\    f.seek(5)
        \\    f.truncate()
        \\print(f.name, open('stock.bin', 'rb').read())
    , 0, "b'stock.bin' b'ab\\x00\\x00\\x00'\n", "");
}

test "py: a class declared global takes a module's qualified name" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // pickle finds such a class by its name in the module. CPython 3.15 printed this.
    try expectPython(box.py,
        \\def make():
        \\    global Order
        \\    class Order:
        \\        def total(self): pass
        \\    return Order
        \\print(make().__qualname__, Order.total.__qualname__)
    , 0, "Order Order.total\n", "");
}

test "py: a text file reports the default chunk size" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.15 printed this.
    try expectPython(box.py,
        \\with open('notes.txt', 'w', encoding='utf-8') as f:
        \\    print(f._CHUNK_SIZE)
    , 0, "8192\n", "");
}

test "py: a text file writes its newline and binary mode refuses one" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.15 printed this.
    try expectPython(box.py,
        \\with open('notes.txt', 'w', newline='\r\n') as f:
        \\    print(f.write('a\nb'))
        \\print(open('notes.txt', 'rb').read())
        \\try:
        \\    open('notes.txt', 'rb', newline='')
        \\except ValueError as e:
        \\    print(e)
    , 0, "3\nb'a\\r\\nb'\nbinary mode doesn't take a newline argument\n", "");
}

test "py: a docstring loses its common indentation" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The compiler expands tabs and strips the margin. CPython 3.15 printed this.
    try expectPython(box.py,
        \\def restock():
        \\    """   Order more stock.
        \\        Check the supplier.
        \\    Then pay."""
        \\class Ledger:
        \\    "\tTotals\n\t  by day\n\t"
        \\print(repr(restock.__doc__), repr(Ledger.__doc__))
    , 0, "'Order more stock.\\n    Check the supplier.\\nThen pay.' 'Totals\\nby day\\n'\n", "");
}

test "py: a read of stdin that collects keeps its input" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .memory_bytes = 32 << 20 } });
    // The garbage fills the heap, so the string of 1 MiB collects before it exists, and the
    // rerun reads from the same place.
    const input = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(input);
    @memset(input, 'a');
    var result = try view.py.exec(
        \\import sys
        \\keep = []
        \\try:
        \\    while True: keep.append(bytes(1 << 16))
        \\except MemoryError:
        \\    del keep
        \\print(len(sys.stdin.read(47)), len(sys.stdin.read()))
    , .{ .stdin = input });
    defer result.deinit();
    try expectEqualStrings("47 1048529\n", result.stdout);
}

test "py: a MemoryError that cannot unwind ends the run" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .memory_bytes = 16 << 20 } });
    // Each RecursionError keeps the one before it as its context, so the chain fills the
    // heap. The run ends either with the MemoryError's traceback or, when its unwind finds
    // no room, at the memory limit, but it never runs on.
    var result = view.py.exec(
        \\def f():
        \\    try:
        \\        f()
        \\    except RecursionError:
        \\        f()
        \\f()
    , .{}) catch |err| return expectEqual(error.Limit, err);
    defer result.deinit();
    try expectEqual(@as(u8, 1), result.exit_code);
    try expect(std.mem.endsWith(u8, result.stderr, "MemoryError\n"));
}

test "py: a comparison of a float and a big int that collects keeps its order" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .memory_bytes = 16 << 20 } });
    // Each comparison makes an int of the float's integer part, so the garbage lands a
    // collection on some of them, and the rerun must order the operands again.
    try expectPython(view.py,
        \\big = 1 << 2000
        \\n = 0
        \\for k in range(3000):
        \\    junk = [str(j) for j in range(k % 97)]
        \\    n += (2.0 ** 70 < big) + (-big < -1e300)
        \\print(n)
    , 0, "6000\n", "");
}

test "py: a sequence iterator and a private method pickle by their state" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A str iterator reports its index in characters, and a list iterator ends below 0.
    try expectPython(box.py,
        \\it = iter([1, 2, 3])
        \\it.__setstate__(-1)
        \\s = iter("a\u00e9\u20acx")
        \\next(s)
        \\next(s)
        \\r = s.__reduce__()
        \\t = iter("a\u00e9\u20acx")
        \\t.__setstate__(r[2])
        \\print(list(it), r[2], ascii(list(t)), iter(b"ab").__reduce__()[1])
        \\class Account:
        \\    def __init__(self):
        \\        self.n = 7
        \\    def __balance(self):
        \\        return self.n
        \\    def method(self):
        \\        return self.__balance
        \\print(Account().method().__reduce__()[1][1])
    , 0, "[] 2 ['\\u20ac', 'x'] (b'ab',)\n_Account__balance\n", "");
}

test "py: an unpacking names its value and a global class qualifies at module level" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.15 words both unpacking errors as "Value after", and interns equal names.
    try expectPython(box.py,
        \\def outer():
        \\    global Ledger
        \\    class Ledger:
        \\        pass
        \\    return Ledger
        \\def post(*entries, **fields):
        \\    pass
        \\for bad in ("post(*7)", "post(**7)", "[*7]"):
        \\    try:
        \\        eval(bad)
        \\    except TypeError as e:
        \\        print(e)
        \\import sys
        \\print(outer().__qualname__, sys.intern("led" + "ger".lower()) is sys.intern("ledger"))
    , 0,
        \\Value after * must be an iterable, not int
        \\Value after ** must be a mapping, not int
        \\Value after * must be an iterable, not int
        \\Ledger True
        \\
    , "");
}

test "py: a str subclass key with its own hash passes, merges and compares" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A keyword of a str subclass keeps working in a call, and a merge runs its `__eq__`.
    try expectPython(box.py,
        \\class Code(str):
        \\    def __hash__(self):
        \\        return str.__hash__(self)
        \\def order(**fields):
        \\    return fields
        \\fields = order(sku=1, **{Code("qty"): 2})
        \\print(fields == {"sku": 1, "qty": 2}, {"sku": 1, "qty": 2} == fields)
        \\class Strict(str):
        \\    def __eq__(self, other):
        \\        raise RuntimeError("compared")
        \\    def __hash__(self):
        \\        return str.__hash__(self)
        \\try:
        \\    {"qty": 1, **{Strict("qty"): 2}}
        \\except RuntimeError as e:
        \\    print(e)
    , 0, "True True\ncompared\n", "");
}

test "py: close ends a run between slices" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    var active = try io.concurrent(Runtime.Python.exec, .{
        box.py, "open('started', 'w').close()\nwhile True: pass", Runtime.Python.Input{},
    });
    defer if (active.cancel(io)) |result| {
        var owned = result;
        owned.deinit();
    } else |_| {};
    // The run releases the owner between slices, so the host reads the file it wrote.
    var buf: [1]u8 = undefined;
    var tries: u32 = 0;
    while (box.fs.readFile(.{ .path = "started", .buffer = &buf })) |_| break else |err| {
        try expectEqual(error.NotFound, err);
        tries += 1;
        try expect(tries < 100_000_000);
    }
    box.close();
    try expectError(error.Closed, active.await(io));
    try expectError(error.Closed, box.py.exec("print(1)", .{}));
}

test "sh: close ends a run between slices" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // The fuel lasts seconds, so a run that held the owner to its end fails the reads below.
    const view = try box.scope(.{ .limits = .{ .fuel = 100_000_000 } });
    var active = try io.concurrent(Runtime.Shell.exec, .{ view.sh, ": > started; while :; do :; done" });
    defer if (active.cancel(io)) |result| {
        var owned = result;
        owned.deinit();
    } else |_| {};
    var buf: [1]u8 = undefined;
    var tries: u32 = 0;
    while (box.fs.readFile(.{ .path = "started", .buffer = &buf })) |_| break else |err| {
        try expectEqual(error.NotFound, err);
        tries += 1;
        try expect(tries < 100_000_000);
    }
    box.close();
    try expectError(error.Closed, active.await(io));
}

/// The input a handler got, with the calls it answered, so a repeated call shows.
const Peer = struct {
    log: std.ArrayList(u8) = .empty,

    fn run(context: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Peer = @ptrCast(@alignCast(context.?));
        const omitted = if (call.omitted) "-" else call.input;
        self.log.print(gpa, "{s} ", .{omitted}) catch return .{ .message = "Tool failed" };
        if (std.mem.eql(u8, call.input, "\"refuse\"")) return .{ .message = "Refused" };
        return .{ .value = call.input };
    }
};

test "tools: JavaScript, Python and the shell call a tool with one input and result" {
    var peer: Peer = .{};
    defer peer.log.deinit(gpa);
    var box = try Runtime.create(gpa, io, .{ .tools = &.{
        sdk.javascript(.{}),                                                                                     sdk.fs(.{}), sdk.sh(), sdk.python(),
        sdk.tool(.{ .name = "market", .actions = &.{.{ .name = "price", .context = &peer, .run = Peer.run }} }),
    } });
    defer box.deinit();
    const calls = "- \"ACME\" {\"n\":2} \"refuse\" ";
    const js =
        \\const out = []
        \\for (const input of [[], ['ACME'], [{ n: 2 }], ['refuse']])
        \\  out.push(await tools.market.price(...input).catch((e) => e.message))
        \\text(JSON.stringify(out))
    ;
    try host.expectRun(box.js, js, "[null,\"ACME\",{\"n\":2},\"Refused\"]");
    try expectEqualStrings(calls, peer.log.items);
    const py =
        \\out = [tools.market.price(), tools.market.price("ACME"), tools.market.price({"n": 2})]
        \\try: tools.market.price("refuse")
        \\except RuntimeError as e: out.append(str(e))
        \\print(out)
    ;
    const sh =
        \\market.price; market.price ACME | tr A-Z a-z; market.price '{"n":2}'
        \\market.price refuse || echo "failed $?"
    ;
    const nested = "python3 - <<'EOF'\n" ++ py ++ "\nEOF";
    const Run = struct { lang: enum { py, sh }, source: []const u8, out: []const u8, err: []const u8 = "" };
    const listed = "[None, 'ACME', {'n': 2}, 'Refused']\n";
    for ([_]Run{
        .{ .lang = .py, .source = py, .out = listed },
        .{ .lang = .sh, .source = sh, .out = "acme\n{\"n\":2}\nfailed 1\n", .err = "market.price: Refused\n" },
        .{ .lang = .sh, .source = nested, .out = listed },
    }) |run| {
        peer.log.clearRetainingCapacity();
        var result = try switch (run.lang) {
            .py => box.py.exec(run.source, .{}),
            .sh => box.sh.exec(run.source),
        };
        defer result.deinit();
        try expectEqualStrings(run.err, result.stderr);
        try expectEqualStrings(run.out, result.stdout);
        // Each call reached the handler once, with the input JavaScript gave it.
        try expectEqualStrings(calls, peer.log.items);
        // A script that JavaScript starts waits in its cell and reports the same.
        peer.log.clearRetainingCapacity();
        const input = try std.json.Stringify.valueAlloc(gpa, run.source, .{});
        defer gpa.free(input);
        const from = try gpa.print("text((await tools.{t}.exec({s})).stdout)", .{ run.lang, input });
        defer gpa.free(from);
        try host.expectRun(box.js, from, run.out);
        try expectEqualStrings(calls, peer.log.items);
    }
}

test "tools: a waiting script keeps its place in loops, jobs, pipes and generators" {
    var peer: Peer = .{};
    defer peer.log.deinit(gpa);
    var box = try Runtime.create(gpa, io, .{ .tools = &.{
        sdk.javascript(.{}),                                                                                     sdk.fs(.{}), sdk.sh(), sdk.python(),
        sdk.tool(.{ .name = "market", .actions = &.{.{ .name = "price", .context = &peer, .run = Peer.run }} }),
    } });
    defer box.deinit();
    // The loop's lines stay for `read`, a job's call and the main shell's do not cross, and
    // each effect before a wait happens once.
    const sh =
        \\printf '1\n2\n3\n' | while read n; do echo "$n" >> log; echo "got $(market.price "$n")"; done
        \\market.price '"job"' > job & market.price main; wait; cat job log | xargs -n1 market.price
        \\python3 -c 'print(sum(tools.market.price(n) for n in range(4)))'; echo "$SECONDS"
    ;
    var ran = try box.sh.exec(sh);
    defer ran.deinit();
    try expectEqualStrings("", ran.stderr);
    try expectEqualStrings("got 1\ngot 2\ngot 3\nmain\njob\n1\n2\n3\n6\n0\n", ran.stdout);
    peer.log.clearRetainingCapacity();
    // A sort key, a comprehension and a full heap all repeat the instruction that called.
    const py =
        \\import threading
        \\seen = []
        \\t = threading.Thread(target=lambda: seen.append(tools.market.price("thread")))
        \\t.start(); t.join()
        \\print(sorted([3, 1, 2], key=lambda n: -tools.market.price(n)), seen)
        \\big = [tools.market.price("x" * 200000) for _ in range(60)]
        \\print(sum(map(len, big)), list(map(tools.market.price, "ab")))
    ;
    const view = try box.scope(.{ .limits = .{ .memory_bytes = 24 << 20 } });
    var listed = try view.py.exec(py, .{});
    defer listed.deinit();
    try expectEqualStrings("", listed.stderr);
    try expectEqualStrings("[3, 2, 1] ['thread']\n12000000 ['a', 'b']\n", listed.stdout);
    try expectEqual(66, std.mem.countScalar(u8, peer.log.items, ' '));
    // Two scripts of one cell take turns, and each borrows as if the other never waited.
    const turns =
        \\const run = (n) => tools.sh.exec(`market.price ${n}; market.price ${n + 1}`)
        \\const all = await Promise.all([run(1), tools.py.exec('print(tools.market.price(5))'), run(3)])
        \\text(all.map((r) => r.stdout.trim().replace('\n', '-')).join())
    ;
    try host.expectRun(box.js, turns, "1-2,5,3-4");
}

test "tools: exec refuses what no tool answers and what a script reaches by itself" {
    var peer: Peer = .{};
    defer peer.log.deinit(gpa);
    var box = try Runtime.create(gpa, io, .{ .tools = &.{
        sdk.fs(.{}),                                                                                             sdk.sh(), sdk.python(),
        sdk.tool(.{ .name = "market", .actions = &.{.{ .name = "price", .context = &peer, .run = Peer.run }} }),
    } });
    defer box.deinit();
    const py =
        \\import subprocess, sys
        \\for call in (lambda: tools.market.other(), lambda: tools.sh.exec("ls"), lambda: tools.fs.read("a"),
        \\             lambda: tools.market.price(1, 2), lambda: tools.market.price(float("nan")), lambda: tools.market.price({1})):
        \\    try: call()
        \\    except Exception as e: print(type(e).__name__, e)
        \\r = subprocess.run([sys.executable, "-c", "tools.market.price(1)"], capture_output=True)
        \\print(r.stderr.decode().splitlines()[-1])
    ;
    var ran = try box.py.exec(py, .{});
    defer ran.deinit();
    try expectEqualStrings("", ran.stderr);
    try expectEqualStrings("RuntimeError Unknown tool: market.other\n" ++
        "RuntimeError Unknown tool: sh.exec\nRuntimeError Unknown tool: fs.read\n" ++
        "TypeError market.price() takes at most 1 argument (2 given)\n" ++
        "ValueError Out of range float values are not JSON compliant: nan\n" ++
        "TypeError Object of type set is not JSON serializable\n" ++
        "RuntimeError: a tool call cannot run inside a Python subprocess\n", ran.stdout);
    var missing = try box.sh.exec("market.other; echo $?; market.price 1 2; echo $?; curl https://api.example.org; echo $?");
    defer missing.deinit();
    try expectEqualStrings("127\n2\n127\n", missing.stdout);
    try expectEqual(0, peer.log.items.len);
    // A narrower view loses the tool in every language.
    const bare = try box.scope(.{ .tools = &.{ "sh", "py", "fs" } });
    var narrowed = try bare.sh.exec("market.price 1; echo $?; python3 -c 'tools.market.price(1)' 2>&1 | tail -n1");
    defer narrowed.deinit();
    try expectEqualStrings("127\nRuntimeError: Unknown tool: market.price\n", narrowed.stdout);
    // The bound on a run's calls ends the script as it ends a cell.
    try expectError(error.Limit, box.sh.exec("for i in $(seq 300); do market.price $i; done"));
    // A loop between two calls spends the script's fuel, so it ends.
    const tight = try box.scope(.{ .limits = .{ .fuel = 200_000 } });
    try expectError(error.Limit, tight.sh.exec("market.price 1; while :; do :; done"));
    try expectError(error.Limit, tight.sh.exec("python3 -c 'tools.market.price(1)\nwhile True: pass'"));
}

test "network: Python and curl fetch as JavaScript does" {
    var site: Site = .{};
    defer site.sent.deinit(gpa);
    var box = try Runtime.create(gpa, io, .{
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python(), sdk.network(.{ .context = &site, .send = Site.send }) },
    });
    defer box.deinit();
    const py =
        \\import urllib.request, urllib.error
        \\with urllib.request.urlopen("https://api.example.org/hop") as r: print(r.status, r.reason, r.read())
        \\for url in ("https://api.example.org/away", "https://evil.example.org/"):
        \\    try: urllib.request.urlopen(url)
        \\    except urllib.error.URLError as e: print(e)
        \\try: urllib.request.urlopen("https://api.example.org/hop", data=b"x")
        \\except urllib.error.URLError as e: print(e)
        \\print(tools.net.fetch({"url": "https://api.example.org/price"}))
    ;
    var ran = try box.py.exec(py, .{});
    defer ran.deinit();
    try expectEqualStrings("", ran.stderr);
    try expectEqualStrings("200 OK b'21'\n<urlopen error Denied>\n<urlopen error Denied>\n" ++
        "<urlopen error only simple HTTPS GET requests are available>\n{'body': '21', 'status': 200}\n", ran.stdout);
    const sh =
        \\curl -fsSL https://api.example.org/hop; echo
        \\mkdir d; cd d; curl -s -o out https://api.example.org/price; cat out; echo
        \\curl -sS https://evil.example.org/; echo $?
        \\curl -X POST https://api.example.org/price; echo $?
    ;
    var fetched = try box.sh.exec(sh);
    defer fetched.deinit();
    try expectEqualStrings("curl: (7) Failed to fetch https://evil.example.org/: Denied\n" ++
        "curl: option -X: not supported here\n", fetched.stderr);
    try expectEqualStrings("21\n21\n7\n2\n", fetched.stdout);
    try expect(std.mem.find(u8, site.sent.items, "evil") == null);
}

test "registration: grants the named tool and nothing else" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{sdk.tool(.{
            .name = "market",
            .actions = &.{
                .{ .name = "price", .run = host.price },
                .{ .name = "echo", .run = host.echo },
                .{ .name = "refuse", .run = host.refuse },
                .{ .name = "quote", .run = sdk.action(Quote, Quote.run) },
            },
        })},
    });
    defer box.deinit();
    // A typed action parses its input before the handler runs.
    const quotes =
        \\const reasons = []
        \\for (const input of [{ symbol: 'A', units: 2 }, { symbol: 'A', units: -1 }, { units: 2 }]) {
        \\  try { reasons.push(await tools.market.quote(input)) }
        \\  catch (error) { reasons.push(error.message) }
        \\}
        \\text(JSON.stringify(reasons))
    ;
    const want = "[42,\"Invalid input: Overflow\",\"Invalid input: MissingField\"]";
    try host.expectRun(box.js, quotes, want);
    try expectEqual(1, box.capabilities.tools.len);
    try expectEqualStrings("market", box.capabilities.tools[0]);
    try host.expectRun(box.js, "text(await tools.market.price())", "21");
    try host.expectRun(box.js, "text(await tools.market.refuse().catch(e => e.message))", "Refused");
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Denied, box.js.exec("text(0); await tools.other()", .{
        .diagnostics = &diag,
    }));
    try expectEqualStrings("other", diag.tool.?);
    try host.expectText(diag.output, 0, "0");
    try expectError(error.Denied, box.scope(.{ .tools = &.{"other"} }));

    // A host call runs the action directly and keeps JSON input.
    try expectEqualStrings("21", (try box.invoke(.{ .name = "market.price" })).value);
    const echoed = try box.invoke(.{ .name = "market.echo", .input = "{\"a\":[1]}" });
    try expectEqualStrings("{\"a\":[1]}", echoed.value);
    try expectEqualStrings("null", (try box.invoke(.{ .name = "market.echo" })).value);
    try expectEqualStrings("Refused", (try box.invoke(.{ .name = "market.refuse" })).message);
    try expectError(error.Denied, box.invoke(.{ .name = "market.other" }));
    try expectError(error.Denied, box.invoke(.{ .name = "market" }));
    try expectError(error.Denied, box.invoke(.{ .name = "fs.readText", .input = "{}" }));
    try expectError(error.Denied, box.invoke(.{ .name = "js.exec", .input = "{}" }));
    try expectError(error.InvalidJson, box.invoke(.{ .name = "market.echo", .input = "[" }));
}

test "search: ranks the view's custom actions as OpenCode ranks its catalog" {
    const actions = struct {
        const slack = [_]Runtime.Action{
            .{
                .name = "post_message",
                .description = "Posts a message to a channel.",
                .schema = "{\"type\":\"object\",\"properties\":{\"channel\":{},\"text\":{}}}",
                .run = host.echo,
            },
            .{ .name = "list_users", .description = "Lists the workspace's users.", .run = host.echo },
            .{ .name = "list_user_groups", .description = "Lists user groups.", .run = host.echo },
            // Equal scores, so the shorter name ranks first against path order.
            .{ .name = "accept_invite_link", .description = "Joins a channel.", .run = host.echo },
            .{ .name = "join", .description = "Joins a channel.", .run = host.echo },
        };
        const mail = [_]Runtime.Action{
            .{
                .name = "send_message",
                .description = "Sends an email message.",
                .schema = "{\"type\":\"object\",\"properties\":{\"to\":{},\"subject\":{},\"body\":{}}}",
                .run = host.echo,
            },
            .{
                .name = "list_messages",
                .description = "Lists messages in a mailbox.",
                .schema = "{\"type\":\"object\",\"properties\":{\"folder\":{\"type\":\"string\"}}}",
                .run = host.echo,
            },
        };
        // A camel-case name counts its words for the brevity boost, as a snake-case one does.
        const crm = [_]Runtime.Action{
            .{ .name = "findContact", .description = "Finds a person.", .run = host.echo },
            .{ .name = "lookup", .description = "Finds a person.", .run = host.echo },
        };
        const terminal = [_]Runtime.Action{.{
            .name = "run",
            .description = "Runs a command.",
            .schema = "{\"type\":\"object\",\"properties\":{\"command\":{}}}",
            .run = host.echo,
        }};
    };
    var box = try Runtime.create(gpa, io, .{ .tools = &.{
        sdk.tool(.{ .name = "slack", .actions = &actions.slack }),
        sdk.tool(.{ .name = "mail", .actions = &actions.mail }),
        sdk.tool(.{ .name = "terminal", .actions = &actions.terminal }),
        sdk.tool(.{ .name = "crm", .actions = &actions.crm }),
        sdk.search(),
    } });
    defer box.deinit();
    // The orders come from OpenCode's own `rank` at c16e89ba, run on the same catalog.
    const ranked =
        \\const paths = async (q) => (await search(q)).items.map((item) => item.path.slice(6)).join(' ')
        \\const queries = ['post message', 'users', 'term', 'list', 'messages', '!!!', 'channel',
        \\  'person', 'contact']
        \\const lines = []
        \\for (const q of queries) lines.push(`${q}: ${await paths(q)}`)
        \\lines.push((await tools.search('send email')).items[0].path)
        \\const elsewhere = await search({ query: 'tools.mail.send_message', namespace: 'slack' })
        \\lines.push(elsewhere.items.map((item) => item.path).join(' '))
        \\text(lines.join('\n'))
    ;
    try host.expectRun(box.js, ranked,
        \\post message: slack.post_message mail.send_message mail.list_messages
        \\users: slack.list_users slack.list_user_groups
        \\term: terminal.run
        \\list: mail.list_messages slack.list_users slack.list_user_groups
        \\messages: mail.send_message mail.list_messages slack.post_message
        \\!!!: crm.findContact crm.lookup mail.list_messages mail.send_message slack.accept_invite_link slack.join slack.list_user_groups slack.list_users slack.post_message terminal.run
        \\channel: slack.join slack.accept_invite_link slack.post_message
        \\person: crm.lookup crm.findContact
        \\contact: crm.findContact
        \\tools.mail.send_message
        \\tools.slack.post_message
    );
    // An exact path returns its action alone, and a namespace keeps one tool's actions.
    const item =
        \\{"path":"tools.mail.list_messages","signature":"tools.mail.list_messages(input:
    ++ " { folder?: string; }): Promise<unknown>\",\"description\":\"Lists messages in a mailbox.\"}";
    var exact = try box.js.exec("return await search('tools.mail.list_messages')", .{});
    defer exact.deinit();
    try expectEqualStrings("{\"items\":[" ++ item ++ "],\"remaining\":0,\"next\":null}", exact.value.?);
    var first = try box.js.exec("return await search({ namespace: 'mail', limit: 1 })", .{});
    defer first.deinit();
    try expectEqualStrings("{\"items\":[" ++ item ++ "],\"remaining\":1,\"next\":{\"offset\":1}}", first.value.?);
    var paged = try box.js.exec(
        \\const page = await search({ query: 'list', namespace: 'slack', offset: 1 })
        \\return [page.items.map((i) => i.signature), page.remaining, page.next]
    , .{});
    defer paged.deinit();
    try expectEqualStrings(
        \\[["tools.slack.list_user_groups(input?: unknown): Promise<unknown>"],0,null]
    , paged.value.?);
    var invalid = try box.js.exec(
        \\const out = []
        \\for (const q of [42, { limit: 0 }, { limit: 51 }, { query: 'x', extra: 1 }])
        \\  out.push(await search(q).catch((e) => e.message))
        \\return out
    , .{});
    defer invalid.deinit();
    const refused = "\"Invalid search input\"";
    try expectEqualStrings("[" ++ refused ++ "," ++ refused ++ "," ++ refused ++ "," ++ refused ++ "]", invalid.value.?);

    // A view finds only the tools it grants, and without `search` the name reaches the host.
    const narrow = try box.scope(.{ .tools = &.{ "js", "mail", "search" } });
    var scoped = try narrow.js.exec("return (await search('message')).items.map((i) => i.path)", .{});
    defer scoped.deinit();
    try expectEqualStrings("[\"tools.mail.send_message\",\"tools.mail.list_messages\"]", scoped.value.?);
    const blind = try box.scope(.{ .tools = &.{ "js", "mail" } });
    try expectExecError(error.Denied, blind.js.exec("await tools.search('message')", .{}));
    const declared = try narrow.declarations(gpa);
    defer gpa.free(declared);
    try expect(std.mem.indexOf(u8, declared, "\n  search(query: string | {\n") != null);
    try expect(std.mem.indexOf(u8, declared, "};\n/** Finds tool actions") != null);
    const plain = try blind.declarations(gpa);
    defer gpa.free(plain);
    try expect(std.mem.indexOf(u8, plain, "search") == null);

    // `tools.search` cannot name both the guest's search and a custom tool.
    const own = sdk.tool(.{ .name = "search", .actions = &actions.terminal });
    try expectError(error.Unsupported, Runtime.createLite(gpa, io, .{ .tools = &.{ own, sdk.search() } }));
    try expectError(error.Unsupported, Runtime.createLite(gpa, io, .{ .tools = &.{ sdk.search(), sdk.search() } }));
    var mine = try Runtime.create(gpa, io, .{ .tools = &.{own} });
    defer mine.deinit();
    try host.expectRun(mine.js, "text(await tools.search.run(7))", "7");
}

test "declarations: declares only granted tools and refuses schemas that are not JSON" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{
            .name = "price",
            .description = "Returns a price.",
            .schema = "{\"type\":\"string\"}",
            .run = host.price,
        }},
    })} });
    defer box.deinit();
    const all = try box.declarations(gpa);
    defer gpa.free(all);
    // The defaults grant `js` and `fs` before the custom tool.
    try expect(std.mem.startsWith(u8, all, "declare const tools: {\n  js: {\n"));
    try expect(std.mem.indexOf(u8, all, "\n  };\n  fs: {\n") != null);
    const tail =
        \\  market: {
        \\    /** Returns a price. */
        \\    price(input: string): Promise<unknown>;
        \\  };
        \\};
        \\
    ;
    try expect(std.mem.endsWith(u8, all, tail));
    const view = try box.scope(.{ .tools = &.{"market"} });
    const narrow = try view.declarations(gpa);
    defer gpa.free(narrow);
    try expectEqualStrings("declare const tools: {\n" ++ tail, narrow);
    const none = try (try box.scope(.{ .tools = &.{} })).declarations(gpa);
    defer gpa.free(none);
    try expectEqualStrings("declare const tools: {};\n", none);

    const deep = comptime deep: {
        var bytes: [254]u8 = undefined;
        @memset(bytes[0..127], '[');
        @memset(bytes[127..], ']');
        const nested = bytes;
        break :deep &nested;
    };
    for ([_][]const u8{ "{", "{} x", "[" ++ deep ++ "]" }) |schema| {
        try expectError(error.Unsupported, Runtime.createLite(gpa, io, .{ .tools = &.{sdk.tool(.{
            .name = "market",
            .actions = &.{.{ .name = "price", .schema = schema, .run = host.price }},
        })} }));
    }
    // 127 nested arrays is serde_json's limit, which the renderer keeps.
    var deepest = try Runtime.createLite(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .schema = deep, .run = host.price }},
    })} });
    deepest.deinit();
    try expectError(error.Unsupported, Runtime.createLite(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "declarations",
        .actions = &.{.{ .name = "price", .run = host.price }},
    })} }));
}

test "declarations: renders each JSON Schema keyword as Codex renders a tool's arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { schema: []const u8, want: []const u8 };
    // The first four come from json_schema_types_tests.rs at openai/codex rust-v0.174.0. The
    // rest follow its rules by hand: properties in name order, one ref path expanded twice.
    const cases = [_]Case{
        .{
            .schema =
            \\{"$ref":"#/$defs/Label","enum":["A"],"$defs":{"Label":{"type":"string"}}}
            ,
            .want = "(string) & (\"A\")",
        },
        .{
            .schema =
            \\{"$ref":"#/$defs/Foo%20Bar","$defs":{"Foo Bar":{"type":"string"}}}
            ,
            .want = "string",
        },
        .{
            .schema =
            \\{"allOf":[{"$ref":"#/$defs/Choice"},{"type":"object","properties":{"value":
            \\{"type":"string"}}}],"$defs":{"Choice":{"oneOf":[{"type":"string"},
            \\{"type":"number"}]}}}
            ,
            .want = "(string | number) & { value?: string; }",
        },
        .{
            .schema =
            \\{"$defs":{"Choice":{"type":"string"}},"type":"object","properties":{"nested":
            \\{"$id":"urn:nested","$defs":{"Choice":{"type":"number"}},"type":"object",
            \\"properties":{"value":{"$ref":"#/$defs/Choice"}}}}}
            ,
            .want = "{ nested?: { value?: unknown; }; }",
        },
        .{ .schema = "{\"const\":{\"a\":[1.50,true,null,\"x\\n\\u0001\"]}}", .want =
        \\{"a":[1.50,true,null,"x\n\u0001"]}
        },
        .{ .schema = "{\"type\":[\"string\",\"null\",3]}", .want = "string | null" },
        .{
            .schema = "{\"prefixItems\":[{\"type\":\"boolean\"},{\"type\":\"integer\"}]}",
            .want = "[boolean, number]",
        },
        .{ .schema = "{\"type\":\"array\"}", .want = "unknown[]" },
        .{ .schema = "{\"items\":{\"type\":\"string\"}}", .want = "Array<string>" },
        .{
            .schema = "{\"type\":\"object\",\"additionalProperties\":{\"type\":\"number\"}}",
            .want = "{ [key: string]: number; }",
        },
        .{ .schema = "{\"type\":\"object\"}", .want = "{ [key: string]: unknown; }" },
        .{ .schema = "{\"type\":\"object\",\"additionalProperties\":false}", .want = "{}" },
        .{
            .schema =
            \\{"type":"object","properties":{"b c":{"type":"string"},"a":true,"z":false,
            \\"a":{"type":"boolean"}},"required":["z"],"additionalProperties":true}
            ,
            .want = "{ a?: boolean; \"b c\"?: string; z: never; [key: string]: unknown; }",
        },
        .{
            .schema = "{\"anyOf\":[{\"const\":1},{\"enum\":[\"x\",null]}]}",
            .want = "1 | \"x\" | null",
        },
        .{ .schema = "{\"$ref\":\"#/$defs/missing\"}", .want = "unknown" },
        .{ .schema = "{\"$ref\":\"other.json\"}", .want = "unknown" },
        .{ .schema = "{\"$ref\":\"#%zz\"}", .want = "unknown" },
        .{ .schema = "true", .want = "unknown" },
        .{ .schema = "false", .want = "never" },
        .{ .schema = "{\"type\":\"weird\"}", .want = "unknown" },
        .{ .schema = "{\"title\":\"no keyword\"}", .want = "unknown" },
        .{
            .schema =
            \\{"$defs":{"n":{"type":"object","properties":{"next":{"$ref":"#/$defs/n"}}}},
            \\"$ref":"#/$defs/n"}
            ,
            .want = "{ next?: { next?: unknown; }; }",
        },
        .{
            .schema = "{\"$ref\":\"#/$defs/a~1b~0c\",\"$defs\":{\"a/b~c\":{\"type\":\"null\"}}}",
            .want = "null",
        },
        .{
            .schema =
            \\{"$ref":"#/prefixItems/1","prefixItems":[{"type":"string"},{"type":"number"}]}
            ,
            .want = "(number) & ([string, number])",
        },
        // RFC 6901 refuses a leading zero, so `01` names no item.
        .{
            .schema =
            \\{"$ref":"#/$defs/list/01","$defs":{"list":[{"type":"string"},{"type":"number"}]}}
            ,
            .want = "unknown",
        },
        .{
            .schema =
            \\{"$ref":"#/$defs/list/1","$defs":{"list":[{"type":"string"},{"type":"number"}]}}
            ,
            .want = "number",
        },
        .{
            .schema =
            \\{"type":"object","properties":{"a":{"type":"string","description":
            \\"  first \n\n second "},"b":{"enum":[2]}},"required":["b"]}
            ,
            .want = "{\n  // first\n  // second\n  a?: string;\n  b: 2;\n}",
        },
    };
    for (cases) |case| {
        const got = try sdk.declarations.typeOf(arena, case.schema);
        try expectEqualStrings(case.want, got);
    }
    // A type past 16,000 bytes renders as unknown (Codex's hard size cap).
    const description = try arena.alloc(u8, 16_000);
    @memset(description, 'x');
    const capped = try std.mem.concat(arena, u8, &.{
        "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"string\",\"description\":\"",
        description,
        "\"}}}",
    });
    try expectEqualStrings("unknown", try sdk.declarations.typeOf(arena, capped));
    for ([_][]const u8{ "{", "{} x", "[1,]", "{\"a\" 1}" }) |schema| {
        try expectError(error.InvalidSchema, sdk.declarations.typeOf(arena, schema));
    }

    // The TypeScript and Rust hosts send their grants as JSON.
    const document =
        \\{"js":false,"fs":false,"net":[],"tools":[{"name":"music","sync":true,"actions":
        \\[{"name":"track","description":"Plays.\n\nLoud.","schema":null}]}]}
    ;
    try expectEqualStrings(
        \\declare const tools: {
        \\  music: {
        \\    /**
        \\     * Plays.
        \\     *
        \\     * Loud.
        \\     */
        \\    track(input?: unknown): unknown;
        \\  };
        \\};
        \\/** Reaches no host over HTTPS. */
        \\declare function fetch(input: string | URL | Request, init?: RequestInit): Promise<Response>;
        \\
    , try sdk.declarations.writeJson(arena, document));
    try expectEqualStrings(
        "declare const tools: {};\n",
        try sdk.declarations.writeJson(arena, "{\"net\":null}"),
    );
    for ([_][]const u8{
        "[]",
        "{\"js\":1}",
        "{\"net\":[\"\"]}",
        "{\"net\":{}}",
        "{\"tools\":[{\"actions\":[{\"name\":\"a\"}]}]}",
        "{\"tools\":[{\"name\":\"t\",\"actions\":[]}]}",
        "{\"tools\":[{\"name\":\"t\",\"actions\":[{\"name\":\"a\",\"schema\":{}}]}]}",
        "{\"tools\":[{\"name\":\"t\",\"actions\":[{\"name\":\"a\",\"schema\":\"{\"}]}]}",
        "{\"tools\":{}}",
    }) |bad| try expectError(error.InvalidSchema, sdk.declarations.writeJson(arena, bad));
}

test "scope: revokes descendants during a wait without affecting a sibling" {
    var gate: host.Gate = .{};
    var owner = try Runtime.create(gpa, io, .{
        .files = &.{.{ .path = "/work/n", .data = "A" }},
        .tools = &.{sdk.tool(.{
            .name = "job",
            .actions = &.{.{ .name = "hold", .run = host.Gate.hold, .context = &gate }},
        })},
    });
    defer owner.deinit();
    const parent = try owner.scope(.{});
    const child = try parent.scope(.{});
    const sibling = try owner.scope(.{});
    var active = try io.concurrent(Runtime.Scoped.exec, .{
        child.js, "await tools.job.hold()", .{},
    });
    defer if (active.cancel(io)) |run| {
        var owned = run;
        owned.deinit();
    } else |_| {};
    try gate.entered(io);
    parent.revoke();
    parent.revoke();
    try expectError(error.Canceled, active.await(io));
    try expect(gate.canceled.load(.monotonic));
    try expectError(error.Closed, child.scope(.{}));
    try expectExecError(error.Closed, child.js.exec("text(0)", .{}));
    try expectError(error.Closed, child.invoke(.{ .name = "job.hold" }));
    try expectError(error.Closed, child.fs.appendFile(.{ .path = "n", .data = "B" }));
    try expect(try sibling.fs.appendFile(.{ .path = "n", .data = "C" }) == .committed);
    var buf: [4]u8 = undefined;
    try expectEqualStrings("AC", try owner.fs.readFile(.{ .path = "n", .buffer = &buf }));
}

const Saved = struct {
    view: ?Runtime.View = null,
    buffer: [16]u8 = undefined,

    // Read a file through the caller's grant, then keep the view past the call.
    fn load(ctx: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Saved = @ptrCast(@alignCast(ctx.?));
        self.view = call.runtime;
        const data = call.runtime.fs.readFile(.{ .path = "data", .buffer = &self.buffer }) catch |err|
            return .{ .message = @errorName(err) };
        return .{ .value = data };
    }
};

test "scope: passes the caller's file grants only for the lifetime of the invocation" {
    var saved: Saved = .{};
    var owner = try Runtime.create(gpa, io, .{
        .files = &.{.{ .path = "/work/data", .data = "21" }},
        .tools = &.{sdk.tool(.{
            .name = "report",
            .actions = &.{.{ .name = "load", .run = Saved.load, .context = &saved }},
        })},
    });
    defer owner.deinit();
    try expectEqualStrings("21", (try owner.invoke(.{ .name = "report.load" })).value);
    const kept = saved.view.?;
    var buf: [4]u8 = undefined;
    try expectError(error.Closed, kept.fs.readFile(.{ .path = "data", .buffer = &buf }));
    try expectError(error.Closed, kept.invoke(.{ .name = "report.load" }));
    try expectError(error.Closed, kept.scope(.{}));
    try expectExecError(error.Closed, kept.js.exec("text(1)", .{}));
    kept.revoke();
    const source = "text(await tools.report.load().catch(e => e.message))";
    const without_files = try owner.scope(.{ .permissions = .{ .read = &.{}, .write = &.{} } });
    try host.expectRun(without_files.js, source, "Denied");
    const without_fs = try owner.scope(.{ .tools = &.{ "js", "report" } });
    try host.expectRun(without_fs.js, source, "Denied");
    try host.expectRun(owner.js, source, "21");
}

const Budget = struct {
    counter: host.Counter = .{},

    // Call the leaf action until the shared budget refuses, then answer the count.
    fn batch(ctx: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Budget = @ptrCast(@alignCast(ctx.?));
        for (0..300) |_| {
            _ = call.runtime.invoke(.{ .name = "leaf.tick" }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Limit => break,
                else => return .{ .message = @errorName(err) },
            };
        }
        return .{ .value = std.fmt.bufPrint(&self.counter.buffer, "{d}", .{self.counter.load()}) catch
            unreachable };
    }

    // Recurse through the action until the depth bound refuses.
    fn depth(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        if (call.id > 17) return .{ .message = "Unbounded" };
        return call.runtime.invoke(.{ .name = call.name, .id = call.id + 1 }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (err == error.Limit) return .{ .value = "16" };
            return .{ .message = @errorName(err) };
        };
    }

    // Write until the run's call budget refuses.
    fn files(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        for (0..300) |i| {
            _ = call.runtime.fs.writeFile(.{ .path = "budget", .data = "x" }) catch |err| {
                if (i == 255 and err == error.Limit) return .{ .value = "255" };
                return .{ .message = @errorName(err) };
            };
        }
        return .{ .message = "Unbounded" };
    }
};

test "scope: charges siblings and descendants against one call budget" {
    var budget: Budget = .{};
    var owner = try Runtime.create(gpa, io, .{ .tools = &.{
        sdk.tool(.{ .name = "batch", .actions = &.{
            .{ .name = "run", .run = Budget.batch, .context = &budget },
            .{ .name = "depth", .run = Budget.depth },
            .{ .name = "files", .run = Budget.files },
        } }),
        sdk.tool(.{ .name = "leaf", .actions = &.{
            .{ .name = "tick", .run = host.Counter.tick, .context = &budget.counter },
        } }),
    } });
    defer owner.deinit();
    // The outer action takes one of the 256 calls.
    try expectEqualStrings("255", (try owner.invoke(.{ .name = "batch.run" })).value);
    try expectEqualStrings("16", (try owner.invoke(.{ .name = "batch.depth" })).value);
    try expectEqualStrings("255", (try owner.invoke(.{ .name = "batch.files" })).value);
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Limited, owner.js.exec(
        \\text(await tools.batch.run())
        \\await tools.leaf.tick()
    , .{ .diagnostics = &diag }));
    try expectEqual(sdk.Limit.operations, diag.limit.?);
    try host.expectText(diag.output, 0, "510");
}

test "scope: captures registration and checks a whole batch before dispatch" {
    var counter: host.Counter = .{};
    var names = [_][]const u8{ "market", "js" };
    var owner = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = host.Counter.tick, .context = &counter }},
    })} });
    defer owner.deinit();
    const view = try owner.scope(.{ .tools = &names });
    names[0] = "js";
    try expectEqual(1, view.capabilities.tools.len);
    try expect(view.capabilities.permissions == null);
    try host.expectRun(view.js, "text(2 * await tools.market.price())", "2");
    const bare = try view.scope(.{ .tools = &.{"js"} });
    try expectEqual(0, bare.capabilities.tools.len);
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Denied, bare.js.exec("await tools.market.price()", .{
        .diagnostics = &diag,
    }));
    try expectEqualStrings("market.price", diag.tool.?);
    try expectExecError(error.Denied, view.js.exec(
        "await Promise.all([tools.market.price(), tools.market.hidden()])",
        .{ .diagnostics = &diag },
    ));
    try expectEqualStrings("market.hidden", diag.tool.?);
    const source = "await tools.market.price()";
    try expectExecError(error.Denied, bare.js.exec(source, .{ .tools = &.{ "js", "market" } }));
    try expectExecError(error.Denied, view.js.exec(source, .{ .tools = &.{} }));
    const disabled = try view.scope(.{ .tools = &.{} });
    try expectEqual(0, disabled.capabilities.languages.len);
    try expectError(error.Denied, disabled.scope(.{ .tools = &.{"js"} }));
    try expectError(error.Unsupported, view.scope(.{ .tools = &.{ "js", "js" } }));
    try expectError(error.Unsupported, view.scope(.{ .tools = &.{""} }));
    try expectExecError(error.Denied, disabled.js.exec(source, .{}));
    try expectEqual(1, counter.load());
}

test "scope: narrows limits and roots, never widens them" {
    var owner = try Runtime.create(gpa, io, .{
        .limits = .{ .fuel = 100_000 },
        .files = &.{.{ .path = "/work/src/x", .data = "A" }},
    });
    defer owner.deinit();
    try expectEqual(100_000, owner.capabilities.limits.fuel);
    const cases = [_]@FieldType(Runtime.Scope, "limits"){
        .{ .fuel = 0 },
        .{ .fuel = 100_001 },
        .{ .memory_bytes = (2 << 20) - 1 },
        .{ .memory_bytes = (64 << 20) + 1 },
    };
    for (cases) |limits| try expectError(error.Limit, owner.scope(.{ .limits = limits }));
    const view = try owner.scope(.{
        .cwd = "/work/src",
        .permissions = .{ .read = &.{"/work/src"}, .write = &.{} },
        .limits = .{ .memory_bytes = 2 << 20 },
    });
    try expectEqualStrings("/work/src", view.capabilities.cwd.?);
    try expectEqual(0, view.capabilities.permissions.?.write.len);
    try expectError(error.Denied, view.scope(.{ .permissions = .{ .read = &.{"/work"} } }));
    try expectError(error.Limit, view.scope(.{ .limits = .{ .memory_bytes = 3 << 20 } }));
    const js = try owner.scope(.{ .tools = &.{"js"} });
    try expectError(error.Denied, js.scope(.{ .cwd = "/work" }));
    try expectError(error.InvalidPath, owner.scope(.{ .permissions = .{ .read = &.{""} } }));
    var buf: [2]u8 = undefined;
    try expectEqualStrings("A", try view.fs.readFile(.{ .path = "x", .buffer = &buf }));
    try expectError(error.Denied, view.fs.writeFile(.{ .path = "y", .data = "" }));
}

test "scope: holds revoked action slots until each callback settles" {
    var slots: Slots = .{};
    var owner = try Runtime.createLite(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "jobs",
        .actions = &.{
            .{ .name = "wait", .run = Slots.wait, .context = &slots },
            .{ .name = "ping", .run = host.price },
        },
    })} });
    defer owner.deinit();
    const branch = try owner.scope(.{});
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (0..256) |_| try group.concurrent(io, Slots.start, .{ &slots, branch });
    try slots.ready.waitTimeout(io, host.timeout);
    branch.revoke();
    try expectError(error.Limit, owner.invoke(.{ .name = "jobs.ping" }));
    slots.release.set(io);
    try group.await(io);
    try expectEqual(256, slots.closed.load(.monotonic));
    try expectEqualStrings("21", (try owner.invoke(.{ .name = "jobs.ping" })).value);
}

const Slots = struct {
    ready: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    waiting: std.atomic.Value(u32) = .init(0),
    closed: std.atomic.Value(u32) = .init(0),

    fn wait(ctx: ?*anyopaque, io_: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Slots = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(call.name.len != 0);
        if (self.waiting.fetchAdd(1, .monotonic) == 255) self.ready.set(io_);
        try self.release.wait(io_);
        return .{ .value = "1" };
    }

    fn start(self: *Slots, view: Runtime.View) std.Io.Cancelable!void {
        std.debug.assert(view.capabilities.tools.len == 1);
        _ = view.invoke(.{ .name = "jobs.wait" }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => _ = self.closed.fetchAdd(1, .monotonic),
            else => {},
        };
    }
};

test "exec: each run starts with fresh globals and fires timers" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    const source = "text([typeof x, Date.now() > 1.7e12, performance.now() < 1e4]); globalThis.x = 1";
    for (0..2) |_| try host.expectRun(box.js, source, "[\"undefined\",true,true]");
    // A fresh run and its nested run fire timers. The run ends once no promise remains pending,
    // so the 60 s timer never prints, however slow the host runs, as under kcov.
    const timers =
        \\setTimeout(() => text('late'), 60_000)
        \\await new Promise((resolve) => setTimeout(resolve, 1))
        \\const child = await tools.js.exec(
        \\  "await new Promise((resolve) => setTimeout(resolve, 1)); text('nested')")
        \\text('fired:' + (child.output[0]?.text ?? child.limit))
    ;
    try host.expectRun(box.js, timers, "fired:nested");
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Denied, box.js.exec(
        "text(1); await tools.market.price()",
        .{ .diagnostics = &diag },
    ));
    try expectEqualStrings("market.price", diag.tool.?);
    try host.expectText(diag.output, 0, "1");
    // A later stop replaces the details of an earlier one.
    try expectExecError(error.Failed, box.js.exec("throw new TypeError('bad')", .{
        .diagnostics = &diag,
    }));
    try expect(diag.tool == null);
    try expectEqual(0, diag.output.len);
    try expectEqualStrings("TypeError: bad", diag.failure.?.message);
    try expect(std.mem.indexOf(u8, diag.failure.?.stack.?, "\n    at ") != null);
}

const fixed = struct {
    fn wall(_: ?*anyopaque) f64 {
        return 111;
    }
    fn monotonic(_: ?*anyopaque) f64 {
        return 22;
    }
    fn number(_: ?*anyopaque) f64 {
        return 0.25;
    }
    fn bytes(_: ?*anyopaque, out: []u8) bool {
        @memset(out, 17);
        return true;
    }
    fn counting(_: ?*anyopaque, out: []u8) bool {
        std.debug.assert(out.len != 0);
        for (out, 0..) |*byte, i| byte.* = @intCast(i % 255 + 1);
        return true;
    }
    fn broken(_: ?*anyopaque, out: []u8) bool {
        std.debug.assert(out.len != 0);
        return false;
    }
};

test "exec: every run reads the runtime clock and random sources" {
    var box = try Runtime.create(gpa, io, .{
        .clock = .{ .wall = fixed.wall, .monotonic = fixed.monotonic },
        .random = .{ .number = fixed.number, .bytes = fixed.bytes },
    });
    defer box.deinit();
    const source = "text([Date.now(), new Date().getTime(), performance.now(), Math.random()])";
    const want = "[111,111,0,0.25]";
    try host.expectRun(box.js, source, want);
    var cell = try box.js.spawn(source, .{});
    defer cell.deinit();
    try host.expectEvent(cell.state().events, 0, want);
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var turn = try session.exec(source, .{});
    defer turn.deinit();
    try host.expectOnly(turn, want);
    const nested = "const child = await tools.js.exec(" ++
        "'text([Date.now(), Math.random()])'); text(child.output[0]?.text ?? child.limit)";
    try host.expectRun(box.js, nested, "[111,0.25]");
    // Without a number source, bytes 1..8 split as little-endian 0x04030201 >> 5 and
    // 0x08070605 >> 6, over 2^53.
    var drawn = try Runtime.create(gpa, io, .{ .random = .{ .bytes = fixed.counting } });
    defer drawn.deinit();
    try host.expectRun(drawn.js, "text(Math.random())", "0.015670895810106167");
    if (!config.node) return;
    // Web crypto reads the random source's bytes. A failed draw throws in the guest.
    const draw = "text(crypto.getRandomValues(new Uint8Array(2)).join())";
    try host.expectRun(box.js, draw, "17,17");
    var broken = try Runtime.create(gpa, io, .{
        .random = .{ .bytes = fixed.broken },
    });
    defer broken.deinit();
    const guarded = "try { crypto.getRandomValues(new Uint8Array(1)) } catch { text('invalid') }";
    try host.expectRun(broken.js, guarded, "invalid");
    // A failed draw for a number reads as 0.
    try host.expectRun(broken.js, "text(Math.random())", "0");
    var entropy = try Runtime.create(gpa, io, .{});
    defer entropy.deinit();
    try host.expectRun(entropy.js, "text(require('node:crypto').randomBytes(4).length)", "4");
}

test "exec: distinguishes guest exceptions from real fuel and heap limits" {
    var box = try Runtime.create(gpa, io, .{ .limits = .{ .fuel = 100_000 } });
    defer box.deinit();
    // The Intl realm alone exceeds the 2 MiB floor of a scope.
    const heap: u32 = if (config.intl) 64 << 20 else 2 << 20;
    const view = try box.scope(.{ .limits = .{ .memory_bytes = heap } });
    const bad = [_]@FieldType(Runtime.Exec, "limits"){
        .{ .fuel = 0 },
        .{ .fuel = 100_001 },
        .{ .memory_bytes = (2 << 20) - 1 },
        .{ .memory_bytes = heap + 1 },
    };
    for (bad) |limits| try expectExecError(error.Limit, view.js.exec("text(1)", .{ .limits = limits }));
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    // A guest exception that imitates a limit message stays a failure with its own text.
    try expectExecError(error.Failed, view.js.exec("throw 'the cell ran past its step budget'", .{
        .diagnostics = &diag,
    }));
    try expectEqualStrings("the cell ran past its step budget", diag.failure.?.message);
    try expect(diag.failure.?.stack == null);
    try expect(diag.limit == null);
    for ([_]u64{ 1, 21_000 }) |fuel| {
        try expectExecError(error.Limited, view.js.exec("for(;;){}", .{
            .limits = .{ .fuel = fuel },
            .diagnostics = &diag,
        }));
        try expectEqual(sdk.Limit.fuel, diag.limit.?);
    }
    try expectExecError(error.Limited, view.js.exec(
        "text(0); let a=[]; for(;;) a.push(new Array(1000).fill(100))",
        .{ .diagnostics = &diag },
    ));
    try expectEqual(sdk.Limit.memory_bytes, diag.limit.?);
    try host.expectText(diag.output, 0, "0");
    // A cell budget never rounds to unlimited.
    var small = try Runtime.create(gpa, io, .{ .limits = .{ .fuel = 19_999 } });
    defer small.deinit();
    try host.expectRun(small.js, "text(42)", "42");
    try expectError(error.Limit, small.js.spawn("text(42)", .{}));
    try expectError(error.Limit, small.js.session.create(.{}));
    var enough = try Runtime.create(gpa, io, .{ .limits = .{ .fuel = 20_000 } });
    defer enough.deinit();
    var cell = try enough.js.spawn("text(42)", .{});
    defer cell.deinit();
    try expectEqual(sdk.Status.ok, cell.state().status);
}

test "exec: every small fuel budget ends ok or with the fuel limit" {
    // The prelude records a call in its list and then in the event order. A stop between the
    // two, at 528 fuel on the default image, failed with InvalidReport. A stop in the binding
    // of the image's host, from 17 to 22 fuel, failed with "runtime initialization failed".
    var box = try Runtime.create(gpa, io, .{ .tools = &.{
        sdk.javascript(.{}),
        sdk.tool(.{ .name = "market", .actions = &.{.{ .name = "price", .run = host.price }} }),
    } });
    defer box.deinit();
    const source =
        \\const [a, b] = await Promise.all([tools.market.price(1), tools.market.price(2)])
        \\text(a + b)
    ;
    var limited: u32 = 0;
    for (1..2_001) |fuel| {
        if (box.js.exec(source, .{ .limits = .{ .fuel = fuel } })) |run| {
            var finished = run;
            defer finished.deinit();
            try host.expectOnly(finished, "42");
        } else |err| {
            try expectEqual(error.Limited, err);
            limited += 1;
        }
    }
    try expect(limited > 0);
    try expect(limited < 2_000);
}

test "exec: stops at the cumulative action limit before dispatching a partial batch" {
    var counter: host.Counter = .{};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "counter",
        .actions = &.{.{ .name = "next", .run = host.Counter.tick, .context = &counter }},
    })} });
    defer box.deinit();
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Limited, box.js.exec(
        "text(1); await Promise.all(Array.from({length: 257}, () => tools.counter.next()))",
        .{ .diagnostics = &diag },
    ));
    try expectEqual(sdk.Limit.operations, diag.limit.?);
    try host.expectText(diag.output, 0, "1");
    try expectEqual(0, counter.load());
    try host.expectRun(box.js, "text((await Promise.all(Array.from({length: 256}, " ++
        "() => tools.counter.next()))).length)", "256");
    try expectEqual(256, counter.load());
    try expectExecError(error.Limited, box.js.exec(
        \\for (let i = 0; i < 255; i++) await tools.counter.next()
        \\text('before')
        \\await Promise.all([tools.counter.next(), tools.counter.next()])
    , .{ .diagnostics = &diag }));
    try host.expectText(diag.output, 0, "before");
    try expectEqual(511, counter.load());
}

test "exec: runs nested guests through the guest wire and validates their options" {
    var counter: host.Counter = .{};
    var box = try Runtime.create(gpa, io, .{
        .files = &.{.{ .path = "/work/a", .data = "ok" }},
        .tools = &.{sdk.tool(.{
            .name = "counter",
            .actions = &.{.{ .name = "tick", .run = host.Counter.tick, .context = &counter }},
        })},
    });
    defer box.deinit();
    const child = "text(typeof globalThis.outer); text((await tools.fs.readText({path:'a'})).text)";
    const receipt = "{\"status\":\"ok\",\"output\":[{\"type\":\"text\",\"text\":\"undefined\"}," ++
        "{\"type\":\"text\",\"text\":\"ok\"}],\"logs\":[],\"stored\":{}}";
    const source = "globalThis.outer = 1; text(JSON.stringify(await tools.js.exec(" ++
        "\"" ++ child ++ "\")))";
    try host.expectRun(box.js, source, receipt);
    // Parent and child share the frozen image, so a nested Intl realm fits the 64 MiB tree.
    const value = "text(JSON.stringify(await tools.js.exec('2*21')))";
    try host.expectRun(box.js, value, "{\"status\":\"ok\",\"output\":[],\"logs\":[],\"stored\":{},\"value\":42}");
    const denied = "{\"status\":\"denied\",\"tool\":\"fs.readText\",\"output\":[{\"type\":" ++
        "\"text\",\"text\":\"undefined\"}],\"logs\":[],\"stored\":{}}";
    const narrow = "text(JSON.stringify(await tools.js.exec(\"" ++ child ++ "\", {tools: ['js']})))";
    try host.expectRun(box.js, narrow, denied);
    const limited = "text(JSON.stringify(await tools.js.exec('for(;;){}', {limits: {fuel: 1}})))";
    try host.expectRun(box.js, limited, "{\"status\":\"limited\",\"limit\":\"fuel\",\"output\":[],\"logs\":[],\"stored\":{}}");
    const memory = "text((await tools.js.exec('text(1)', {limits: {memoryBytes: 2097152}})).status)";
    // A child's own heap holds its whole image, and the Intl realm alone exceeds 2 MiB.
    try host.expectRun(box.js, memory, if (config.intl) "limited" else "ok");
    const failed = "text(JSON.stringify(await tools.js.exec('throw 1')))";
    try host.expectRun(box.js, failed, "{\"status\":\"failed\",\"error\":{\"message\":\"1\"},\"output\":[],\"logs\":[],\"stored\":{}}");
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    // Each invalid request stops the batch before a sibling runs.
    for ([_][]const u8{
        "{limits: {fuel: 0}}",           "{limits: {fuel: '1'}}", "{tools: [42]}",
        "{tools: 'js'}",                 "{limits: []}",          "{limits: {heap: 1}}",
        "{limits: {memoryBytes: 1e12}}", "{signal: 1}",
    }) |options| {
        const batch = try gpa.print("await Promise.all([tools.counter.tick(), " ++
            "tools.js.exec('', {s})])", .{options});
        defer gpa.free(batch);
        try expectExecError(error.Failed, box.js.exec(batch, .{ .diagnostics = &diag }));
        try expectEqualStrings("Invalid js.exec request.", diag.failure.?.message);
    }
    try expectExecError(error.Failed, box.js.exec("await tools.js.exec(1)", .{}));
    try expectExecError(error.Denied, box.js.exec("await tools.js.exec('', {tools: ['jobs']})", .{
        .diagnostics = &diag,
    }));
    try expectEqualStrings("js.exec", diag.tool.?);
    const many = "await tools.js.exec('', {tools: ['js', 'fs', 'counter', 'x']})";
    try expectExecError(error.Denied, box.js.exec(many, .{}));
    try expectExecError(error.Denied, box.js.exec("await tools.js.exec('', {tools: ['fs']})", .{}));
    try expectEqual(0, counter.load());
}

test "exec: nests guests on a setup image within the default memory" {
    // The image's code and strings stay shared, so a nested realm fits the 64 MiB tree on Intl.
    // A tagged template's site is an object constant, which keeps its code mutable.
    const hello = "globalThis.hello = () => String.raw`Hallo`;";
    const money = "globalThis.money = new Intl.NumberFormat('de-DE', { currency: 'EUR' });";
    const script = if (config.intl) hello ++ money else hello;
    const image = try sdk.images.build(gpa, .{ .scripts = &.{script} });
    defer gpa.free(image);
    // The host's bytes start 4 bytes past an alignment, as an arena copy does on wasm32.
    const shifted = try gpa.alloc(u8, image.len + 4);
    defer gpa.free(shifted);
    @memcpy(shifted[4..], image);
    const tool = sdk.javascript(.{ .image = shifted[4..] });
    var box = try Runtime.create(gpa, io, .{ .tools = &.{tool} });
    defer box.deinit();
    const value = "text(hello() + JSON.stringify(await tools.js.exec('2*21')))";
    try host.expectRun(box.js, value, "Hallo{\"status\":\"ok\",\"output\":[],\"logs\":[],\"stored\":{},\"value\":42}");
}

const Bridge = struct {
    buffer: [256]u8 = undefined,

    // Run fresh JavaScript through the caller's view and answer its first text or its stop.
    fn enter(ctx: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        var diag = sdk.Diagnostics.init(testing.allocator);
        defer diag.deinit();
        var run = call.runtime.js.exec(call.input[1 .. call.input.len - 1], .{
            .diagnostics = &diag,
            .context = "{\"n\":1}",
        }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            const name = if (diag.limit) |limit| @tagName(limit) else @errorName(err);
            return .{ .value = std.fmt.bufPrint(&self.buffer, "\"{s}\"", .{name}) catch unreachable };
        };
        defer run.deinit();
        const first = if (run.output.len == 0) "" else run.output[0].text;
        return .{ .value = std.fmt.bufPrint(&self.buffer, "\"{s}\"", .{first}) catch unreachable };
    }
};

test "exec: charges every nested action level, including calls back into JavaScript" {
    var bridge: Bridge = .{};
    var box = try Runtime.create(gpa, io, .{ .limits = .{ .fuel = 20_000_000 }, .tools = &.{sdk.tool(.{
        .name = "bridge",
        .actions = &.{.{ .name = "enter", .run = Bridge.enter, .context = &bridge }},
    })} });
    defer box.deinit();
    const child = "\"import * as cell from 'zembed:cell'; text(cell.context.n + 41)\"";
    try expectEqualStrings("\"42\"", (try box.invoke(.{ .name = "bridge.enter", .input = child })).value);
    const loop = "\"for(;;){}\"";
    try expectEqualStrings("\"fuel\"", (try box.invoke(.{ .name = "bridge.enter", .input = loop })).value);
    const failed = "\"throw 1\"";
    try expectEqualStrings("\"Failed\"", (try box.invoke(.{ .name = "bridge.enter", .input = failed })).value);
    // Each level of guest and handler takes one level of depth.
    const deep = "text(await tools.bridge.enter('text(await tools.bridge.enter(\\'text(7)\\'))'))";
    // Three realms share their frozen image, so three Intl realms fit the 64 MiB tree.
    try host.expectRun(box.js, deep, "7");
}

test "exec: bounds output across reports and keeps messages out of the result" {
    // The Intl realm and 16 MiB of text exceed the 64 MiB heap before the output bound.
    if (config.intl) return error.SkipZigTest;
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "t",
        .actions = &.{.{ .name = "echo", .run = host.echo }},
    })} });
    defer box.deinit();
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    // One report past 16 MiB stops the run without its output.
    try expectExecError(error.Limited, box.js.exec(
        "text('a'); for (let i = 0; i < 17; i++) text('x'.repeat(1048576))",
        .{ .diagnostics = &diag },
    ));
    try expectEqual(sdk.Limit.output_bytes, diag.limit.?);
    try expectEqual(0, diag.output.len);
    // Across reports, the run keeps the output before the item that crosses the bound.
    try expectExecError(error.Limited, box.js.exec(
        "for (let i = 0; i < 17; i++) { text('x'.repeat(1048576)); await tools.t.echo(i) }",
        .{ .diagnostics = &diag },
    ));
    try expectEqual(sdk.Limit.output_bytes, diag.limit.?);
    try expectEqual(16, diag.output.len);
    try expectExecError(error.Limited, box.js.exec(
        "import * as cell from 'zembed:cell'\n" ++
            "for (let i = 0; i < 17; i++) { cell.emit('x'.repeat(1048576)); await tools.t.echo(i) }",
        .{ .diagnostics = &diag },
    ));
    try expectEqual(sdk.Limit.output_bytes, diag.limit.?);
    var log: host.Log = .{};
    var run = try box.js.exec(
        \\import * as cell from 'zembed:cell'
        \\cell.emit('done', cell.context)
        \\image('data:image/png;base64,QQ==', 'low')
        \\text('ok')
    , .{ .context = "[1]", .on_event = host.Log.hook, .event_context = &log });
    defer run.deinit();
    try expectEqualStrings("mio", log.written());
    try expectEqual(2, run.output.len);
    try expectEqualStrings("data:image/png;base64,QQ==", run.output[0].image.data_url);
    try expectEqualStrings("low", run.output[0].image.detail);
    try host.expectText(run.output, 1, "ok");
    const large: [(1 << 20) + 1]u8 = @splat('1');
    try expectExecError(error.Limit, box.js.exec("text(1)", .{ .context = &large }));
    try expectExecError(error.InvalidJson, box.js.exec("text(1)", .{ .context = "{" }));
}

test "exec: returns a top-level return's value, or else the last expression's" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "t",
        .actions = &.{.{ .name = "echo", .run = host.echo }},
    })} });
    defer box.deinit();
    // Each value is JSON text written by hand. Null marks a run with no value.
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "6 * 7", "42" },
        .{ "const n = await tools.t.echo(41); n + 1", "42" },
        .{ "if (true) { return { a: [1, 'b'] } } text('never')", "{\"a\":[1,\"b\"]}" },
        // Only the last top-level statement counts, and an assignment sets no value.
        .{ "for (const i of [1, 2]) i * 10", null },
        .{ "6 * 7; const later = 1", null },
        .{ "let x; x = 6 * 7", null },
        .{ "let x; x += 42", null },
        .{ "let a; [a] = [42]", null },
        .{ "let x = 0; x = 6, x * 7", "42" },
        .{ "let x = 42; x === 42", "true" },
        .{ "x: 42", null },
        .{ "const p = Promise.resolve(42); p", "42" },
        .{ "text(1)", null },
        .{ "globalThis.f = () => 1", null },
        .{ "exit(); 5", null },
        .{ "return", null },
    };
    for (cases) |case| {
        var run = try box.js.exec(case[0], .{});
        defer run.deinit();
        if (case[1]) |want| try expectEqualStrings(want, run.value.?) else try expect(run.value == null);
    }
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    // A value JSON refuses fails the run and keeps the output before it.
    try expectExecError(error.Failed, box.js.exec("text('a'); 10n", .{ .diagnostics = &diag }));
    try expectEqualStrings(
        "TypeError: Unable to return the value. Only plain serializable values can be returned.",
        diag.failure.?.message,
    );
    try host.expectText(diag.output, 0, "a");
    // The value shares the 16 MiB output budget. After 15 MiB of text, a string of n bytes
    // takes n + 2 for its quotes: 1,048,574 fits exactly and 1,048,575 does not.
    const fill = "for (let i = 0; i < 15; i++) { text('x'.repeat(1048576)); await tools.t.echo(i) }\n";
    var fits = try box.js.exec(fill ++ "'x'.repeat(1048574)", .{});
    defer fits.deinit();
    try expectEqual(1048576, fits.value.?.len);
    try expectExecError(error.Limited, box.js.exec(fill ++ "'x'.repeat(1048575)", .{
        .diagnostics = &diag,
    }));
    try expectEqual(sdk.Limit.output_bytes, diag.limit.?);
    try expectEqual(15, diag.output.len);
    // A nested run's value reaches its parent as JSON.
    try host.expectRun(box.js, "const c = await tools.js.exec('[6 * 7]'); text(c.value[0])", "42");
}

test "exec: reports Codex's output helpers, notices and console lines in order" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var log: host.Log = .{};
    var run = try box.js.exec(
        \\console.log('a', 1, { b: 2 })
        \\notify('busy')
        \\audio({ type: 'audio', data: 'AA', mimeType: 'audio/wav' })
        \\generatedImage({ image_url: 'data:image/png;base64,QQ==', output_hint: 'saved' })
        \\content([{ type: 'text', text: 't' }, { type: 'audio', data: 'data:audio/wav;base64,AA' }])
        \\console.error(new TypeError('bad'))
    , .{ .on_event = host.Log.hook, .event_context = &log });
    defer run.deinit();
    try expectEqualStrings("lnaiooal", log.written());
    try expectEqual(5, run.output.len);
    try expectEqualStrings("data:audio/wav;base64,AA", run.output[0].audio.data_url);
    try expectEqualStrings("high", run.output[1].image.detail);
    try host.expectText(run.output, 2, "saved");
    try host.expectText(run.output, 3, "t");
    try expectEqualStrings("data:audio/wav;base64,AA", run.output[4].audio.data_url);
    try expectEqual(2, run.logs.len);
    try expectEqual(sdk.Log.Level.log, run.logs[0].level);
    try expectEqualStrings("a 1 {\"b\":2}", run.logs[0].text);
    try expectEqual(sdk.Log.Level.@"error", run.logs[1].level);
    try expectEqualStrings("TypeError: bad\n    at <anonymous> (<cell>:6:19)", run.logs[1].text);
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    const refused = [_][2][]const u8{
        .{ "audio('https://x')", "TypeError: Tool call failed: invalid audio output. Pass a base64 data URI instead" },
        .{ "notify('  ')", "TypeError: notify expects non-empty text" },
        .{ "content({ type: 'resource_link' })", "TypeError: content expects one MCP ContentBlock" },
        .{ "generatedImage({ image_url: 'data:,', output_hint: 1 })", "TypeError: generatedImage output_hint must be a string when provided" },
    };
    for (refused) |case| {
        try expectExecError(error.Failed, box.js.exec(case[0], .{ .diagnostics = &diag }));
        try expectEqualStrings(case[1], diag.failure.?.message);
    }
}

test "exec: lets the host cancel a CPU-bound guest and a tool that never answers" {
    var gate: host.Gate = .{};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "gate",
        .actions = &.{.{ .name = "hold", .run = host.Gate.hold, .context = &gate }},
    })} });
    defer box.deinit();
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Failed, box.js.exec("throw 1", .{ .diagnostics = &diag }));
    var spin = try io.concurrent(Runtime.JavaScript.exec, .{
        box.js, "for(;;){}", Runtime.Exec{ .diagnostics = &diag },
    });
    try expectError(error.Canceled, spin.cancel(io));
    // Caller cancellation leaves the previous diagnostics unchanged.
    try expectEqualStrings("1", diag.failure.?.message);
    var wait = try io.concurrent(Runtime.JavaScript.exec, .{
        box.js, "await tools.gate.hold()", Runtime.Exec{},
    });
    try gate.entered(io);
    try expectError(error.Canceled, wait.cancel(io));
    try expect(gate.canceled.load(.monotonic));
    try host.expectRun(box.js, "text(1)", "1");
}

test "close: invalidates views, sessions and suspended cells" {
    var gate: host.Gate = .{};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "gate",
        .actions = &.{.{ .name = "hold", .run = host.Gate.hold, .context = &gate }},
    })} });
    defer box.deinit();
    const view = try box.scope(.{});
    var cell = try box.js.spawn("await tools.wait()", .{});
    defer cell.deinit();
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var turn = try session.spawn("await tools.wait()", .{});
    defer turn.deinit();
    var active = try io.concurrent(Runtime.JavaScript.exec, .{
        box.js, "await tools.gate.hold()", Runtime.Exec{},
    });
    defer if (active.cancel(io)) |run| {
        var owned = run;
        owned.deinit();
    } else |_| {};
    try gate.entered(io);
    box.close();
    box.close();
    try expectError(error.Canceled, active.await(io));
    try expectExecError(error.Closed, view.js.exec("text(1)", .{}));
    try expectError(error.Closed, view.scope(.{}));
    try expectError(error.Closed, box.js.spawn("text(1)", .{}));
    try expectError(error.Closed, box.js.session.create(.{}));
    try expectError(error.Closed, box.js.restore(""));
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    try expectError(error.WriteFailed, cell.snapshot(&bytes.writer));
    try expectError(error.WriteFailed, session.snapshot(&bytes.writer));
    try expectError(error.Closed, cell.resolve(.{ .id = 1 }));
    try expectError(error.Closed, cell.proceed());
    try expectError(error.Closed, turn.resolve(.{ .id = 1 }));
    try expectError(error.Closed, session.on(.all, null, ignore));
    try expectError(error.Closed, session.spawn("text(1)", .{}));
    var buf: [1]u8 = undefined;
    try expectError(error.Closed, box.fs.readFile(.{ .path = "x", .buffer = &buf }));
    try expectError(error.Closed, box.invoke(.{ .name = "gate.hold" }));
}

fn ignore(_: ?*anyopaque, _: sdk.Event) void {}

fn snapshotOf(cell: *sdk.Cell, bytes: *std.Io.Writer.Allocating) !void {
    bytes.clearRetainingCapacity();
    try cell.snapshot(&bytes.writer);
    try expect(bytes.written().len != 0);
}

test "manual scripts: pipe, substitution, conditional and append across a checkpoint" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.sh(), sdk.fs(.{}) } });
    defer box.deinit();
    const source =
        \\echo once >> notes
        \\cargo test 2>&1 | tail -2
        \\out=$(git-lfs pull); echo "$out"
        \\npm test || echo failed
        \\cat notes
    ;
    const seed: sdk.Deterministic = .{ .seed = 7, .started_at = 0 };
    var cell = try box.sh.spawn(source, .{ .deterministic = seed });
    defer cell.deinit();
    const first = (try cell.next()).?.pending[0];
    try expectEqualStrings("sh.command", first.tool);
    try expect(std.mem.containsAtLeast(u8, first.input, 1, "[\"cargo\",\"test\"]"));
    try expectError(error.InvalidJson, cell.resolve(.{ .id = first.id, .value = "1" }));
    try cell.resolve(.{ .id = first.id, .value =
        \\{"status":1,"stdout":"last\n","stderr":"skip\nerror\n"}
    });
    const second = (try cell.next()).?.pending[0];
    try expect(second.id != first.id);
    const saved = try cell.checkpoint();
    defer gpa.free(saved);
    var resumed = try box.sh.restoreCheckpoint(saved, &.{});
    defer resumed.deinit();
    const again = (try resumed.next()).?.pending[0];
    try expectEqualStrings(second.input, again.input);
    try resumed.resolve(.{ .id = again.id, .value = "{\"status\":0,\"stdout\":\"pulled\\n\"}" });
    const third = (try resumed.next()).?.pending[0];
    try resumed.resolve(.{ .id = third.id, .value = "{\"status\":42}" });
    try expect(try resumed.next() == null);
    var result = try resumed.result(null);
    defer result.deinit();
    try expectEqualStrings(
        \\{"exitCode":0,"stderr":"","stdout":"error\nlast\npulled\nfailed\nonce\n"}
    , result.value.?);
    var answers = resumed.takeAnswers();
    defer answers.deinit();
    var replay = try box.sh.spawn(source, .{ .deterministic = seed, .answers = answers.items, .id = "replay-1" });
    defer replay.deinit();
    try expect(try replay.next() == null);
    try expectEqualStrings(result.value.?, replay.state().value.?);
    try expectError(error.Diverged, box.sh.spawn("echo twice >> notes", .{
        .deterministic = seed,
        .answers = answers.items,
        .id = "replay-1",
    }));
    try expectScript(box.sh, "cat notes", 0, "once\n", "");
}

test "manual scripts: a listed command goes to the host though the runtime has it" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{}), sdk.sh(), sdk.python() },
        .files = &.{.{ .path = "/work/log", .data = "here\n" }},
    });
    defer box.deinit();
    const names: []const []const u8 = &.{ "grep", "python3" };
    // A pipe, `xargs` and an assignment reach the host, and `cat` and `wc` stay here. The second
    // command runs after a restore, which keeps the list.
    const source = "cat log | grep x | wc -l; echo a | xargs python3 -c 'print(1)'; X=1 grep y";
    var cell = try box.sh.spawn(source, .{ .host_commands = names });
    defer cell.deinit();
    const first = (try cell.next()).?.pending[0];
    try expectEqualStrings("sh.command", first.tool);
    try expect(std.mem.containsAtLeast(u8, first.input, 1, "{\"argv\":[\"grep\",\"x\"]"));
    try expect(std.mem.containsAtLeast(u8, first.input, 1, "\"stdin\":\"here\\n\""));
    const saved = try cell.checkpoint();
    defer gpa.free(saved);
    var resumed = try box.sh.restoreCheckpoint(saved, &.{});
    defer resumed.deinit();
    const again = (try resumed.next()).?.pending[0];
    try resumed.resolve(.{ .id = again.id, .value = "{\"status\":0,\"stdout\":\"p\\nq\\n\"}" });
    const second = (try resumed.next()).?.pending[0];
    try expect(std.mem.containsAtLeast(u8, second.input, 1, "[\"python3\",\"-c\",\"print(1)\",\"a\"]"));
    try resumed.resolve(.{ .id = second.id, .value = "{\"status\":0,\"stdout\":\"far\\n\"}" });
    const third = (try resumed.next()).?.pending[0];
    try expect(std.mem.containsAtLeast(u8, third.input, 1, "\"X\":\"1\""));
    try resumed.resolve(.{ .id = third.id, .value = "{\"status\":1}" });
    try expect(try resumed.next() == null);
    var result = try resumed.result(null);
    defer result.deinit();
    try expectEqualStrings("{\"exitCode\":1,\"stderr\":\"\",\"stdout\":\"2\\nfar\\n\"}", result.value.?);
    // A function of the script, a builtin and `sh` come first, and an unlisted run keeps `grep`.
    var own = try box.sh.spawn("grep() { echo mine; }; grep x; echo hi; sh -c 'echo in'", .{
        .host_commands = &.{ "grep", "echo", "sh" },
    });
    defer own.deinit();
    try expect(try own.next() == null);
    try expectEqualStrings("{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"mine\\nhi\\nin\\n\"}", own.state().value.?);
    try expectScript(box.sh, "grep -c here log", 0, "1\n", "");
    // Both sides of the bound, and Python, which runs no commands.
    const many: [65][]const u8 = @splat("grep");
    var full = try box.sh.spawn("true", .{ .host_commands = many[0..64] });
    full.deinit();
    try expectError(error.Unsupported, box.sh.spawn("true", .{ .host_commands = &many }));
    try expectError(error.Unsupported, box.py.spawn("1", .{ .host_commands = names }));
}

test "manual scripts: a listed command goes to the host before a tool or the network" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.sh(), sdk.network(.{ .send = Refuses.send }) },
        .permissions = .{ .net = &.{"api.example.org"} },
    });
    defer box.deinit();
    var cell = try box.sh.spawn("curl https://api.example.org/", .{ .host_commands = &.{"curl"} });
    defer cell.deinit();
    const wait = (try cell.next()).?;
    try expectEqualStrings("sh.command", wait.pending[0].tool);
}

const Refuses = struct {
    fn send(_: ?*anyopaque, _: std.Io, _: Runtime.Network.Hop) std.Io.Cancelable!Runtime.Network.Reply {
        return .{ .message = "Refused" };
    }
};

test "manual scripts: restore a Python tool through shell and JavaScript" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.sh(), sdk.python() },
    });
    defer box.deinit();
    const source =
        \\const result = await tools.sh.exec(`python -c 'print(tools.quote("Lisbon"))'`)
        \\text(result.stdout.trim())
    ;
    var cell = try box.js.spawn(source, .{ .deterministic = .{ .seed = 1, .started_at = 0 } });
    defer cell.deinit();
    const leaf = (try cell.next()).?.pending[0];
    try expectEqualStrings("quote", leaf.tool);
    try expectEqualStrings("\"Lisbon\"", leaf.input);
    const saved = try cell.checkpoint();
    defer gpa.free(saved);
    var resumed = try box.js.restoreCheckpoint(saved, &.{});
    defer resumed.deinit();
    const wait = (try resumed.next()).?;
    try expectEqual(0, wait.events.len);
    try expectEqual(leaf.id, wait.pending[0].id);
    try resumed.resolve(.{ .id = leaf.id, .value = "\"7 EUR\"" });
    try expect(try resumed.next() == null);
    var result = try resumed.result(null);
    defer result.deinit();
    try expectEqualStrings("7 EUR", result.output[0].text);
    var answers = resumed.takeAnswers();
    defer answers.deinit();
    var replay = try box.js.spawn(source, .{
        .deterministic = .{ .seed = 1, .started_at = 0 },
        .answers = answers.items,
        .id = "replay-1",
    });
    defer replay.deinit();
    try expect(try replay.next() == null);
}

test "py.command: a manual cell yields a script whose import the machine lacks" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // The scan reaches the import in a function and the one a ValueError handler guards.
    // Neither `json` nor `os.path` escalates, and no guest code runs before the call.
    const source =
        \\import json, os.path
        \\from pandas import DataFrame
        \\try:
        \\    import numpy as np
        \\except ValueError:
        \\    np = None
        \\def plot():
        \\    import matplotlib.pyplot as plt
        \\open('log', 'a').write('ran\n')
        \\print(DataFrame({'price': [7.5]}))
    ;
    const seed: sdk.Deterministic = .{ .seed = 3, .started_at = 0 };
    var cell = try box.py.spawn(source, .{ .deterministic = seed, .argv = &.{"prices.csv"} });
    defer cell.deinit();
    const call = (try cell.next()).?.pending[0];
    try expectEqualStrings("py.command", call.tool);
    const input = try std.json.Stringify.valueAlloc(gpa, .{
        .source = source,
        .argv = &[_][]const u8{"prices.csv"},
        .stdin = "",
        .cwd = "/work",
        .modules = &[_][]const u8{ "pandas", "numpy", "matplotlib" },
    }, .{});
    defer gpa.free(input);
    try expectEqualStrings(input, call.input);
    try expectError(error.InvalidJson, cell.resolve(.{ .id = call.id, .value = "\"7.5\"" }));
    // A checkpoint taken while the call waits resumes it on a new cell.
    const saved = try cell.checkpoint();
    defer gpa.free(saved);
    var resumed = try box.py.restoreCheckpoint(saved, &.{});
    defer resumed.deinit();
    const again = (try resumed.next()).?.pending[0];
    try expectEqualStrings(call.input, again.input);
    try resumed.resolve(.{ .id = again.id, .value =
        \\{"status":0,"stdout":"   price\n0    7.5\n"}
    });
    try expect(try resumed.next() == null);
    var result = try resumed.result(null);
    defer result.deinit();
    try expectEqualStrings(
        \\{"exitCode":0,"stderr":"","stdout":"   price\n0    7.5\n"}
    , result.value.?);
    // A replay with the answer finishes without a second call.
    var answers = resumed.takeAnswers();
    defer answers.deinit();
    var replay = try box.py.spawn(source, .{
        .deterministic = seed,
        .argv = &.{"prices.csv"},
        .answers = answers.items,
        .id = "replay-1",
    });
    defer replay.deinit();
    try expect(try replay.next() == null);
    try expectEqualStrings(result.value.?, replay.state().value.?);
    var buf: [8]u8 = undefined;
    try expectError(error.NotFound, box.fs.readFile(.{ .path = "log", .buffer = &buf }));
}

test "py.command: a caught import and a module on the volume run in the cell" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{}), sdk.python() },
        .files = &.{
            .{ .path = "/work/utils.py", .data = "def total(xs):\n    return sum(xs)\n" },
            .{ .path = "/work/report/__init__.py", .data = "title = 'Q3'\n" },
        },
    });
    defer box.deinit();
    const source =
        \\try:
        \\    import ujson as json
        \\except ImportError:
        \\    import json
        \\try:
        \\    from numpy import mean
        \\except (ValueError, ModuleNotFoundError):
        \\    mean = None
        \\try:
        \\    import orjson
        \\except:
        \\    orjson = None
        \\import utils
        \\from report import title
        \\print(title, json.dumps(utils.total([1, 2])), mean, orjson)
    ;
    var cell = try box.py.spawn(source, .{});
    defer cell.deinit();
    try expect(try cell.next() == null);
    var result = try cell.result(null);
    defer result.deinit();
    try expectEqualStrings(
        \\{"exitCode":0,"stderr":"","stdout":"Q3 3 None None\n"}
    , result.value.?);
}

test "py.command: exec raises ModuleNotFoundError and a declined call runs the script" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{}), sdk.sh(), sdk.python() },
    });
    defer box.deinit();
    var run = try box.py.exec("import numpy", .{});
    defer run.deinit();
    try expectEqual(1, run.exit_code);
    try expectEqualStrings(
        \\Traceback (most recent call last):
        \\  File "<string>", line 1, in <module>
        \\ModuleNotFoundError: No module named 'numpy'
        \\
    , run.stderr);
    // A manual shell cell runs `python3 -c` in the cell, as `sh.exec` does.
    var shell = try box.sh.spawn("python3 -c 'import numpy' 2>/dev/null; echo $?", .{});
    defer shell.deinit();
    try expect(try shell.next() == null);
    try expectEqualStrings(
        \\{"exitCode":0,"stderr":"","stdout":"1\n"}
    , shell.state().value.?);
    var cell = try box.py.spawn("print('local')\nimport numpy", .{});
    defer cell.deinit();
    const call = (try cell.next()).?.pending[0];
    try expectEqualStrings("py.command", call.tool);
    try cell.reject(.{ .id = call.id, .message = "no hand" });
    try expect(try cell.next() == null);
    var result = try cell.result(null);
    defer result.deinit();
    const expected = "{\"exitCode\":1,\"stderr\":\"" ++
        "Traceback (most recent call last):\\n  File \\\"<string>\\\", line 2, in <module>\\n" ++
        "ModuleNotFoundError: No module named 'numpy'\\n\",\"stdout\":\"local\\n\"}";
    try expectEqualStrings(expected, result.value.?);
}

test "checkpoint: preserve child realms, sibling reply order and the parent wait" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    const source =
        \\const observe = name => tools.js.exec(`
        \\  text('before'); await tools.fs.appendFile('log', '${name}')
        \\  const answer = await tools.inspect('${name}'); text('after'); return answer`)
        \\const left = observe('A'), right = observe('B')
        \\const first = await Promise.race([left, right])
        \\await Promise.all([left, right])
        \\return [first.value, first.output.map(o => o.text), await tools.fs.readFile('log','utf8')]
    ;
    var cell = try box.js.spawn(source, .{});
    defer cell.deinit();
    const wait = (try cell.next()) orelse return error.MissingWait;
    try expectEqual(2, wait.pending.len);
    const a = wait.pending[0];
    const b = wait.pending[1];
    try expect(a.id != b.id);
    try expectEqualStrings("inspect", a.tool);
    try expectEqualStrings("inspect", b.tool);
    try expectError(error.UnknownCall, cell.resolve(.{ .id = 1 }));
    const saved = try cell.checkpoint();
    defer gpa.free(saved);
    for ([_]bool{ false, true }) |reverse| {
        var next = try Runtime.create(gpa, io, .{});
        defer next.deinit();
        var resumed = try next.js.restoreCheckpoint(saved, &.{
            .{ .resolve = .{ .id = if (reverse) b.id else a.id, .value = "7" } },
            .{ .resolve = .{ .id = if (reverse) a.id else b.id, .value = "9" } },
        });
        defer resumed.deinit();
        try expect(try resumed.next() == null);
        var run = try resumed.result(null);
        defer run.deinit();
        // The machine steps sibling nodes from last to first. The log must not grow on thaw.
        try expectEqualStrings("[7,[\"before\",\"after\"],\"BA\"]", run.value.?);
    }
}

// Recomputes a checkpoint's SHA-256 over all but its last 32 bytes, as specs/core/010-versioning
// lays it out, so a changed header passes the checksum.
fn reseal(bytes: []u8) void {
    const end = bytes.len - 32;
    std.crypto.hash.sha2.Sha256.hash(bytes[0..end], bytes[end..][0..32], .{});
}

test "checkpoint: refuse another release's format, spec version and fingerprint by name" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.javascript(.{}), sdk.sh() } });
    defer box.deinit();
    var order = try box.js.spawn("return 48 + await tools.freight('Lisbon')", .{});
    defer order.deinit();
    _ = (try order.next()) orelse return error.MissingWait;
    const saved = try order.checkpoint();
    defer gpa.free(saved);
    try expectEqualStrings("ZCP5", saved[0..4]);
    try expectEqual(11, sdk.spec_version);
    try expectEqual(sdk.spec_version, std.mem.readInt(u32, saved[4..8], .little));
    try expectEqual(sdk.fingerprint, std.mem.readInt(u64, saved[8..16], .little));
    try expect(sdk.fingerprint != 0);
    const copy = try gpa.dupe(u8, saved);
    defer gpa.free(copy);
    // The format byte refuses before the checksum, whose place another format may move.
    copy[3] = '4';
    try expectError(error.IncompatibleFormat, box.js.restoreCheckpoint(copy, &.{}));
    copy[3] = '6';
    try expectError(error.IncompatibleFormat, box.js.restoreCheckpoint(copy, &.{}));
    copy[3] = '5';
    // A damaged spec word fails the checksum. A resealed one names the spec version.
    for ([_]u32{ sdk.spec_version - 1, sdk.spec_version + 1 }) |version| {
        std.mem.writeInt(u32, copy[4..8], version, .little);
        try expectError(error.InvalidSnapshot, box.js.restoreCheckpoint(copy, &.{}));
        reseal(copy);
        try expectError(error.IncompatibleSpecVersion, box.js.restoreCheckpoint(copy, &.{}));
    }
    std.mem.writeInt(u32, copy[4..8], sdk.spec_version, .little);
    std.mem.writeInt(u64, copy[8..16], sdk.fingerprint ^ 1, .little);
    reseal(copy);
    try expectError(error.IncompatibleFingerprint, box.js.restoreCheckpoint(copy, &.{}));
    // A realm without its fingerprint is malformed, not another release's.
    std.mem.writeInt(u64, copy[8..16], 0, .little);
    reseal(copy);
    try expectError(error.InvalidSnapshot, box.js.restoreCheckpoint(copy, &.{}));
    var resumed = try box.js.restoreCheckpoint(saved, &.{});
    defer resumed.deinit();
    try expect((try resumed.next()) != null);

    // A shell checkpoint holds no realm, so it records no fingerprint and resumes on any.
    var job = try box.sh.spawn("quote Lisbon", .{});
    defer job.deinit();
    _ = (try job.next()) orelse return error.MissingWait;
    const script = try job.checkpoint();
    defer gpa.free(script);
    try expectEqual(0, std.mem.readInt(u64, script[8..16], .little));
    var shell = try box.sh.restoreCheckpoint(script, &.{});
    shell.deinit();
    std.mem.writeInt(u64, script[8..16], sdk.fingerprint ^ 1, .little);
    reseal(script);
    try expectError(error.IncompatibleFingerprint, box.sh.restoreCheckpoint(script, &.{}));
    std.mem.writeInt(u64, script[8..16], sdk.fingerprint, .little);
    reseal(script);
    try expectError(error.InvalidSnapshot, box.sh.restoreCheckpoint(script, &.{}));
}

test "checkpoint: restore the yielded wait, order, timer policy, result and answer cursor" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var cell = try box.js.spawn(
        \\text('draft'); console.log('one'); store('stage', 1)
        \\const a = tools.review('A'), b = tools.review('B')
        \\const winner = await Promise.race([a, b])
        \\await new Promise(r => setTimeout(r, 5000))
        \\text(winner)
    , .{ .timers = .manual, .deterministic = .{ .seed = 42, .started_at = 1 } });
    defer cell.deinit();
    try expectError(error.NotPaused, cell.checkpoint());
    try expectEqual(2, (try cell.next()).?.pending.len);
    try cell.resolve(.{ .id = 2, .value = "\"second\"" });
    try expectError(error.NotPaused, cell.checkpoint());
    const wait = (try cell.next()).?;
    try expectEqual(2, wait.pending.len);
    const bytes = try cell.checkpoint();
    defer gpa.free(bytes);
    var answers = cell.takeAnswers();
    defer answers.deinit();
    try expectEqual(2, answers.items[0].call.id);
    var resumed = try box.js.restoreCheckpoint(bytes, &.{});
    defer resumed.deinit();
    bytes[bytes.len - 1] ^= 1;
    try expectError(error.InvalidSnapshot, box.js.restoreCheckpoint(bytes, &.{}));
    const first = (try resumed.next()).?;
    try expectEqual(0, first.events.len);
    try expectEqual(1, first.pending[0].id);
    try expectEqual(5000, first.pending[1].timer_ms.?);
    try expectError(error.UnknownCall, resumed.resolve(.{ .id = 2 }));
    try resumed.resolve(.{ .id = 1 });
    try expectEqual(1, (try resumed.next()).?.pending.len);
    try resumed.resolve(.{ .id = 3 });
    try expect(try resumed.next() == null);
    var run = try resumed.result(null);
    defer run.deinit();
    try expectEqual(2, run.output.len);
    try expectEqualStrings("draft", run.output[0].text);
    try expectEqualStrings("second", run.output[1].text);
    try expectEqualStrings("one", run.logs[0].text);
    try expectEqualStrings("stage", run.stored[0].key);
    var taken = resumed.takeAnswers();
    defer taken.deinit();
    try expectEqual(2, taken.items[0].call.id);
    try expectError(error.NotPaused, resumed.checkpoint());
}

test "checkpoint: a restart drops uncommitted writes and keeps guarded observations" {
    var first = try Runtime.create(gpa, io, .{
        .files = &.{.{ .path = "/work/log", .data = "report:" }},
    });
    defer first.deinit();
    var cell = try first.js.spawn(
        \\const {file} = await tools.fs.readText('log')
        \\const code = await tools.build()
        \\const edit = await tools.fs.edit(file, {oldText: ':', newText: ':' + code})
        \\if (edit.status !== 'committed') throw new Error(edit.status)
        \\await tools.fs.appendFile('log', '!')
        \\await tools.review(await tools.fs.readFile('log', 'utf8'))
    , .{});
    defer cell.deinit();
    const id = (try cell.next()).?.pending[0].id;
    const saved = try cell.checkpoint();
    defer gpa.free(saved);
    try cell.resolve(.{ .id = id, .value = "\"P\"" });
    try expectEqualStrings("\"report:P!\"", (try cell.next()).?.pending[0].input);
    try expectError(error.StaleSnapshot, first.js.restoreCheckpoint(saved, &.{}));

    var next = try Runtime.create(gpa, io, .{});
    defer next.deinit();
    var resumed = try next.js.restoreCheckpoint(saved, &.{
        .{ .resolve = .{ .id = id, .value = "\"P\"" } },
    });
    defer resumed.deinit();
    try expectError(error.Busy, resumed.resolve(.{ .id = id }));
    try expectEqualStrings("\"report:P!\"", (try resumed.next()).?.pending[0].input);
    var buf: [16]u8 = undefined;
    try expectEqualStrings("report:P!", try next.fs.readFile(.{ .path = "log", .buffer = &buf }));
}

test "checkpoint: takeover fences the old cell and a later append invalidates the wait" {
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    var box = try Runtime.create(gpa, io, .{ .store = &store });
    defer box.deinit();
    var cell = try box.js.spawn(
        \\await tools.build(); await tools.fs.appendFile('log', 'P'); await tools.review()
    , .{});
    defer cell.deinit();
    try expect(try cell.next() != null);
    const bytes = try cell.checkpoint();
    defer gpa.free(bytes);
    var next = try Runtime.restore(gpa, io, .{ .store = &store });
    defer next.deinit();
    try expectError(error.OwnershipLost, cell.checkpoint());
    // A duplicate can open the same checkpoint before the first copy advances the root.
    var duplicate = try next.js.restoreCheckpoint(bytes, &.{});
    defer duplicate.deinit();
    try expect(try duplicate.next() != null);
    var queued = try next.js.restoreCheckpoint(bytes, &.{});
    defer queued.deinit();
    try queued.resolve(.{ .id = 1 });
    var resumed = try next.js.restoreCheckpoint(bytes, &.{});
    defer resumed.deinit();
    try resumed.resolve(.{ .id = 1 });
    try expectEqualStrings("review", (try resumed.next()).?.pending[0].tool);
    try expectError(error.StaleSnapshot, next.js.restoreCheckpoint(bytes, &.{}));
    try expectError(error.StaleSnapshot, duplicate.resolve(.{ .id = 1 }));
    try expectError(error.StaleSnapshot, queued.next());
    var buf: [2]u8 = undefined;
    try expectEqualStrings("P", try next.fs.readFile(.{ .path = "log", .buffer = &buf }));
}

test "spawn: distinguishes missing inputs from null and orders every effect" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .typescript = false })} });
    defer box.deinit();
    var cell = try box.js.spawn(
        \\text('before')
        \\const timer = setTimeout(() => text('late'), 20)
        \\store('x', 1)
        \\const promise = tools.read({ x: load('x') })
        \\clearTimeout(timer)
        \\image('data:image/png;base64,QQ==', 'low')
        \\yield_control()
        \\const omitted = Promise.all([tools.t(null), tools.t(), tools.t(undefined)])
        \\text(await promise.catch(e => e.message))
    , .{});
    defer cell.deinit();
    const state = cell.state();
    try expectEqual(sdk.Status.waiting, state.status);
    var log: [16]u8 = undefined;
    for (state.events, 0..) |event, i| log[i] = host.Log.tag(event);
    try expectEqualStrings("oTscxiyccc", log[0..state.events.len]);
    try expectEqual(20, state.events[1].call.timer_ms.?);
    try expectEqualStrings("{\"x\":1}", state.events[3].call.input);
    try expectEqual(4, state.pending.len);
    try expect(!state.pending[1].omitted);
    try expect(state.pending[2].omitted);
    try expect(state.pending[3].omitted);
    try expectError(error.UnknownCall, cell.resolve(.{ .id = state.events[1].call.id }));
    try expectError(error.NotPaused, cell.proceed());
    try expectError(error.InvalidJson, cell.resolve(.{ .id = 2, .value = "{" }));
    try expectError(error.InvalidJson, cell.reject(.{ .id = 2, .message = "\xff" }));
    try cell.reject(.{ .id = 2, .message = "missing" });
    try host.expectEvent(cell.state().events, 0, "missing");
    try expectEqual(sdk.Status.ok, cell.state().status);
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    try expectError(error.WriteFailed, cell.snapshot(&bytes.writer));
    try expectError(error.UnknownCall, cell.resolve(.{ .id = 3 }));
}

test "spawn: reuse keeps the buffer but resets the realm on repeated source" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{})} });
    defer box.deinit();
    const source =
        \\text(typeof globalThis.leak + ':' + typeof load('key') + ':' + ALL_TOOLS[0]);
        \\globalThis.leak = 1;
        \\store('key', 2);
    ;
    var cell = try box.js.spawn(source, .{ .all_tools = "[0]" });
    defer cell.deinit();
    const vm = cell.raw.?.vm;
    // The second run prepares the repeated module. The third runs that copy.
    for ([_][]const u8{ "[1]", "[2]" }, [_][]const u8{ "1", "2" }) |tools, suffix| {
        // Spawn deinits the previous cell, whose memory the new one takes.
        cell = try box.js.spawn(source, .{ .all_tools = tools, .previous = &cell });
        try expectEqual(sdk.Status.ok, cell.state().status);
        try expectEqual(vm, cell.raw.?.vm);
        var buf: [32]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buf, "undefined:undefined:{s}", .{suffix});
        try host.expectEvent(cell.state().events, 0, expected);
    }
}

test "spawn: validates inputs, limits and storage before the cell starts" {
    // The Intl realm alone needs most of the 64 MiB default.
    const heap: u64 = if (config.intl) 64 << 20 else 16 << 20;
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{
        .limits = .{ .memory_bytes = heap, .max_checks = 4 },
        .storage_bytes = 64,
    })} });
    defer box.deinit();
    try expectError(error.OutOfMemory, box.js.spawn("", .{ .limits = .{ .memory_bytes = (1 << 20) - 1 } }));
    // An automatic run whose heap cannot hold the Intl realm stops at its heap limit.
    if (config.intl) {
        var small_heap = sdk.Diagnostics.init(gpa);
        defer small_heap.deinit();
        try expectExecError(error.Limited, box.js.exec("text(1)", .{
            .limits = .{ .memory_bytes = 2 << 20 },
            .diagnostics = &small_heap,
        }));
        try expectEqual(sdk.Limit.memory_bytes, small_heap.limit.?);
    }
    try expectError(error.InvalidJson, box.js.spawn("", .{ .stored = &.{.{ .key = "a", .value = "{" }} }));
    try expectError(error.InvalidJson, box.js.spawn("", .{ .stored = &.{.{ .key = "\xff", .value = "1" }} }));
    try expectError(error.InvalidJson, box.js.spawn("", .{ .all_tools = "[" }));
    try expectError(error.InvalidJson, box.js.spawn("", .{ .bytes = &.{
        .{ .name = "a", .data = "" }, .{ .name = "a", .data = "" },
    } }));
    try expectError(error.InvalidJson, box.js.spawn("", .{ .bytes = &.{.{ .name = "\xff", .data = "" }} }));
    // A request above the tool's limits narrows to them.
    var spin = try box.js.spawn("for(;;){}", .{ .limits = .{ .max_checks = 100, .memory_bytes = heap + 1 } });
    defer spin.deinit();
    try expectEqual(sdk.Status.limited, spin.state().status);
    try expectEqual(sdk.Limit.fuel, spin.state().limit.?);
    var full = try box.js.spawn("store('k', 'x'.repeat(100))", .{});
    defer full.deinit();
    try expectEqual(sdk.Status.failed, full.state().status);
    var stall = try box.js.spawn("await new Promise(() => {})", .{});
    defer stall.deinit();
    try expectEqualStrings("The cell waits without a pending call.", stall.state().@"error".?.message);
    var tools = try box.js.spawn("text(await tools[ALL_TOOLS[0]](load('n')))", .{
        .all_tools = "[\"lookup\"]",
        .stored = &.{.{ .key = "n", .value = "41" }},
    });
    defer tools.deinit();
    try expectEqualStrings("lookup", tools.state().pending[0].tool);
    // A module that opts out of TypeScript parses as JavaScript, so an annotation fails.
    var plain = try box.js.spawn("const n: number = 1", .{ .typescript = false });
    defer plain.deinit();
    try expectEqual(sdk.Status.failed, plain.state().status);
    try expectEqualStrings("41", tools.state().pending[0].input);
    try tools.resolve(.{ .id = tools.state().pending[0].id, .value = "42" });
    try host.expectEvent(tools.state().events, 0, "42");
}

test "spawn: a deterministic cell keeps its clock floor and draws from its seed" {
    // The runtime clock reads 111, so the clock starts at 1000 and moves only with `now`, never
    // backwards. The random source would draw 0.25, which a deterministic cell never reads.
    var box = try Runtime.create(gpa, io, .{
        .clock = .{ .wall = fixed.wall, .monotonic = fixed.monotonic },
        .random = .{ .number = fixed.number, .bytes = fixed.bytes },
    });
    defer box.deinit();
    const source =
        \\const before = [Date.now(), performance.now(), Math.random()]
        \\await tools.wait()
        \\const middle = [Date.now(), performance.now()]
        \\await tools.wait()
        \\text(JSON.stringify([...before, ...middle, Date.now(), Math.random()]))
    ;
    const seeded: sdk.Deterministic = .{ .seed = 42, .started_at = 1000 };
    var first: [128]u8 = undefined;
    const straight = straight: {
        var cell = try box.js.spawn(source, .{ .deterministic = seeded });
        defer cell.deinit();
        try cell.resolve(.{ .id = cell.state().pending[0].id, .now = 2500 });
        try cell.resolve(.{ .id = cell.state().pending[0].id, .now = 500 });
        const text = cell.state().events[0].output.text;
        @memcpy(first[0..text.len], text);
        break :straight first[0..text.len];
    };
    try expect(std.mem.startsWith(u8, straight, "[1000,0,"));
    try expect(std.mem.indexOf(u8, straight, ",2500,1500,2500,") != null);
    try expect(std.mem.indexOf(u8, straight, "0.25") == null);
    // A restore keeps the clock and the generator, so the second half repeats exactly.
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    {
        var cell = try box.js.spawn(source, .{ .deterministic = seeded });
        defer cell.deinit();
        try cell.resolve(.{ .id = cell.state().pending[0].id, .now = 2500 });
        try snapshotOf(&cell, &bytes);
    }
    var restored = try box.js.restore(bytes.written());
    defer restored.deinit();
    try restored.resolve(.{ .id = restored.state().pending[0].id, .now = 500 });
    try host.expectEvent(restored.state().events, 0, straight);
    // Another seed draws another sequence, and a cell without the mode ignores `now`.
    var other = try box.js.spawn(source, .{ .deterministic = .{ .seed = 43, .started_at = 1000 } });
    defer other.deinit();
    try other.resolve(.{ .id = other.state().pending[0].id, .now = 2500 });
    try other.resolve(.{ .id = other.state().pending[0].id });
    try expect(!std.mem.eql(u8, straight, other.state().events[0].output.text));
    var real = try Runtime.create(gpa, io, .{});
    defer real.deinit();
    var live = try real.js.spawn("await tools.wait(); text(Date.now() > 1e12)", .{});
    defer live.deinit();
    try live.resolve(.{ .id = live.state().pending[0].id, .now = 5 });
    try host.expectEvent(live.state().events, 0, "true");
    try expectError(error.Limit, box.js.spawn("", .{ .deterministic = .{ .seed = 0, .started_at = 0 } }));
    try expectError(error.Limit, box.js.spawn("", .{ .deterministic = .{ .seed = 1, .started_at = -1 } }));
}

// A clock that moves 0.5 ms at each read, so every reading follows from the read count.
const Stepper = struct {
    time: f64 = 1000,
    reads: u32 = 0,

    fn wall(context: ?*anyopaque) f64 {
        const self: *Stepper = @ptrCast(@alignCast(context.?));
        self.time += 0.5;
        self.reads += 1;
        return self.time;
    }

    fn monotonic(_: ?*anyopaque) f64 {
        return 0;
    }
};

test "spawn: a deterministic cell records its clock reads and replays them in order" {
    var clock: Stepper = .{};
    var box = try Runtime.create(gpa, io, .{
        .clock = .{ .context = &clock, .wall = Stepper.wall, .monotonic = Stepper.monotonic },
    });
    defer box.deinit();
    // The reads return 1000.5, 1001, 1001.5, 1002 and 1002.5, which floor to 1000, 1001, 1001,
    // 1002 and 1002. The loop ends at 1002, and `performance.now()` counts from 1000.
    const source =
        \\const t = Date.now()
        \\while (Date.now() - t < 2) {}
        \\const p = performance.now()
        \\const a = await tools.ask('x')
        \\text(JSON.stringify([t, Date.now(), p, a]))
    ;
    const seeded: sdk.Deterministic = .{ .seed = 3, .started_at = 1000 };
    const run: []const sdk.Cell.Reading = &.{
        .{ .ms = 1000, .count = 1 },
        .{ .ms = 1001, .count = 2 },
        .{ .ms = 1002, .count = 2 },
    };
    // A frozen clock would spin the loop until these checks run out.
    var cell = try box.js.spawn(source, .{ .deterministic = seeded, .limits = .{ .max_checks = 1000 } });
    defer cell.deinit();
    try expectEqual(.waiting, cell.state().status);
    var first = cell.takeAnswers();
    defer first.deinit();
    try expectEqual(1, first.items.len);
    try expectEqualSlices(sdk.Cell.Reading, run, first.items[0].clock);
    try cell.resolve(.{ .id = 1, .value = "7" });
    try host.expectEvent(cell.state().events, 0, "[1000,1003,2,7]");
    var second = cell.takeAnswers();
    defer second.deinit();
    try expectEqual(2, second.items.len);
    try expectEqualStrings("ask", second.items[0].call.tool);
    try expectEqualSlices(sdk.Cell.Reading, &.{.{ .ms = 1003, .count = 1 }}, second.items[1].clock);
    try expectEqual(6, clock.reads);

    // The replay returns the readings without reading the clock and stops at the same wait.
    var again = try box.js.spawn(source, .{ .deterministic = seeded, .answers = first.items, .id = "replay-1" });
    defer again.deinit();
    try expectEqual(.waiting, again.state().status);
    try expectEqual(6, clock.reads);
    var replayed = again.takeAnswers();
    defer replayed.deinit();
    try expectEqualSlices(sdk.Cell.Reading, run, replayed.items[0].clock);
    try again.resolve(.{ .id = 1, .value = "7" });
    try host.expectEvent(again.state().events, 0, "[1000,1003,2,7]");

    // A read the answers lack, one read too few or too many, and an empty reading diverge.
    const ask = second.items[0];
    const short = [_]sdk.Cell.Reading{ run[0], run[1], .{ .ms = 1002, .count = 1 } };
    const long = [_]sdk.Cell.Reading{ run[0], run[1], .{ .ms = 1002, .count = 3 } };
    const fewer = [_]sdk.Cell.Answered{ .{ .clock = &short }, ask };
    const more = [_]sdk.Cell.Answered{.{ .clock = &long }};
    const empty = [_]sdk.Cell.Answered{.{ .clock = &.{.{ .ms = 1000, .count = 0 }} }};
    for ([_][]const sdk.Cell.Answered{ &.{ask}, &fewer, &more, &empty }) |bad|
        try expectError(error.Diverged, box.js.spawn(source, .{ .deterministic = seeded, .answers = bad, .id = "replay-1" }));

    // On the host's real clock, a busy wait ends and adds about one reading per millisecond.
    var real = try Runtime.create(gpa, io, .{});
    defer real.deinit();
    const wait =
        \\const t = Date.now()
        \\let n = 0
        \\while (Date.now() - t < 20) n++
        \\text(n)
    ;
    var busy = try real.js.spawn(wait, .{ .deterministic = seeded });
    defer busy.deinit();
    try expectEqual(.ok, busy.state().status);
    var reads = busy.takeAnswers();
    defer reads.deinit();
    try expectEqual(1, reads.items.len);
    const readings = reads.items[0].clock;
    const span = readings[readings.len - 1].ms - readings[0].ms;
    try expect(span >= 20);
    try expect(readings.len >= 2);
    try expect(readings.len <= @as(usize, @intFromFloat(span)) + 1);
    var total: u64 = 0;
    for (readings) |reading| total += reading.count;
    const n = try std.fmt.parseInt(u64, busy.state().events[0].output.text, 10);
    try expectEqual(n + 2, total);
}

test "spawn: a replay's first stop reports the held values, with stores after the last answer" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    const seeded: sdk.Deterministic = .{ .seed = 3, .started_at = 1000 };
    // The tape ends with a settle, then the run stores, writes and waits again.
    const settled =
        \\store('early', 1)
        \\await tools.ask('x')
        \\store('k', 'kept')
        \\text('after')
        \\await tools.ask('y')
    ;
    // The tape ends with a clock run, then the run stores, writes and calls two tools.
    const clocked =
        \\const t0 = Date.now()
        \\let s = 0
        \\for (let i = 0; i < 1000; i++) s += i
        \\store('k', 'kept')
        \\text('after')
        \\await Promise.all([tools.x(1), tools.y(2)])
    ;
    const early: sdk.Stored = .{ .key = "early", .value = "1" };
    const kept: sdk.Stored = .{ .key = "k", .value = "\"kept\"" };
    const cases = [_]struct { source: []const u8, settle: bool, pending: u32, held: []const sdk.Stored }{
        .{ .source = settled, .settle = true, .pending = 1, .held = &.{ early, kept } },
        .{ .source = clocked, .settle = false, .pending = 2, .held = &.{kept} },
    };
    for (cases) |case| {
        var cell = try box.js.spawn(case.source, .{ .deterministic = seeded });
        defer cell.deinit();
        if (case.settle) try cell.resolve(.{ .id = 1, .value = "7" });
        var taken = cell.takeAnswers();
        defer taken.deinit();
        const last = taken.items[taken.items.len - 1];
        try expectEqual(case.settle, last.clock.len == 0);
        var again = try box.js.spawn(case.source, .{ .deterministic = seeded, .answers = taken.items, .id = "replay-1" });
        defer again.deinit();
        const stop = again.state();
        try expectEqual(.waiting, stop.status);
        try expectEqual(case.pending, stop.pending.len);
        // Only stores, so the output and calls the first run reported come once.
        try expectEqual(case.held.len, stop.events.len);
        for (case.held, stop.events) |want, event| {
            try expect(event == .store);
            try expectEqualStrings(want.key, event.store.key);
            try expectEqualStrings(want.value, event.store.value);
        }
    }
}

test "spawn: next runs supplied tools and timers and returns only the host's calls" {
    var counter: host.Counter = .{};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.tool(.{
        .name = "math",
        .actions = &.{
            .{ .name = "price", .run = host.price },
            .{ .name = "tick", .run = host.Counter.tick, .context = &counter },
        },
    }) } });
    defer box.deinit();
    const source =
        \\const t = await new Promise(r => setTimeout(() => r('timer'), 5))
        \\const [a, b] = await Promise.all([tools.math.tick(), tools.read({ path: 'a' })])
        \\const child = await tools.js.exec('text(6 * 7)', { tools: ['js'] })
        \\text(JSON.stringify([t, a, b, await tools.math.price(), child.output[0].text]))
    ;
    const want = "[\"timer\",1,\"B\",21,\"42\"]";
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    var cell = try box.js.spawn(source, .{});
    defer cell.deinit();
    var passes: u32 = 0;
    while (try cell.next()) |state| {
        passes += 1;
        try expectEqual(1, state.pending.len);
        try expectEqualStrings("read", state.pending[0].tool);
        try snapshotOf(&cell, &bytes);
        try cell.resolve(.{ .id = state.pending[0].id, .value = "\"B\"" });
    }
    try expectEqual(1, passes);
    var run = try cell.result(null);
    defer run.deinit();
    try host.expectOnly(run, want);
    try expectEqual(1, counter.load());
    // The snapshot holds no supplied call in flight, so the restored cell runs each one once.
    var restored = try box.js.restore(bytes.written());
    defer restored.deinit();
    while (try restored.next()) |state|
        try restored.resolve(.{ .id = state.pending[0].id, .value = "\"B\"" });
    var again = try restored.result(null);
    defer again.deinit();
    try host.expectOnly(again, want);
    try expectEqual(1, counter.load());
}

test "spawn: replays a deterministic cell from its answers or returns Diverged" {
    // The clock reads 111, below every `now`, so both runs read the same time.
    var box = try Runtime.create(gpa, io, .{
        .clock = .{ .wall = fixed.wall, .monotonic = fixed.monotonic },
        .tools = &.{ sdk.javascript(.{}), sdk.tool(.{
            .name = "math",
            .actions = &.{.{ .name = "price", .run = host.price }},
        }) },
    });
    defer box.deinit();
    const source =
        \\const r = Math.random()
        \\const a = await tools.math.price(2)
        \\let e = ''
        \\try { await tools.ask('x') } catch (error) { e = error.message }
        \\const b = await tools.ask({ n: a })
        \\text(JSON.stringify([r, a, e, b, Date.now(), await tools.ask('end')]))
    ;
    const seeded: sdk.Deterministic = .{ .seed = 7, .started_at = 1000 };
    var cell = try box.js.spawn(source, .{ .deterministic = seeded });
    defer cell.deinit();
    var answers: ?sdk.Cell.Answers = null;
    defer if (answers) |*taken| taken.deinit();
    var passes: u32 = 0;
    while (try cell.next()) |state| {
        const id = state.pending[0].id;
        passes += 1;
        switch (passes) {
            1 => try cell.reject(.{ .id = id, .message = "no" }),
            2 => try cell.resolve(.{ .id = id, .value = "5", .now = 3000 }),
            else => {
                answers = cell.takeAnswers();
                try cell.resolve(.{ .id = id, .value = "\"done\"" });
            },
        }
    }
    var run = try cell.result(null);
    defer run.deinit();
    // The loop's own answer to the supplied price call is recorded with the host's answers.
    const list = answers.?.items;
    try expectEqual(4, list.len);
    try expectEqualStrings("math.price", list[0].call.tool);
    try expectEqualStrings("21", list[0].value);
    try expectEqualStrings("no", list[1].message.?);
    try expectEqualStrings("{\"n\":21}", list[2].call.input);
    try expectEqual(3000, list[2].now.?);
    // `Date.now()` runs before the last call, so its reading precedes that wait.
    try expectEqualSlices(sdk.Cell.Reading, &.{.{ .ms = 111, .count = 1 }}, list[3].clock);
    // The replay stops at the call the original run waited on.
    var again = try box.js.spawn(source, .{ .deterministic = seeded, .answers = list, .id = "replay-1" });
    defer again.deinit();
    try expectEqual(.waiting, again.state().status);
    try expectEqual(0, again.state().events.len);
    try expectEqual(4, again.state().pending[0].id);
    try expectEqualStrings("\"end\"", again.state().pending[0].input);
    var replayed = again.takeAnswers();
    defer replayed.deinit();
    try expectEqual(4, replayed.items.len);
    try again.resolve(.{ .id = 4, .value = "\"done\"" });
    try host.expectEvent(again.state().events, 0, run.output[0].text);
    // A changed input, a moved id and an answer past the run's end each diverge.
    var changed = list[0..2].*;
    changed[1].call.input = "\"y\"";
    var moved = list[0..1].*;
    moved[0].call.id = 2;
    const extra = [_]sdk.Cell.Answered{ list[0], list[1], list[2], list[3], .{
        .call = .{ .id = 4, .tool = "ask", .input = "\"end\"" },
    }, list[0] };
    for ([_][]const sdk.Cell.Answered{ &changed, &moved, &extra }) |bad|
        try expectError(error.Diverged, box.js.spawn(source, .{ .deterministic = seeded, .answers = bad, .id = "replay-1" }));
    try expectError(error.Limit, box.js.spawn(source, .{ .answers = list }));
    // Without the run's ID, a replay would issue fresh operation IDs for calls a Hand has seen.
    try expectError(error.Diverged, box.js.spawn(source, .{ .deterministic = seeded, .answers = list }));
    // A cell without a seed records nothing.
    var plain = try box.js.spawn("await tools.ask('x')", .{});
    defer plain.deinit();
    try plain.resolve(.{ .id = 1 });
    var none = plain.takeAnswers();
    defer none.deinit();
    try expectEqual(0, none.items.len);
    // Only the Node image carries the bridge that synchronous tools need.
    if (config.node) try replaySync(seeded);
}

const Music = struct {
    tracks: u32 = 0,

    // Count each run, so a replay that runs the action again shows in the count.
    fn track(ctx: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Music = @ptrCast(@alignCast(ctx.?));
        self.tracks += 1;
        if (std.mem.eql(u8, call.input, "\"\"")) return .{ .message = "empty" };
        if (std.mem.eql(u8, call.input, "\"kick\"")) return .{ .value = "\"kick!\"" };
        return .{ .value = "\"hat!\"" };
    }
};

// Sync tool calls record in order with the others, in the first step and after a settle. A
// replay answers them from the tape, and the action runs only past its end.
fn replaySync(seeded: sdk.Deterministic) !void {
    var music: Music = .{};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "music",
        .sync = true,
        .actions = &.{.{ .name = "track", .run = Music.track, .context = &music }},
    })} });
    defer box.deinit();
    const source =
        \\const k = tools.music.track('kick')
        \\const a = await tools.ask(k)
        \\let f = ''
        \\try { tools.music.track('') } catch (error) { f = error.message }
        \\const b = await tools.ask('end')
        \\text(JSON.stringify([k, a, f, b, tools.music.track('hat')]))
    ;
    var cell = try box.js.spawn(source, .{ .deterministic = seeded });
    defer cell.deinit();
    try cell.resolve(.{ .id = 1, .value = "1" });
    var answers = cell.takeAnswers();
    defer answers.deinit();
    try cell.resolve(.{ .id = 2, .value = "2" });
    try host.expectEvent(cell.state().events, 0, "[\"kick!\",1,\"Tool failed\",2,\"hat!\"]");
    try expectEqual(3, music.tracks);
    const list = answers.items;
    try expectEqual(3, list.len);
    try expect(list[0].sync);
    try expectEqual(0, list[0].call.id);
    try expectEqualStrings("music.track", list[0].call.tool);
    try expectEqualStrings("\"kick\"", list[0].call.input);
    try expectEqualStrings("\"kick!\"", list[0].value);
    try expect(!list[1].sync);
    try expectEqualStrings("\"kick!\"", list[1].call.input);
    try expect(list[2].sync);
    try expectEqualStrings("\"\"", list[2].call.input);
    try expectEqualStrings("Tool failed", list[2].message.?);

    var again = try box.js.spawn(source, .{ .deterministic = seeded, .answers = list, .id = "replay-1" });
    defer again.deinit();
    try expectEqual(2, again.state().pending[0].id);
    try expectEqual(3, music.tracks);
    var replayed = again.takeAnswers();
    defer replayed.deinit();
    try expectEqual(3, replayed.items.len);
    try expect(replayed.items[2].sync);
    try again.resolve(.{ .id = 2, .value = "2" });
    try host.expectEvent(again.state().events, 0, "[\"kick!\",1,\"Tool failed\",2,\"hat!\"]");
    try expectEqual(4, music.tracks);

    // A changed sync input, a sync call the answers lack and a sync answer the run never asks
    // for each diverge, in the first step and after a settle.
    var snare = list[0..3].*;
    snare[0].call.input = "\"snare\"";
    const end: sdk.Cell.Answered = .{ .call = .{ .id = 2, .tool = "ask", .input = "\"end\"" } };
    const bad = [_][]const sdk.Cell.Answered{
        &snare, list[1..], &.{ list[0], list[0], list[1] }, &.{ list[0], list[1], end },
    };
    for (bad) |answered|
        try expectError(error.Diverged, box.js.spawn(source, .{ .deterministic = seeded, .answers = answered, .id = "replay-1" }));
    try expectEqual(4, music.tracks);
}

const Quotes = struct {
    last: [64]u8 = undefined,
    len: usize = 0,

    // Keep the last input, so the test reads what the action received.
    fn quote(ctx: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Quotes = @ptrCast(@alignCast(ctx.?));
        self.len = @min(call.input.len, self.last.len);
        @memcpy(self.last[0..self.len], call.input[0..self.len]);
        return .{ .value = "21" };
    }
};

test "tools: an action receives the values of the promises in its input" {
    var quotes: Quotes = .{};
    const market = sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "quote", .run = Quotes.quote, .context = &quotes }},
    });
    var box = try Runtime.create(gpa, io, .{ .tools = &.{market} });
    defer box.deinit();
    // An unawaited call's promise passes as an input, as models often write it.
    var result = try box.js.exec(
        \\const units = tools.market.quote(1)
        \\await tools.fs.writeFile('n.txt', units.then(String))
        \\await tools.market.quote({ units, more: [Promise.resolve(2)] })
        \\const late = Promise.reject(Error('late'))
        \\const refused = await tools.market.quote(late).catch((e) => e.message)
        \\const bytes = await tools.fs.readFile(Promise.resolve('n.txt'))
        \\return [await tools.fs.readFile('n.txt', 'utf8'), bytes.length, refused]
    , .{});
    defer result.deinit();
    try expectEqualStrings("[\"21\",2,\"late\"]", result.value.?);
    try expectEqualStrings("{\"units\":21,\"more\":[2]}", quotes.last[0..quotes.len]);
    // Only the Node image carries the bridge that synchronous tools need.
    if (!config.node) return;
    var music: Music = .{};
    var sync_box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "music",
        .sync = true,
        .actions = &.{.{ .name = "track", .run = Music.track, .context = &music }},
    })} });
    defer sync_box.deinit();
    var refused = try sync_box.js.exec(
        "try { tools.music.track(Promise.resolve('kick')) } catch (e) { return e.message }",
        .{},
    );
    defer refused.deinit();
    try expectEqualStrings(
        "\"music.track is synchronous and cannot wait for a promise in its input\"",
        refused.value.?,
    );
    try expectEqual(0, music.tracks);
}

test "sync: a manual cell waits on an unsupplied sync call and resumes at the call" {
    if (!config.node) return error.SkipZigTest;
    var music: Music = .{};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.javascript(.{}), sdk.tool(.{
        .name = "music",
        .sync = true,
        .actions = &.{.{ .name = "track", .run = Music.track, .context = &music }},
    }) } });
    defer box.deinit();
    // No action answers `tempo`, so its host answers it while the cell waits. The supplied
    // `track` still answers at once.
    const source =
        \\text('start')
        \\const early = tools.ask('early')
        \\const bpm = tools.music.tempo('song')
        \\let refused = ''
        \\try { tools.music.tempo('loud') } catch (error) { refused = error.message }
        \\text(JSON.stringify([bpm, refused, tools.music.track('kick'), await early]))
    ;
    const seeded: sdk.Deterministic = .{ .seed = 9, .started_at = 0 };
    var cell = try box.js.spawn(source, .{ .deterministic = seeded, .id = "turn-1" });
    defer cell.deinit();
    var state = cell.state();
    try expectEqual(.waiting, state.status);
    try expectEqual(2, state.pending.len);
    try expectEqualStrings("ask", state.pending[0].tool);
    try expectEqualStrings("music.tempo", state.pending[1].tool);
    try expectEqualStrings("\"song\"", state.pending[1].input);
    try expectEqual(2, state.pending[1].id);
    // The stop reports the output before the call, then both calls in issue order.
    try expectEqual(3, state.events.len);
    try host.expectEvent(state.events, 0, "start");
    // An answer to the earlier call waits in the cell until the blocked call resumes.
    try cell.resolve(.{ .id = 1, .value = "\"e\"" });
    state = cell.state();
    try expectEqual(.waiting, state.status);
    try expectEqual(1, state.pending.len);
    try expectEqual(0, state.events.len);
    try cell.resolve(.{ .id = 2, .value = "120" });
    state = cell.state();
    try expectEqual(1, state.pending.len);
    try expectEqualStrings("\"loud\"", state.pending[0].input);
    try cell.reject(.{ .id = 3, .message = "too loud" });
    state = cell.state();
    try expectEqual(.ok, state.status);
    try host.expectEvent(state.events, 0, "[120,\"too loud\",\"kick!\",\"e\"]");
    try expectEqual(1, music.tracks);
    // A replay answers the waits from the answers and runs no action again.
    var answers = cell.takeAnswers();
    defer answers.deinit();
    var again = try box.js.spawn(source, .{ .deterministic = seeded, .answers = answers.items, .id = "turn-1" });
    defer again.deinit();
    try expectEqual(.ok, again.state().status);
    try expectEqual(1, music.tracks);
    // An automatic run denies the unsupplied call, as it denies an unknown asynchronous one.
    try host.expectRun(box.js, "try { tools.music.tempo('x') } catch (error) { text(error.message) }", "Host operation denied");
}

test "spawn: next needs an answer each pass, and manual timers stay with the host" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.javascript(.{}), sdk.tool(.{
        .name = "math",
        .actions = &.{.{ .name = "price", .run = host.price }},
    }) } });
    defer box.deinit();
    var stuck = try box.js.spawn("await tools.other()", .{});
    defer stuck.deinit();
    try expect(try stuck.next() != null);
    try expectError(error.NotPaused, stuck.result(null));
    try expectError(error.Unanswered, stuck.next());
    try expectError(error.Closed, stuck.resolve(.{ .id = stuck.state().pending[0].id }));
    var refused: std.Io.Writer.Allocating = .init(gpa);
    defer refused.deinit();
    try expectError(error.WriteFailed, stuck.snapshot(&refused.writer));
    // A host that drives the cell by hand still answers supplied calls itself.
    var hand = try box.js.spawn("text(await tools.math.price())", .{});
    defer hand.deinit();
    try hand.resolve(.{ .id = hand.state().pending[0].id, .value = "3" });
    try host.expectEvent(hand.state().events, 0, "3");
    var timed = try box.js.spawn(
        "await new Promise(r => setTimeout(r, 1)); text('fired')",
        .{ .timers = .manual },
    );
    defer timed.deinit();
    var fired: u32 = 0;
    while (try timed.next()) |state| {
        try expectEqual(1, state.pending[0].timer_ms.?);
        try timed.resolve(.{ .id = state.pending[0].id });
        fired += 1;
    }
    try expectEqual(1, fired);
    var run = try timed.result(null);
    defer run.deinit();
    try host.expectOnly(run, "fired");
    try expectError(error.NotPaused, timed.result(null));
    // A host that owns time decides how long a cell with nothing pending waits.
    var idle = try box.js.spawn("await new Promise(() => {})", .{ .timers = .manual });
    defer idle.deinit();
    const quiet = (try idle.next()).?;
    try expectEqual(sdk.Status.waiting, quiet.status);
    try expectEqual(0, quiet.pending.len);
    try expectEqual(null, quiet.@"error");
    var idle_bytes: std.Io.Writer.Allocating = .init(gpa);
    defer idle_bytes.deinit();
    try idle.snapshot(&idle_bytes.writer);
    try expectError(error.Unanswered, idle.next());
    // The restored cell keeps waiting, though restore leaves timers automatic.
    var thawed = try box.js.restore(idle_bytes.written());
    defer thawed.deinit();
    try expectEqual(sdk.Status.waiting, thawed.state().status);
    try expectEqual(0, thawed.state().pending.len);
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    var failing = try box.js.spawn("text(await tools.math.price()); throw new Error('boom')", .{});
    defer failing.deinit();
    try expect(try failing.next() == null);
    try expectExecError(error.Failed, failing.result(&diag));
    try host.expectText(diag.output, 0, "21");
    try expectEqualStrings("Error: boom", diag.failure.?.message);
}

test "restore: recovers pending calls without repeating effects" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    {
        var cell = try box.js.spawn("store('x', 7); text(await tools.a(load('x')))", .{});
        defer cell.deinit();
        try snapshotOf(&cell, &bytes);
    }
    var restored = try box.js.restore(bytes.written());
    defer restored.deinit();
    // The pending list carries the call. Only the stored value becomes an event.
    try expectEqual(1, restored.state().events.len);
    try expectEqualStrings("7", restored.state().events[0].store.value);
    try expectEqualStrings("7", restored.state().pending[0].input);
    try restored.resolve(.{ .id = restored.state().pending[0].id, .value = "8" });
    try host.expectEvent(restored.state().events, 0, "8");
    try expectError(error.InvalidSnapshot, box.js.restore("not a snapshot"));
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var idle: std.Io.Writer.Allocating = .init(gpa);
    defer idle.deinit();
    try session.snapshot(&idle.writer);
    try expectError(error.InvalidSnapshot, box.js.restore(idle.written()));
    // The checksum holds, but another realm image wrote the bytes: that is a stale snapshot.
    const image = try sdk.images.build(gpa, .{ .scripts = &.{"globalThis.rate = 2"} });
    defer gpa.free(image);
    var other = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .image = image })} });
    defer other.deinit();
    try expectError(error.StaleSnapshot, other.js.restore(bytes.written()));
}

test "restore: reports values stored before the snapshot and keeps them in the result" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    {
        var cell = try box.js.spawn(
            "store('k', 'kept'); store('n', 1); text(await tools.wait()); store('n', 2)",
            .{ .timers = .manual },
        );
        defer cell.deinit();
        try expect(try cell.next() != null);
        try snapshotOf(&cell, &bytes);
    }
    var restored = try box.js.restore(bytes.written());
    defer restored.deinit();
    const first = (try restored.next()).?;
    try expectEqual(2, first.events.len);
    try expectEqualStrings("k", first.events[0].store.key);
    try expectEqualStrings("\"kept\"", first.events[0].store.value);
    try expectEqualStrings("n", first.events[1].store.key);
    try expectEqualStrings("1", first.events[1].store.value);
    try restored.resolve(.{ .id = first.pending[0].id, .value = "\"done\"" });
    try expect(try restored.next() == null);
    var run = try restored.result(null);
    defer run.deinit();
    try host.expectOnly(run, "done");
    try expectEqual(2, run.stored.len);
    try expectEqualStrings("k", run.stored[0].key);
    try expectEqualStrings("\"kept\"", run.stored[0].value);
    try expectEqualStrings("n", run.stored[1].key);
    try expectEqualStrings("2", run.stored[1].value);
}

test "restore: recovers an older call when a paused thaw reaches its next wait" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    {
        var cell = try box.js.spawn(
            \\store('j', 'before')
            \\store('k', 'before')
            \\const p = tools.slow()
            \\await tools.fast()
            \\for (let i = 0; i < 1000; i++) {}
            \\store('k', 'after')
            \\text(await p)
        , .{ .limits = .{ .slice = 1000 } });
        defer cell.deinit();
        try proceedAll(&cell);
        try cell.resolve(.{ .id = 2 });
        try expectEqual(sdk.Status.paused, cell.state().status);
        try snapshotOf(&cell, &bytes);
    }
    var restored = try box.js.restore(bytes.written());
    defer restored.deinit();
    try expectEqual(sdk.Status.paused, restored.state().status);
    try proceedAll(&restored);
    const pending = restored.state().pending;
    try expectEqual(1, pending.len);
    try expectEqualStrings("slow", pending[0].tool);
    try expect(pending[0].omitted);
    // The first wait reports `j` from before the snapshot, and only the slice's write of `k`.
    var j: u32 = 0;
    var k: u32 = 0;
    for (restored.state().events) |event| if (event == .store) {
        if (std.mem.eql(u8, event.store.key, "j")) {
            j += 1;
            try expectEqualStrings("\"before\"", event.store.value);
        }
        if (std.mem.eql(u8, event.store.key, "k")) {
            k += 1;
            try expectEqualStrings("\"after\"", event.store.value);
        }
    };
    try expectEqual(1, j);
    try expectEqual(1, k);
    try restored.resolve(.{ .id = 1, .value = "\"ok\"" });
    try proceedAll(&restored);
    try host.expectEvent(restored.state().events, 0, "ok");
}

fn proceedAll(cell: *sdk.Cell) !void {
    for (0..1000) |_| {
        if (cell.state().status != .paused) return;
        try cell.proceed();
    } else return error.TestUnexpectedResult;
}

test "restore: respects a tighter fuel ceiling and the restore heap" {
    var wide = try Runtime.create(gpa, io, .{});
    defer wide.deinit();
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    {
        var cell = try wide.js.spawn("await tools.stop(); for (let i = 0; i < 100000; i++) {} text(1)", .{});
        defer cell.deinit();
        try snapshotOf(&cell, &bytes);
    }
    var tight = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .limits = .{ .max_checks = 1 } })} });
    defer tight.deinit();
    var limited = try tight.js.restore(bytes.written());
    defer limited.deinit();
    try limited.resolve(.{ .id = 1 });
    try expectEqual(sdk.Limit.fuel, limited.state().limit.?);
    var sliced = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .limits = .{ .slice = 1000 } })} });
    defer sliced.deinit();
    var paused = try sliced.js.restore(bytes.written());
    defer paused.deinit();
    try paused.resolve(.{ .id = 1 });
    try expectEqual(sdk.Status.paused, paused.state().status);
    var small = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .restore_memory_bytes = 1 << 10 })} });
    defer small.deinit();
    try expectError(error.OutOfMemory, small.js.restore(bytes.written()));
}

const Listeners = struct {
    log: host.Log = .{},
    session: *sdk.Session = undefined,
    second: u64 = 0,

    fn first(ctx: ?*anyopaque, event: sdk.Event) void {
        const self: *Listeners = @ptrCast(@alignCast(ctx.?));
        self.log.add(std.ascii.toUpper(host.Log.tag(event)));
    }

    // Remove itself during delivery and register a listener for the next event.
    fn once(ctx: ?*anyopaque, event: sdk.Event) void {
        const self: *Listeners = @ptrCast(@alignCast(ctx.?));
        self.log.add('2');
        std.debug.assert(event != .yield);
        self.session.off(self.second);
        _ = self.session.on(.all, &self.log, host.Log.listen) catch unreachable;
    }
};

test "sessions: delivers effects before tools and detaches each registration independently" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = host.echo }},
    })} });
    defer box.deinit();
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var state: Listeners = .{ .session = &session };
    var turn_log: host.Log = .{};
    const stop = try session.on(.all, &state, Listeners.first);
    state.second = try session.on(.all, &state, Listeners.once);
    const texts = try session.on(.text, &state, Listeners.first);
    var run = try session.exec("text(await tools.market.price(42))", .{
        .host = .{ .actions = true, .context = &turn_log, .on_event = null },
    });
    run.deinit();
    session.off(stop);
    session.off(stop);
    var second = try session.exec("store('x', 1)", .{});
    second.deinit();
    session.off(texts);
    session.off(999);
    // C and O come from the first listener, 2 from the one that removes itself, and the
    // lowercase tags from the listener it adds, which starts with the next event.
    try expectEqualStrings("C2OOos", state.log.written());
    try expectEqualStrings("", turn_log.written());
}

const Detach = struct {
    log: host.Log = .{},
    session: *sdk.Session = undefined,
    middle: u64 = 0,

    fn first(ctx: ?*anyopaque, _: sdk.Event) void {
        const self: *Detach = @ptrCast(@alignCast(ctx.?));
        self.log.add('a');
    }

    fn leave(ctx: ?*anyopaque, _: sdk.Event) void {
        const self: *Detach = @ptrCast(@alignCast(ctx.?));
        self.log.add('b');
        self.session.off(self.middle);
    }

    fn last(ctx: ?*anyopaque, _: sdk.Event) void {
        const self: *Detach = @ptrCast(@alignCast(ctx.?));
        self.log.add('c');
    }
};

test "sessions: a listener that detaches itself leaves the next one in the same delivery" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var state: Detach = .{ .session = &session };
    _ = try session.on(.text, &state, Detach.first);
    state.middle = try session.on(.text, &state, Detach.leave);
    _ = try session.on(.text, &state, Detach.last);
    var run = try session.exec("text('x'); text('y')", .{});
    run.deinit();
    // The first text reaches all three listeners and the second only the two that remain.
    try expectEqualStrings("abcac", state.log.written());
}

test "sessions: scopes the host and narrows tools for one turn" {
    var log: host.Log = .{};
    var other: host.Log = .{};
    var counter: host.Counter = .{};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{
        sdk.javascript(.{ .on_event = host.Log.hook, .context = &log }),
        sdk.tool(.{ .name = "market", .actions = &.{.{ .name = "price", .run = host.Counter.tick, .context = &counter }} }),
        sdk.tool(.{ .name = "rates", .actions = &.{.{ .name = "base", .run = host.price }} }),
    } });
    defer box.deinit();
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var run = try session.exec("text(await tools.market.price())", .{});
    run.deinit();
    try expectEqualStrings("co", log.written());
    try expectError(error.CapabilityDenied, session.exec("", .{ .host = .{ .on_event = host.Log.hook, .context = &other } }));
    try expectError(error.CapabilityDenied, session.spawn("", .{ .host = .{ .on_event = Silent.hook } }));
    var bare = try box.js.session.create(.{ .host = .{} });
    defer bare.deinit();
    try expectError(error.CapabilityDenied, bare.exec("", .{ .host = .{ .actions = true } }));
    const source = "text(await tools.market.price().catch(e => e.message))";
    var rejected = try bare.exec(source, .{});
    defer rejected.deinit();
    try host.expectOnly(rejected, "Unknown tool: market.price");
    try expectExecError(error.Denied, session.exec(source, .{ .tools = &.{"missing"} }));
    try expectExecError(error.Denied, session.exec(source, .{ .tools = &.{"market"} }));
    var narrow = try session.exec(source, .{ .tools = &.{ "js", "rates" } });
    defer narrow.deinit();
    try host.expectOnly(narrow, "Unknown tool: market.price");
    try expectEqual(1, counter.load());
}

const Silent = struct {
    fn hook(_: ?*anyopaque, event: sdk.Event) std.Io.Cancelable!void {
        std.debug.assert(event != .yield or true);
    }
};

test "sessions: keeps a closure and storage across languages, waits and idle checkpoints" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "math",
        .actions = &.{.{ .name = "add", .run = host.echo }},
    })} });
    defer box.deinit();
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    {
        var session = try box.js.session.create(.{
            .all_tools = "[\"math.add\"]",
            .stored = &.{.{ .key = "seed", .value = "40" }},
        });
        defer session.deinit();
        var setup = try session.spawn("let n: number = load('seed'); globalThis.next = () => ++n", .{});
        try expectEqual(sdk.Status.ok, setup.state().status);
        setup.deinit();
        try expect(session.current() == null);
        try session.snapshot(&bytes.writer);
    }
    var restored = try box.js.session.restore(bytes.written());
    defer restored.deinit();
    try expect(restored.current() == null);
    var first = try restored.exec("store('x', await tools[ALL_TOOLS[0]](next() + 1)); text(load('x'))", .{});
    defer first.deinit();
    try host.expectOnly(first, "42");
    try expectEqualStrings("x", first.stored[0].key);
    var second = try restored.exec("store('x', 1); store('x', 2); text([next(), String(next)])", .{});
    defer second.deinit();
    try host.expectOnly(second, "[42,\"() => ++n\"]");
    try expectEqual(1, second.stored.len);
    try expectEqualStrings("2", second.stored[0].value);
}

test "sessions: restores outstanding work without replay and retires old handles" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    const source = "tools.ask('a').then(value => text(value))";
    {
        var session = try box.js.session.create(.{});
        defer session.deinit();
        var turn = try session.spawn(source, .{});
        try expect(session.current() != null);
        try expectError(error.SessionUnavailable, session.spawn(source, .{}));
        try expectExecError(error.SessionUnavailable, session.exec(source, .{}));
        try turn.snapshot(&bytes.writer);
        turn.deinit();
        try expectError(error.SessionUnavailable, session.spawn(source, .{}));
    }
    var restored = try box.js.session.restore(bytes.written());
    defer restored.deinit();
    var turn = restored.current().?;
    try expectEqual(0, turn.state().events.len);
    try expectEqualStrings("\"a\"", turn.state().pending[0].input);
    try expectError(error.UnknownCall, turn.resolve(.{ .id = 9 }));
    try expectError(error.InvalidJson, turn.resolve(.{ .id = 1, .value = "{" }));
    try expectError(error.NotPaused, turn.proceed());
    try turn.resolve(.{ .id = 1, .value = "7" });
    try host.expectEvent(turn.state().events, 0, "7");
    try expect(restored.current() == null);
    var next = try restored.spawn(source, .{});
    defer next.deinit();
    try expectError(error.SessionUnavailable, turn.resolve(.{ .id = 1, .value = "8" }));
    try expectError(error.SessionUnavailable, turn.reject(.{ .id = 1, .message = "x" }));
    try expectError(error.SessionUnavailable, turn.proceed());
    var dead: std.Io.Writer.Allocating = .init(gpa);
    defer dead.deinit();
    try expectError(error.WriteFailed, turn.snapshot(&dead.writer));
    try expectEqualStrings("Session unavailable.", turn.state().@"error".?.message);
    turn.deinit();
    try next.reject(.{ .id = next.state().pending[0].id, .message = "no" });
    // The turn's last expression is the call's promise, so its value awaits the rejection.
    try expectEqual(sdk.Status.failed, next.state().status);
    try expectEqualStrings("Error: no", next.state().@"error".?.message);
}

test "sessions: resumes a paused turn and recovers from guest errors" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    {
        var session = try box.js.session.create(.{});
        defer session.deinit();
        var turn = try session.spawn("for (let i = 0; i < 10000; i++) {} text(5)", .{ .limits = .{ .slice = 500 } });
        defer turn.deinit();
        try expectEqual(sdk.Status.paused, turn.state().status);
        try session.snapshot(&bytes.writer);
    }
    var restored = try box.js.session.restore(bytes.written());
    defer restored.deinit();
    var turn = restored.current().?;
    defer turn.deinit();
    for (0..1000) |_| {
        if (turn.state().status != .paused) break;
        try turn.proceed();
    }
    try host.expectEvent(turn.state().events, 0, "5");
    var set = try restored.exec("globalThis.x = 3", .{});
    set.deinit();
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    for ([_][]const u8{ "const =", "throw new Error('bad')" }) |bad| {
        try expectExecError(error.Failed, restored.exec(bad, .{ .diagnostics = &diag }));
        var read = try restored.exec("text(globalThis.x)", .{});
        defer read.deinit();
        try host.expectOnly(read, "3");
    }
    var idle: std.Io.Writer.Allocating = .init(gpa);
    defer idle.deinit();
    try restored.snapshot(&idle.writer);
    try expectExecError(error.Limited, restored.exec("for(;;){}", .{ .limits = .{ .max_checks = 1 } }));
    try expectError(error.WriteFailed, restored.snapshot(&idle.writer));
    try expectError(error.SessionUnavailable, restored.spawn("", .{}));
    var again = try box.js.session.restore(idle.written());
    defer again.deinit();
    var read = try again.exec("text(globalThis.x)", .{});
    defer read.deinit();
    try host.expectOnly(read, "3");
}

test "sessions: requires a checkpoint after cancellation during a tool wait" {
    var gate: host.Gate = .{};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{
        .name = "gate",
        .actions = &.{.{ .name = "hold", .run = host.Gate.hold, .context = &gate }},
    })} });
    defer box.deinit();
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var wait = try io.concurrent(sdk.Session.exec, .{ &session, "await tools.gate.hold()", sdk.TurnOptions{} });
    try gate.entered(io);
    try expectError(error.Canceled, wait.cancel(io));
    try expectError(error.SessionUnavailable, session.spawn("", .{}));
    try expect(session.current() == null);
}

test "sessions: bounds reports and reports a host hook's cancellation" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .max_report_bytes = 4096 })} });
    defer box.deinit();
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    // A report past the bound after a wait stops the turn at the output limit.
    const big = "try { await tools.none() } catch {} text('x'.repeat(8192))";
    try expectExecError(error.Limited, session.exec(big, .{ .diagnostics = &diag }));
    try expectEqual(sdk.Limit.output_bytes, diag.limit.?);
    // The first report of a turn stops at the same limit.
    var first = try box.js.session.create(.{});
    defer first.deinit();
    const oversized = first.exec("text('x'.repeat(8192))", .{ .diagnostics = &diag });
    try expectExecError(error.Limited, oversized);
    try expectEqual(sdk.Limit.output_bytes, diag.limit.?);
    try expectError(error.ReportLimit, box.js.spawn("text('x'.repeat(8192))", .{}));
    var cancel = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .on_event = Refuse.hook })} });
    defer cancel.deinit();
    var refused = try cancel.js.session.create(.{});
    defer refused.deinit();
    try expectExecError(error.Canceled, refused.exec("text(1)", .{}));
}

const Refuse = struct {
    fn hook(_: ?*anyopaque, event: sdk.Event) std.Io.Cancelable!void {
        if (event == .output) return error.Canceled;
    }
};

test "zembed:cell: attaches immutable context to one cell and hides it from children" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var cell = try box.js.spawn(
        \\import * as cell from 'zembed:cell'
        \\text([cell.context.root, Object.isFrozen(cell.context.tags), Object.keys(cell)])
    , .{ .context = "{\"root\":\"/\",\"tags\":[\"a\"]}" });
    defer cell.deinit();
    try host.expectEvent(cell.state().events, 0, "[\"/\",true,[\"context\",\"emit\",\"bytes\"]]");
    var session = try box.js.session.create(.{ .context = "{\"n\":21}" });
    defer session.deinit();
    var first = try session.exec("globalThis.first = (await import('zembed:cell')).context", .{});
    first.deinit();
    if (!config.intl) {
        var turn = try session.exec(
            \\import * as cell from 'zembed:cell'
            \\const child = await tools.js.exec("import * as cell from 'zembed:cell'; text(String(cell.context))")
            \\text([cell.context === first, cell.context.n * 2, child.output[0].text])
        , .{});
        defer turn.deinit();
        try host.expectOnly(turn, "[true,42,\"undefined\"]");
    }
    const length = "import * as cell from 'zembed:cell'; text(cell.context.length)";
    const full = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(full);
    @memset(full, 'x');
    full[0] = '"';
    full[full.len - 1] = '"';
    var big = try box.js.spawn(length, .{ .context = full });
    defer big.deinit();
    try host.expectEvent(big.state().events, 0, "1048574");
    const over = try gpa.alloc(u8, (1 << 20) + 1);
    defer gpa.free(over);
    @memset(over, ' ');
    try expectError(error.Limit, box.js.spawn(length, .{ .context = over }));
    try expectError(error.InvalidJson, box.js.spawn(length, .{ .context = "() => 1" }));
    try expectError(error.Limit, box.js.session.create(.{ .context = over }));
}

test "zembed:cell: delivers ordered messages as events and keeps them out of the result" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var log: host.Log = .{};
    _ = try session.on(.message, &log, host.Log.listen);
    _ = try session.on(.timer, &log, host.Log.listen);
    var run = try session.exec(
        \\import * as cell from 'zembed:cell'
        \\cell.emit('start')
        \\text('between')
        \\await new Promise((resolve) => setTimeout(resolve, 1))
        \\cell.emit('progress', { done: [1, 2] })
    , .{});
    defer run.deinit();
    try host.expectOnly(run, "between");
    try expectEqualStrings("mTm", log.written());
}

test "zembed:cell: hands each byte handle to one cell once" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    const take =
        \\import * as cell from 'zembed:cell'
        \\const first = await tools.wait().then(() => cell.bytes.take('input'))
        \\let again
        \\try { cell.bytes.take('input') } catch (error) { again = error.message }
        \\text([Array.from(first), again])
    ;
    var owner = try box.js.spawn(take, .{ .bytes = &.{.{ .name = "input", .data = "\x04\x02" }} });
    defer owner.deinit();
    var other = try box.js.spawn(take, .{});
    defer other.deinit();
    try other.resolve(.{ .id = 1 });
    try expectEqual(sdk.Status.failed, other.state().status);
    try expect(std.mem.indexOf(u8, other.state().@"error".?.message, "No bytes named \"input\"") != null);
    // A snapshot keeps the handles the guest has not taken.
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    try snapshotOf(&owner, &bytes);
    var restored = try box.js.restore(bytes.written());
    defer restored.deinit();
    try restored.resolve(.{ .id = 1 });
    try host.expectEvent(restored.state().events, 0, "[[4,2],\"No bytes named \\\"input\\\". Each handle can be taken once.\"]");
    const size = "import * as cell from 'zembed:cell'; text(cell.bytes.take('x').length)";
    const data = try gpa.alloc(u8, (8 << 20) - 1);
    defer gpa.free(data);
    @memset(data, 0);
    // The Intl realm and 8 MiB of bytes exceed the 64 MiB heap.
    if (!config.intl) {
        var full = try box.js.spawn(size, .{ .bytes = &.{.{ .name = "x", .data = data }} });
        defer full.deinit();
        try host.expectEvent(full.state().events, 0, "8388607");
    }
    try expectError(error.Limit, box.js.spawn(size, .{ .bytes = &.{.{ .name = "xy", .data = data }} }));
    var many: [257]sdk.Bytes = undefined;
    var names: [257][4]u8 = undefined;
    for (&many, &names, 0..) |*handle, *name, i| {
        handle.* = .{ .name = std.fmt.bufPrint(name, "{d}", .{i}) catch unreachable, .data = "" };
    }
    try expectError(error.Limit, box.js.spawn(size, .{ .bytes = &many }));
    try expectExecError(error.Limit, box.js.exec(size, .{ .bytes = &many }));
    var session = try box.js.session.create(.{ .bytes = &.{.{ .name = "input", .data = "\x09" }} });
    defer session.deinit();
    var turn = try session.exec("import * as cell from 'zembed:cell'; text(Array.from(cell.bytes.take('input')))", .{});
    defer turn.deinit();
    try host.expectOnly(turn, "[9]");
    var fresh = try box.js.exec(size, .{ .bytes = &.{.{ .name = "x", .data = "abc" }} });
    defer fresh.deinit();
    try host.expectOnly(fresh, "3");
}

test "exec: keeps the output written before a fuel stop" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    try expectExecError(error.Limited, box.js.exec("text('a'); await 0; text('b'); for (;;) {}", .{
        .limits = .{ .fuel = 50_000 },
        .diagnostics = &diag,
    }));
    try expectEqual(sdk.Limit.fuel, diag.limit.?);
    try expectEqual(2, diag.output.len);
    try expectEqualStrings("a", diag.output[0].text);
    try expectEqualStrings("b", diag.output[1].text);
}

const Operations = struct {
    seen: [8][64]u8 = undefined,
    lengths: [8]u32 = @splat(0),
    count: std.atomic.Value(u32) = .init(0),

    // Record the call's operation ID, then answer with it.
    fn record(ctx: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const self: *Operations = @ptrCast(@alignCast(ctx.?));
        const slot = self.count.fetchAdd(1, .monotonic);
        assert(slot < self.seen.len);
        @memcpy(self.seen[slot][0..call.operation_id.len], call.operation_id);
        self.lengths[slot] = @intCast(call.operation_id.len);
        return .{ .value = "1" };
    }

    // Record, then call the leaf twice under the caller's ID.
    fn nest(ctx: ?*anyopaque, io_: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        _ = try record(ctx, io_, call);
        for (0..2) |_| _ = call.runtime.invoke(.{ .name = "ops.leaf" }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return .{ .message = @errorName(err) },
        };
        return .{ .value = "2" };
    }

    fn has(self: *const Operations, id: []const u8) bool {
        for (self.seen[0..self.count.load(.monotonic)], self.lengths[0..self.count.load(.monotonic)]) |*seen, len| {
            if (std.mem.eql(u8, seen[0..len], id)) return true;
        }
        return false;
    }
};

const assert = std.debug.assert;

test "operation ids: the run's id, then each enclosing call number, stable across a checkpoint" {
    var ops: Operations = .{};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{ .name = "ops", .actions = &.{
        .{ .name = "leaf", .run = Operations.record, .context = &ops },
        .{ .name = "nest", .run = Operations.nest, .context = &ops },
    } })} });
    defer box.deinit();
    // Automatic dispatch: a root call, a child's call, and an action's own two calls.
    var run = try box.js.exec(
        \\await tools.ops.leaf()
        \\await tools.js.exec('await tools.ops.leaf()')
        \\await tools.ops.nest()
    , .{ .id = "turn-7" });
    defer run.deinit();
    try expectEqual(5, ops.count.load(.monotonic));
    for ([_][]const u8{ "turn-7/1", "turn-7/2/1", "turn-7/3", "turn-7/3/1", "turn-7/3/2" }) |id|
        try expect(ops.has(id));
    // Manual pending calls: a root call and a child's call keep their lineage after a restore.
    const source =
        \\await Promise.all([tools.inspect('root'), tools.js.exec("return await tools.inspect('A')")])
    ;
    var cell = try box.js.spawn(source, .{ .id = "turn-8" });
    defer cell.deinit();
    const wait = (try cell.next()) orelse return error.MissingWait;
    try expectEqual(2, wait.pending.len);
    var ids: [2][]const u8 = .{ wait.pending[0].operation_id, wait.pending[1].operation_id };
    if (std.mem.lessThan(u8, ids[1], ids[0])) std.mem.swap([]const u8, &ids[0], &ids[1]);
    try expectEqualStrings("turn-8/1", ids[0]);
    try expectEqualStrings("turn-8/2/1", ids[1]);
    const saved = try cell.checkpoint();
    defer gpa.free(saved);
    var next = try Runtime.create(gpa, io, .{ .tools = &.{sdk.tool(.{ .name = "ops", .actions = &.{
        .{ .name = "leaf", .run = Operations.record, .context = &ops },
        .{ .name = "nest", .run = Operations.nest, .context = &ops },
    } })} });
    defer next.deinit();
    var resumed = try next.js.restoreCheckpoint(saved, &.{});
    defer resumed.deinit();
    const again = (try resumed.next()) orelse return error.MissingWait;
    try expectEqual(2, again.pending.len);
    for (again.pending, wait.pending) |restored, original|
        try expectEqualStrings(original.operation_id, restored.operation_id);
    // A run without an id takes 16 random hex digits.
    var fresh = try box.js.spawn("await tools.inspect()", .{});
    defer fresh.deinit();
    const first = (try fresh.next()) orelse return error.MissingWait;
    try expectEqual(16 + "/1".len, first.pending[0].operation_id.len);
    try expect(std.mem.endsWith(u8, first.pending[0].operation_id, "/1"));
}

test "py: an exception thrown into a generator chains to its handled exception" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The delegate holds no exception, so the throw chains to its delegator's KeyError.
    try expectPython(box.py,
        \\def sub():
        \\    yield 1
        \\def g():
        \\    try:
        \\        raise KeyError(3)
        \\    except KeyError:
        \\        yield from sub()
        \\c = g(); next(c)
        \\try:
        \\    c.throw(TypeError)
        \\except TypeError as e:
        \\    print(repr(e.__context__))
    , 0, "KeyError(3)\n", "");
}

test "py: a throw chains only to an exception its generators handle" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The caller's KeyError(1) is not the generator's, so KeyError(2) keeps no context. The
    // three-argument form warns and checks its value and traceback.
    try expectPython(box.py,
        \\import warnings
        \\def g(exc):
        \\    try:
        \\        yield
        \\    finally:
        \\        raise exc
        \\x = g(KeyError(3))
        \\next(x)
        \\try:
        \\    raise KeyError(1)
        \\except KeyError:
        \\    try:
        \\        x.throw(KeyError(2))
        \\    except KeyError as e:
        \\        print(repr(e), repr(e.__context__), repr(e.__context__.__context__))
        \\def h():
        \\    yield
        \\with warnings.catch_warnings(record=True) as seen:
        \\    warnings.simplefilter('always')
        \\    y = h()
        \\    next(y)
        \\    try:
        \\        y.throw(ValueError, ValueError(5), None)
        \\    except ValueError as e:
        \\        print(repr(e), seen[0].category.__name__)
        \\    for args in [(ValueError, ValueError(6), 32), (ValueError(7), ValueError(8))]:
        \\        y = h()
        \\        next(y)
        \\        try:
        \\            y.throw(*args)
        \\        except TypeError as e:
        \\            print(e)
    , 0, "KeyError(3) KeyError(2) None\nValueError(5) DeprecationWarning\n" ++
        "throw() third argument must be a traceback object\n" ++
        "instance exception may not have a separate value\n", "");
}

test "py: atexit callbacks run when the program ends" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The callbacks run last registered first, after `sys.exit`, which keeps its status.
    try expectPython(box.py,
        \\import atexit, sys
        \\atexit.register(print, "saved")
        \\atexit.register(lambda: print("first"))
        \\print("working")
        \\sys.exit(4)
    , 4, "working\nfirst\nsaved\n", "");
}

test "py: select and poll wake when another thread makes a socket readable" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The writer sleeps first, so each wait blocks until the writer thread runs.
    try expectPython(box.py,
        \\import _socket, _thread, select, time
        \\a, b = _socket.socketpair()
        \\done = _thread.allocate_lock()
        \\def later(data):
        \\    time.sleep(0.5)
        \\    b.send(data)
        \\done.acquire()
        \\_thread.start_new_thread(lambda: (later(b'x'), done.release()), ())
        \\r, w, x = select.select([a], [], [], 10)
        \\print(r == [a], a.recv(1))
        \\done.acquire()
        \\p = select.poll()
        \\p.register(a, select.POLLIN)
        \\_thread.start_new_thread(lambda: (later(b'y'), done.release()), ())
        \\print(p.poll(10000) == [(a.fileno(), select.POLLIN)], a.recv(1))
        \\done.acquire()
    , 0, "True b'x'\nTrue b'y'\n", "");
}

test "py: each thread reads and sets its own context variables" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The worker sets the variable and then waits, so the main thread reads it while the
    // worker's context would still be current if the two threads shared one.
    try expectPython(box.py,
        \\import contextvars, threading
        \\var = contextvars.ContextVar('v', default='unset')
        \\var.set('main')
        \\ready = threading.Event()
        \\go = threading.Event()
        \\def work():
        \\    print('thread starts with', var.get())
        \\    var.set('thread')
        \\    ready.set()
        \\    go.wait()
        \\    print('thread sees', var.get())
        \\t = threading.Thread(target=work)
        \\t.start()
        \\ready.wait()
        \\print('main sees', var.get())
        \\go.set()
        \\t.join()
        \\print('main sees', var.get())
    , 0,
        \\thread starts with unset
        \\main sees main
        \\thread sees thread
        \\main sees main
        \\
    , "");
}

test "py: a finalizer that closes a socket runs before every thread waits" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython runs `__del__` at `del`, which closes `b` and ends the reader's `recv`. Here a
    // collection runs the finalizer once every thread waits.
    try expectPython(box.py,
        \\import socket, threading
        \\class Holder:
        \\    def __init__(self, sock):
        \\        self.sock = sock
        \\    def __del__(self):
        \\        self.sock.close()
        \\a, b = socket.socketpair()
        \\h = Holder(b)
        \\got = []
        \\t = threading.Thread(target=lambda: got.append(a.recv(10)))
        \\t.start()
        \\del b, h
        \\t.join()
        \\print(got)
    , 0, "[b'']\n", "");
}

test "py: except* splits a group among its clauses and raises the rest again" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A clause that raises again keeps the group's shape, and a new exception joins the rest.
    try expectPython(box.py,
        \\def f():
        \\    try:
        \\        raise ExceptionGroup("eg", [ValueError(1), TypeError(2), ValueError(3)])
        \\    except* ValueError as e:
        \\        print("match", repr(e))
        \\        raise
        \\    except* TypeError:
        \\        pass
        \\try:
        \\    f()
        \\except ExceptionGroup as e:
        \\    print("out", repr(e))
        \\def g():
        \\    try:
        \\        raise ExceptionGroup("eg", [ValueError(1), TypeError(2)])
        \\    except* ValueError:
        \\        raise KeyError(5)
        \\try:
        \\    g()
        \\except ExceptionGroup as e:
        \\    print("out2", repr(e), repr(e.exceptions[0].__context__))
        \\try:
        \\    raise ValueError(7)
        \\except* ValueError as e:
        \\    print("naked", repr(e))
    , 0, "match ExceptionGroup('eg', [ValueError(1), ValueError(3)])\n" ++
        "out ExceptionGroup('eg', [ValueError(1), ValueError(3)])\n" ++
        "out2 ExceptionGroup('', [KeyError(5), ExceptionGroup('eg', [TypeError(2)])])" ++
        " ExceptionGroup('eg', [ValueError(1)])\n" ++
        "naked ExceptionGroup('', (ValueError(7),))\n", "");
}

test "py: a child reads its stdin after the parent writes it" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The waiting thread lets the main one write and close the child's stdin first, and the
    // child reads bytes that are not UTF-8. A full non-blocking pipe stops a write short.
    try expectPython(box.py,
        \\import _posixsubprocess, _thread, posix, sys
        \\exe = sys.executable.encode()
        \\code = b'import sys; sys.stdout.buffer.write(sys.stdin.buffer.read()[::-1])'
        \\r0, w0 = posix.pipe()
        \\r1, w1 = posix.pipe()
        \\er, ew = posix.pipe()
        \\pid = _posixsubprocess.fork_exec(
        \\    [exe, b'-c', code], [exe], True, (ew,), None, None, r0, w0, r1, w1, -1, -1, er, ew,
        \\    False, False, -1, None, None, -1, -1, None)
        \\for fd in (r0, w1, ew, er):
        \\    posix.close(fd)
        \\exited = []
        \\started, done = _thread.allocate_lock(), _thread.allocate_lock()
        \\started.acquire()
        \\done.acquire()
        \\def wait():
        \\    started.release()
        \\    exited.append(posix.waitid(posix.P_PID, pid, posix.WEXITED | posix.WNOWAIT).si_status)
        \\    done.release()
        \\_thread.start_new_thread(wait, ())
        \\started.acquire()
        \\posix.write(w0, b'\xed\xb2\x80abc\xe2')
        \\posix.close(w0)
        \\done.acquire()
        \\print(exited, posix.read(r1, 100))
        \\posix.waitpid(pid, 0)
        \\r, w = posix.pipe()
        \\posix.set_blocking(w, False)
        \\print(posix.write(w, b'x' * 100000))
        \\try:
        \\    posix.write(w, b'y')
        \\except BlockingIOError as e:
        \\    print('full', e.errno)
    , 0, "[0] b'\\xe2cba\\x80\\xb2\\xed'\n65536\nfull 11\n", "");
}

test "py: epoll reports an edge-triggered socket once per rising event" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The second poll finds no new edge, and `fromfd` shares the interest list.
    try expectPython(box.py,
        \\import _socket, select
        \\a, b = _socket.socketpair()
        \\ep = select.epoll()
        \\ep.register(a.fileno(), select.EPOLLIN | select.EPOLLOUT | select.EPOLLET)
        \\print(ep.poll(0) == [(a.fileno(), select.EPOLLOUT)], ep.poll(0))
        \\b.send(b'x')
        \\print(ep.poll(0) == [(a.fileno(), select.EPOLLIN | select.EPOLLOUT)])
        \\shared = select.epoll.fromfd(ep.fileno())
        \\shared.unregister(a.fileno())
        \\print(ep.poll(0))
        \\ep.close()
        \\print(ep.closed)
    , 0, "True []\nTrue\n[]\nTrue\n", "");
}

test "py: a nested interpreter's flags follow its options and environment" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // `-E` hides PYTHONDEVMODE, and `-I` isolates the child and keeps its path safe.
    try expectPython(box.py,
        \\import gc, sys
        \\_native = gc._native
        \\fields = 'dev_mode ignore_environment isolated safe_path'.split()
        \\show = f'import sys; print(*(getattr(sys.flags, n) for n in {fields!r}))'
        \\for opts in ([], ['-E'], ['-I', '-X', 'dev']):
        \\    argv = [sys.executable] + opts + ['-c', show]
        \\    r = _native.run_python(argv, '/work', ['PYTHONDEVMODE=1'], b'', False, [])
        \\    print(r[1].decode(), end='')
    , 0, "True 0 0 False\nFalse 1 0 False\nTrue 1 1 True\n", "");
}

test "py: a UDP datagram past 65,507 bytes fails with EMSGSIZE" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The largest IPv4 payload still arrives whole.
    try expectPython(box.py,
        \\import _socket
        \\s = _socket.socket(_socket.AF_INET, _socket.SOCK_DGRAM)
        \\s.bind(('127.0.0.1', 0))
        \\try:
        \\    s.sendto(b'x' * 65508, s.getsockname())
        \\except OSError as e:
        \\    print(e)
        \\print(s.sendto(b'x' * 65507, s.getsockname()), len(s.recv(70000)))
    , 0, "[Errno 90] Message too long\n65507 65507\n", "");
}

test "py: a class's private parameters and locals bind under their mangled names" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A keyword-only default keeps the mangled name its parameter binds.
    try expectPython(box.py,
        \\class C:
        \\    def f(self, __y=2, *, __z=3):
        \\        __x = 1
        \\        return sorted(locals()), __x + __y + __z
        \\print(C().f(), C.f.__kwdefaults__)
    , 0, "(['_C__x', '_C__y', '_C__z', 'self'], 6) {'_C__z': 3}\n", "");
}

test "py: _operator._compare_digest stays unbound on a class" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // `test_hmac` stores it as a class attribute and calls it through `self`.
    try expectPython(box.py,
        \\import _operator
        \\class C:
        \\    digest = _operator._compare_digest
        \\print(C().digest(b'a', b'a'), C.digest is _operator._compare_digest)
    , 0, "True True\n", "");
}

test "py: str() and format() call a subclass's own __str__" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // An empty spec formats through `str`, and `object.__str__` reads `__repr__`.
    try expectPython(box.py,
        \\class S(str):
        \\    def __str__(self): return 'Z'
        \\class I(int):
        \\    def __str__(self): return 'X'
        \\class O(str):
        \\    __str__ = object.__str__
        \\    def __repr__(self): return 'R'
        \\print(str(S('a')), format(S('a')), f'{I(1)}', format(I(1), 'd'), str(O('a')))
    , 0, "Z Z X 1 R\n", "");
}

test "py: del on a class runs its metaclass's __delattr__" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A missing class attribute reports the class as a type object.
    try expectPython(box.py,
        \\class Meta(type):
        \\    def __delattr__(cls, name):
        \\        print('guard', name)
        \\class C(metaclass=Meta):
        \\    x = 1
        \\del C.x
        \\class D: pass
        \\try:
        \\    del D.missing
        \\except AttributeError as e:
        \\    print(e)
    , 0, "guard x\ntype object 'D' has no attribute 'missing'\n", "");
}

test "py: a method descriptor binds through __get__" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // `enum` treats a member that shadows `str.title` as a descriptor only when it has one.
    try expectPython(box.py,
        \\title = str.__dict__['title']
        \\print(title.__get__('ab')(), title.__get__(None, str) is str.title)
        \\try:
        \\    title.__get__(1)
        \\except TypeError as e:
        \\    print(e)
    , 0, "Ab True\ndescriptor 'title' for 'str' objects doesn't apply to a 'int' object\n", "");
}

test "py: vars() without arguments returns a class body's namespace" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A store through the result defines a class attribute.
    try expectPython(box.py,
        \\class N:
        \\    ns = vars()
        \\    ns['made'] = 1
        \\print(N.made)
    , 0, "1\n", "");
}

test "py: type.__setattr__ through a metaclass hook sets __qualname__" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // `EnumType.__setattr__` defers to `super().__setattr__`, which writes the class's field.
    try expectPython(box.py,
        \\class Meta(type):
        \\    def __setattr__(cls, name, value):
        \\        super().__setattr__(name, value)
        \\class E(metaclass=Meta):
        \\    pass
        \\E.__qualname__ = 'Outer.E'
        \\print(E.__qualname__, E.__dict__.get('__qualname__'))
    , 0, "Outer.E None\n", "");
}

test "py: str() checks the types of its encoding and errors" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Both checks run before any decoding.
    try expectPython(box.py,
        \\for args in ((len,), ('ascii', 9)):
        \\    try:
        \\        str(b'2', *args)
        \\    except TypeError as e:
        \\        print(e)
    , 0, "str() argument 'encoding' must be str, not builtin_function_or_method\n" ++
        "str() argument 'errors' must be str, not int\n", "");
}

test "py: a set subclass orders against a set by its keys" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A subclass's instance is no builtin, so the comparison runs through set's own dunders.
    try expectPython(box.py,
        \\class SetSubclass(set): pass
        \\print(set() >= SetSubclass(), SetSubclass([1]) < set([1, 2]))
        \\print(frozenset([1]) != SetSubclass([1]))
    , 0, "True True\nFalse\n", "");
}

test "py: printf-style %a, %r and float conversions match ascii() and format()" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The native path formats these, and the prelude keeps the flags it lacks.
    try expectPython(box.py,
        \\print('%a|%r|%.12g|%5.2f|%e|%-6.1f|%g' % ('é', 'x', 1/3, 2.5, 10, -0.25, 1e20))
        \\print(ascii('é\U0001f600\u3000'), '%s %.3g' % (1.5, 2))
    , 0, "'\\xe9'|'x'|0.333333333333| 2.50|1.000000e+01|-0.2  |1e+20\n" ++
        "'\\xe9\\U0001f600\\u3000' 1.5 2\n", "");
}

test "py: _lzma writes LZMA1 as liblzma does and runs delta and x86 filter chains" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Three literals and the end marker match liblzma's bytes, which find no match to code.
    try expectPython(box.py,
        \\import _lzma
        \\c = _lzma.LZMACompressor(_lzma.FORMAT_ALONE)
        \\d = c.compress(b'abc') + c.flush()
        \\print(d.hex())
        \\x = _lzma.LZMADecompressor()
        \\print(x.decompress(d), x.eof, x.check)
        \\f = [{'id': _lzma.FILTER_DELTA, 'dist': 4}, {'id': _lzma.FILTER_X86},
        \\     {'id': _lzma.FILTER_LZMA1}]
        \\data = b'\xe8\x10\x00\x00\x00' * 3 + bytes(range(40))
        \\c = _lzma.LZMACompressor(_lzma.FORMAT_RAW, filters=f)
        \\x = _lzma.LZMADecompressor(_lzma.FORMAT_RAW, filters=f)
        \\print(x.decompress(c.compress(data) + c.flush()) == data)
        \\print(_lzma._decode_filter_properties(_lzma.FILTER_LZMA1, b']\x00\x00\x80\x00'))
        \\c = _lzma.LZMACompressor(_lzma.FORMAT_ALONE)
        \\print(_lzma.LZMADecompressor().decompress(c.compress(bytes(999)) + c.flush()) == bytes(999))
    , 0, "5d00008000ffffffffffffffff00309888a44a8e9ffff6638000\nb'abc' True 0\nTrue\n" ++
        "{'id': 4611686018427387905, 'lc': 3, 'lp': 0, 'pb': 2, 'dict_size': 8388608}\nTrue\n", "");
}

test "py: appending text to a file of other bytes leaves them unread" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // zipfile's tests append text to an archive, whose bytes are no UTF-8.
    try expectPython(box.py,
        \\open('archive', 'wb').write(b'PK\xfb\xff')
        \\with open('archive', 'a', encoding='utf-8') as f:
        \\    f.write('\r\n')
        \\print(open('archive', 'rb').read())
    , 0, "b'PK\\xfb\\xff\\r\\n'\n", "");
}

test "py: getattr takes a str subclass name that hashes as str" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A base's `__hash__` marks the class, though `str.__hash__` comes first, as in StrEnum.
    try expectPython(box.py,
        \\class Base:
        \\    def __hash__(self): return 0
        \\class Name(str, Base): pass
        \\class C: pass
        \\c = C()
        \\c.openssl = 1
        \\print(getattr(c, Name('openssl')), hasattr(c, Name('openssl')), getattr(c, Name('x'), 0))
        \\setattr(c, Name('openssl'), 2)
        \\print(c.openssl)
        \\delattr(c, Name('openssl'))
        \\print(hasattr(c, 'openssl'))
    , 0, "1 True 0\n2\nFalse\n", "");
}

test "py: operator.index refuses an object without __index__ with a TypeError" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The type's `__index__` decides, so None raises no AttributeError.
    try expectPython(box.py,
        \\import _operator
        \\class N:
        \\    def __index__(self): return 7
        \\print(_operator.index(N()), _operator.index(True))
        \\for v in (None, 2.5):
        \\    try: _operator.index(v)
        \\    except TypeError as e: print(e)
    , 0, "7 1\n'NoneType' object cannot be interpreted as an integer\n" ++
        "'float' object cannot be interpreted as an integer\n", "");
}

test "py: _hashlib computes HMAC, PBKDF2 and scrypt, and its types refuse attributes" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The key of 100 bytes passes MD5's block, so HMAC hashes it first.
    try expectPython(box.py,
        \\import _hashlib, hashlib, _md5
        \\h = _hashlib.hmac_new(b'key', b'The quick brown fox', digestmod='sha256')
        \\c = h.copy()
        \\c.update(b'!')
        \\print(h.name, h.hexdigest(), c.hexdigest()[:16])
        \\print(_hashlib.hmac_digest(b'k' * 100, b'msg', _hashlib.openssl_md5).hex())
        \\print(hashlib.pbkdf2_hmac('sha1', b'password', b'salt', 2).hex())
        \\print(_hashlib.scrypt(b'password', salt=b'NaCl', n=16, r=2, p=3, dklen=24).hex())
        \\try:
        \\    _md5.MD5Type.value = 1
        \\except TypeError as e:
        \\    print('immutable type' in str(e))
        \\try:
        \\    _hashlib.HMAC()
        \\except TypeError as e:
        \\    print(e)
    , 0, "hmac-sha256 203d1e5cedd2d18f8c5a3beff0bd9c1ebcb97097dfcb288c46b00c9227fde2c0 " ++
        "5de193cc776e3bac\na908a4d5326a80f4b50c9a1951513b67\n" ++
        "ea6c014dc72d6f8ccd1ed92ace1d41f0d8de8957\n" ++
        "6c8185aa3a0815f887ade75aa9d70b1732181a1bc1515e8d\nTrue\n" ++
        "cannot create '_hashlib.HMAC' instances\n", "");
}

test "py: mmap maps a file through to its bytes and keeps an anonymous map in memory" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // A shared map writes the file at once, so the file shows the change before close.
    try expectPython(box.py,
        \\import mmap
        \\with open('data', 'wb') as f:
        \\    f.write(b'0123456789' * 2)
        \\with open('data', 'r+b') as f:
        \\    m = mmap.mmap(f.fileno(), 0)
        \\m[0:3] = b'abc'
        \\m.seek(5)
        \\print(m.read(3), m.find(b'9'), m.rfind(b'9'), m[::7], len(m))
        \\print(open('data', 'rb').read(6))
        \\m.resize(4)
        \\m.close()
        \\print(open('data', 'rb').read(), m.closed, repr(m))
        \\a = mmap.mmap(-1, 8)
        \\a.write(b'xyz')
        \\a.move(4, 0, 3)
        \\print(a[:], list(a)[:2], a.find(b'z', 3))
        \\r = mmap.mmap(-1, 4, access=mmap.ACCESS_READ)
        \\try:
        \\    r[0] = 1
        \\except TypeError as e:
        \\    print(e)
    , 0, "b'567' 9 19 b'a74' 20\nb'abc345'\nb'abc3' True <mmap.mmap closed=True>\n" ++
        "b'xyz\\x00xyz\\x00' [b'x', b'y'] 6\nmmap can't modify a readonly memory map.\n", "");
}

test "py: str and bytes split from the right, check arity and bound their searches" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Bytes count no 0x1C as whitespace and no \v as a line break, where str counts both.
    try expectPython(box.py,
        \\import sys
        \\print('abbbc'.rsplit('bb'), b'abbbc'.rsplit(b'bb'), '  a  b'.rsplit(None, 1))
        \\print(b'a\x1cb'.split(), b'a\x0bb\rc'.splitlines(), 'ab'.rfind('b', sys.maxsize + 1, 0))
        \\for call in (lambda: 'abc'.islower(42), lambda: 'a\tb'.expandtabs(4, 5),
        \\             lambda: 'abc'.removeprefix('a', 'b')):
        \\    try:
        \\        call()
        \\    except TypeError as e:
        \\        print(type(e).__name__)
        \\for call in (lambda: b'abc'.startswith([b'a']), lambda: b'abc'.find(1.5)):
        \\    try:
        \\        call()
        \\    except TypeError as e:
        \\        print(e)
        \\try:
        \\    b'abc'.find(sys.maxsize + 1)
        \\except ValueError as e:
        \\    print(e)
    , 0, "['ab', 'c'] [b'ab', b'c'] ['  a', 'b']\n[b'a\\x1cb'] [b'a\\x0bb', b'c'] -1\n" ++
        "TypeError\nTypeError\nTypeError\n" ++
        "startswith first arg must be bytes or a tuple of bytes, not list\n" ++
        "argument should be integer or bytes-like object, not 'float'\n" ++
        "byte must be in range(0, 256)\n", "");
}

test "py: bytearray repeats and appends in place, and bytes parse and print hex as CPython" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // An object with __index__ stands for a byte, and %T names a class by module.
    try expectPython(box.py,
        \\class Index:
        \\    def __index__(self):
        \\        return 104
        \\class Sub(bytearray):
        \\    pass
        \\class Fake:
        \\    __module__ = 'shop'
        \\x = b'xy'
        \\b = bytearray(b'ab')
        \\alias = b
        \\b *= 2
        \\b.append(Index())
        \\b.remove(Index())
        \\print(alias is b, b, bytes([Index(), 105]), repr(Sub(b'x')), x * 1 is x)
        \\print(b'\xb9\x01\xef'.hex(sep=':', bytes_per_sep=2), bytes.fromhex(' 1a\x0b2B '))
        \\for call in (lambda: bytes.fromhex('a\x1c'), lambda: bytes.fromhex('abc'),
        \\             lambda: b'a'.hex('\xff'), lambda: b'%x' % Fake()):
        \\    try:
        \\        call()
        \\    except (TypeError, ValueError) as e:
        \\        print(type(e).__name__, e)
    , 0, "True bytearray(b'abab') b'hi' Sub(b'x') True\nb9:01ef b'\\x1a+'\n" ++
        "ValueError non-hexadecimal number found in fromhex() arg at position 1\n" ++
        "ValueError fromhex() arg must contain an even number of hexadecimal digits\n" ++
        "ValueError sep must be ASCII.\n" ++
        "TypeError format argument: %x requires an integer, not shop.Fake\n", "");
}

test "py: open refuses a trailing slash on a path that names no directory" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // shutil.copyfile turns the IsADirectoryError of a missing directory into FileNotFoundError.
    try expectPython(box.py,
        \\open('notes', 'w').write('x')
        \\for path, mode in (('missing/', 'w'), ('missing/', 'r'), ('notes/', 'w'), ('notes/', 'r')):
        \\    try:
        \\        open(path, mode)
        \\    except OSError as e:
        \\        print(type(e).__name__, e.errno)
    , 0, "IsADirectoryError 21\nFileNotFoundError 2\nIsADirectoryError 21\nNotADirectoryError 20\n", "");
}

test "py: unicodedata finds a name by its hash and raises CPython's errors for other arguments" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Lookups ignore case, and aliases and computed names bypass the index.
    try expectPython(box.py,
        \\import unicodedata as u
        \\print(u.lookup('latin small letter sharp s'), u.lookup('BYTE ORDER MARK') == '\ufeff')
        \\print(u.lookup('CJK UNIFIED IDEOGRAPH-4E00'), u.name(u.lookup('Snowman')), u.category('\u2603'))
        \\try:
        \\    u.lookup('NO SUCH CHARACTER NAME')
        \\except KeyError as e:
        \\    print(e)
        \\for call in (lambda: u.category(65), lambda: u.numeric('ab')):
        \\    try:
        \\        call()
        \\    except TypeError as e:
        \\        print(e)
        \\print(u.numeric('\u00bd'), u.decimal('7'), u.digit('x', None), u.mirrored('('))
    , 0, "\xc3\x9f True\n\xe4\xb8\x80 SNOWMAN So\n" ++
        "\"undefined character name 'NO SUCH CHARACTER NAME'\"\n" ++
        "category() argument must be a unicode character, not int\n" ++
        "numeric(): argument 1 must be a unicode character, not a string of length 2\n" ++
        "0.5 7 None 1\n", "");
}

test "py: unicodedata and str.isidentifier read XID_Start and XID_Continue" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each character pairs its XID_Start bit with its XID_Continue bit.
    try expectPython(box.py,
        \\import unicodedata as u
        \\cs = '\u2118\u309b\u0e33\uff9e\u00b7\u037a\u1885\u0710\u2e2f\ufe72\ufe73'
        \\print(''.join('%d%d' % (u.isxidstart(c), u.isxidcontinue(c)) for c in cs))
        \\print('\u2118x'.isidentifier(), 'a\u00b7'.isidentifier(), '\u00b7a'.isidentifier(),
        \\      'a\U0001F600'.isidentifier())
        \\try:
        \\    u.isxidcontinue('xx')
        \\except TypeError as e:
        \\    print(e)
    , 0, "1100010101001111000011\nTrue True False False\n" ++
        "isxidcontinue(): argument must be a unicode character, not a string of length 2\n", "");
}

test "py: unicodedata, fsum and bisect take their native paths with CPython's results" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Names resume a scan in order, a lookup prefers the name index, and errors match CPython.
    try expectPython(box.py,
        \\import unicodedata as u, math, _bisect as bisect
        \\print(u.name('\u00e9'), u.name('\u00e8'), u.name('\u00e9'),
        \\      u.lookup('LATIN SMALL LETTER E WITH GRAVE') == '\u00e8')
        \\class S(str): pass
        \\r = u.normalize('NFC', S('abc'))
        \\print(type(r).__name__, u.is_normalized('NFD', '\u00e9'), u.ucd_3_2_0.category('\u0221'))
        \\for call in (lambda: u.category(), lambda: u.digit('x', 1, 2), lambda: u.normalize('NFC', 5)):
        \\    try:
        \\        call()
        \\    except TypeError as e:
        \\        print(e)
        \\print(math.fsum([1e100, 1.0, -1e100, 1e-100, 1e50, -1.0, -1e50]), math.fsum((0.1,) * 10))
        \\for bad in ([1e308, 1e308], [math.inf, -math.inf]):
        \\    try:
        \\        math.fsum(bad)
        \\    except (OverflowError, ValueError) as e:
        \\        print(type(e).__name__, e)
        \\print(bisect.bisect_left([1, 2, 2, 3], 2), bisect.bisect_right([1, 2, 2, 3], 2, 5))
        \\print('%.12g|%.12g' % (1 / 3, 2.5e-7))
    , 0, "LATIN SMALL LETTER E WITH ACUTE LATIN SMALL LETTER E WITH GRAVE " ++
        "LATIN SMALL LETTER E WITH ACUTE True\n" ++
        "str False Cn\n" ++
        "unicodedata.category() takes exactly one argument (0 given)\n" ++
        "digit expected at most 2 arguments, got 3\n" ++
        "normalize() argument 2 must be str, not int\n" ++
        "1e-100 1.0\n" ++
        "OverflowError intermediate overflow in fsum\n" ++
        "ValueError -inf + inf in fsum\n" ++
        "1 5\n" ++
        "0.333333333333|2.5e-07\n", "");
}

test "py: _queue offers a SimpleQueue and _uuid reports no system generator" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A get that finds nothing raises Empty at once, after its timeout, or for a bad timeout.
    try expectPython(box.py,
        \\import _queue, _uuid
        \\q = _queue.SimpleQueue()
        \\q.put(1)
        \\q.put_nowait(2)
        \\print(q.qsize(), q.empty(), q.get(), q.get_nowait(), q.empty())
        \\for call in (lambda: q.get(block=False), lambda: q.get(timeout=0.01),
        \\             lambda: q.get(timeout=-1)):
        \\    try:
        \\        call()
        \\    except (_queue.Empty, ValueError) as e:
        \\        print(type(e).__name__, e)
        \\print(type(q).__module__, _queue.SimpleQueue[int], _uuid.has_stable_extractable_node)
    , 0, "2 False 1 2 True\nEmpty \nEmpty \n" ++
        "ValueError 'timeout' must be a non-negative number\n" ++
        "_queue _queue.SimpleQueue[int] 0\n", "");
}

// Lane C: the runtime, introspection and tools.

test "py: unpacking, list and join of a tuple subclass follow its __iter__" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    try expectPython(box.py,
        \\class Pair(tuple):
        \\    def __iter__(self):
        \\        yield from super().__iter__()
        \\        yield 'extra'
        \\p = Pair(('a', 'b'))
        \\x, y, z = p
        \\print(x, y, z, list(p), [*p], '-'.join(p), len(p))
    , 0, "a b extra ['a', 'b', 'extra'] ['a', 'b', 'extra'] a-b-extra 2\n", "");
}

test "py: class and mapping patterns bind their sub-patterns and the rest" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    try expectPython(box.py,
        \\class Point:
        \\    __match_args__ = ('x', 'y')
        \\    def __init__(self, x, y):
        \\        self.x, self.y = x, y
        \\for subject in (Point(0, 3), Point(1, 2), {'kind': 'move', 'dx': 4, 'dy': 5}, 7):
        \\    match subject:
        \\        case Point(0, y):
        \\            print('on the y axis at', y)
        \\        case Point(x=x, y=y):
        \\            print('point', x, y)
        \\        case {'kind': 'move', **rest}:
        \\            print('move', sorted(rest.items()))
        \\        case int():
        \\            print('int', subject)
    , 0, "on the y axis at 3\npoint 1 2\nmove [('dx', 4), ('dy', 5)]\nint 7\n", "");
}

test "py: compile and exec decode bytes by their PEP 263 declaration" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    try expectPython(box.py,
        \\exec(b'# -*- coding: latin-1 -*-\nprint(ascii("\xe9t\xe9"))\n')
        \\print(ascii(eval(compile(b'\xef\xbb\xbf"\xc3\xa9"', 'bom', 'eval'))))
        \\for src in (b'#coding:ascii\n"\xc3\xa9"\n', b'\xef\xbb\xbf# coding: latin-1\n', b'#\n#\xff\n'):
        \\    try:
        \\        compile(src, 'cookie', 'exec')
        \\    except SyntaxError as e:
        \\        print(e.msg.split(';')[0], e.lineno)
    , 0,
        \\'\xe9t\xe9'
        \\'\xe9'
        \\'ascii' codec can't decode byte 0xc3 in position 15: ordinal not in range(128) 0
        \\encoding problem: iso-8859-1 with BOM 1
        \\Non-UTF-8 code starting with '\xff' on line 2, but no encoding declared 2
        \\
    , "");
}

test "py: a socket's descriptor answers posix.get_inheritable and posix.get_blocking" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    try expectPython(box.py,
        \\import _socket, posix
        \\a, b = _socket.socketpair()
        \\s = _socket.socket()
        \\d = _socket.dup(s.fileno())
        \\print(posix.get_inheritable(a.fileno()), posix.get_inheritable(d), posix.get_blocking(d))
        \\posix.set_inheritable(s.fileno(), True)
        \\print(posix.get_inheritable(s.fileno()))
    , 0, "False False True\nTrue\n", "");
}

test "py: a class's dict holds the shared __dict__ and __weakref__ descriptors" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The methods' stores through `self` become `__static_attributes__`, sorted.
    try expectPython(box.py,
        \\class Base:
        \\    def __init__(self):
        \\        self.y: int = 2
        \\        self.x = 1
        \\class Sub(Base): pass
        \\class Slots:
        \\    __slots__ = ('a',)
        \\print(list(Base.__dict__))
        \\print(Base.__static_attributes__, '__dict__' in Sub.__dict__, list(Slots.__dict__))
        \\d = Base.__dict__['__dict__']
        \\b = Base()
        \\print(d.__objclass__ is object, d.__get__(b, Base), isinstance(d, property))
        \\b.__dict__ = {'z': 3}
        \\print(b.z, Base.__dict__['__weakref__'].__get__(b, Base))
    , 0,
        \\['__module__', '__firstlineno__', '__init__', '__static_attributes__', '__dict__', '__weakref__', '__doc__']
        \\('x', 'y') False ['__module__', '__firstlineno__', '__slots__', '__static_attributes__', 'a', '__doc__']
        \\True {'y': 2, 'x': 1} False
        \\3 None
        \\
    , "");
}

test "py: a metaclass's data descriptors take a class's stores" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // `type.__annotate__` and `type.__text_signature__` are data descriptors too.
    try expectPython(box.py,
        \\def outer(x):
        \\    return lambda: x
        \\CellType = type(outer(0).__closure__[0])
        \\try:
        \\    CellType().cell_contents
        \\except ValueError as e:
        \\    print(CellType(5).cell_contents, e)
        \\class Meta(type):
        \\    @property
        \\    def label(cls):
        \\        return cls.__dict__.get('_label', '?')
        \\    @label.setter
        \\    def label(cls, v):
        \\        cls._label = v.upper()
        \\class A(metaclass=Meta):
        \\    __text_signature__ = '(x)'
        \\A.label = 'ok'
        \\print(A.label, A.__text_signature__)
        \\def ann(format):
        \\    return {'a': int}
        \\A.__annotate__ = ann
        \\print(A.__annotations__, '__annotate__' in A.__dict__)
    , 0, "5 Cell is empty\nOK None\n{'a': <class 'int'>} False\n", "");
}

test "py: the real interval timer interrupts a blocking recv, send and sleep" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A full stream blocks the send, and a handler that returns lets the sleep go on.
    try expectPython(box.py,
        \\import _socket, _signal, time
        \\class Alarm(Exception):
        \\    pass
        \\def handler(signum, frame):
        \\    raise Alarm(signum == _signal.SIGALRM)
        \\_signal.signal(_signal.SIGALRM, handler)
        \\a, b = _socket.socketpair()
        \\_signal.setitimer(_signal.ITIMER_REAL, 0.05)
        \\try:
        \\    a.recv(10)
        \\except Alarm as e:
        \\    print('recv', e.args, _signal.getitimer(_signal.ITIMER_REAL))
        \\a.settimeout(5)
        \\_signal.setitimer(_signal.ITIMER_REAL, 0.05)
        \\try:
        \\    while True:
        \\        a.send(b'x' * 65536)
        \\except Alarm as e:
        \\    print('send', e.args)
        \\ticks = []
        \\_signal.signal(_signal.SIGALRM, lambda signum, frame: ticks.append(signum))
        \\_signal.setitimer(_signal.ITIMER_REAL, 0.01, 0.01)
        \\time.sleep(0.055)
        \\print(_signal.setitimer(_signal.ITIMER_REAL, 0)[1], len(ticks) >= 3, _signal.alarm(0))
    , 0, "recv (True,) (0.0, 0.0)\nsend (True,)\n0.01 True 0\n", "");
}

test "py: sendmsg passes descriptors and IPv6 hop limits, and recvmsg truncates them" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A buffer of CMSG_LEN(4) holds one of two passed descriptors and sets MSG_CTRUNC.
    try expectPython(box.py,
        \\import _socket, array, posix
        \\a, b = _socket.socketpair()
        \\r, w = posix.pipe()
        \\a.sendmsg([b'fd'], [(_socket.SOL_SOCKET, _socket.SCM_RIGHTS, array.array('i', [w]))])
        \\msg, anc, flags, addr = b.recvmsg(10, _socket.CMSG_SPACE(4))
        \\fd = array.array('i', anc[0][2])[0]
        \\posix.write(fd, b'through the passed descriptor')
        \\print(msg, flags, fd != w, posix.read(r, 100))
        \\a.sendmsg([b'two'], [(_socket.SOL_SOCKET, _socket.SCM_RIGHTS, array.array('i', [r, w]))])
        \\msg, anc, flags, addr = b.recvmsg(10, _socket.CMSG_LEN(4))
        \\print(msg, len(anc), len(anc[0][2]), flags == _socket.MSG_CTRUNC)
        \\s = _socket.socket(_socket.AF_INET6, _socket.SOCK_DGRAM)
        \\s.bind(('::1', 0))
        \\s.setsockopt(_socket.IPPROTO_IPV6, _socket.IPV6_RECVHOPLIMIT, 1)
        \\c = _socket.socket(_socket.AF_INET6, _socket.SOCK_DGRAM)
        \\hops = [(_socket.IPPROTO_IPV6, _socket.IPV6_HOPLIMIT, array.array('i', [2]))]
        \\c.sendmsg([b'hop'], hops, 0, s.getsockname())
        \\c.sendto(b'cut', s.getsockname())
        \\print(s.recvmsg(10, 1024)[:3], s.recvmsg(10)[1:3])
        \\try:
        \\    a.sendmsg([b'x'], [(object(), 1, b'')])
        \\except TypeError as e:
        \\    print(e)
    , 0,
        \\b'fd' 0 True b'through the passed descriptor'
        \\b'two' 1 4 True
        \\(b'hop', [(41, 52, b'\x02\x00\x00\x00')], 0) ([], 8)
        \\'object' object cannot be interpreted as an integer
        \\
    , "");
}

test "py: _socket checks its arguments and descriptors, and answers IPv4 on an IPv6 listener" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A TCP send after the peer closed succeeds once, and the next raises EPIPE.
    try expectPython(box.py,
        \\import _socket, posix
        \\def t(f, *a):
        \\    try:
        \\        print(repr(f(*a)))
        \\    except Exception as e:
        \\        print(type(e).__name__, e)
        \\t(_socket.htons, -1); t(_socket.htonl, 1 << 32); t(_socket.CMSG_LEN, -1)
        \\t(_socket.getnameinfo, ('::1', 0, 0xffffffff), 0)
        \\t(_socket.getnameinfo, ('ff02::1de:c0:face:8D', 1234, 0, 1), 3)
        \\t(_socket.getaddrinfo, 'FF02::1DE:C0:FACE:8D%lo', 1234, _socket.AF_INET6, _socket.SOCK_DGRAM)
        \\t(_socket.inet_ntop, _socket.AF_INET6, _socket.inet_pton(_socket.AF_INET6, '2001:DB8:0:0:1:0:0:1'))
        \\t(_socket.gethostbyaddr, '::1::2'); t(_socket.if_indextoname, 2 ** 40); t(_socket.if_nametoindex, 'eth9')
        \\s = _socket.socket()
        \\t(s.setsockopt, 1, 2, 2 ** 100); t(s.setsockopt, 1, 2, {}); t(s.settimeout, 'spam')
        \\t(_socket.socket, -1, -1, -1, 4.5); t(_socket.socket, -1, -1, -1, -3); t(_socket.socket, -1, -1, -1, 999)
        \\r, w = posix.pipe()
        \\t(_socket.socket, -1, -1, -1, r)
        \\_socket.close(s.fileno())
        \\t(s.setblocking, False); t(s.close); t(_socket.close, -1)
        \\d = _socket.socket(_socket.AF_INET, _socket.SOCK_DGRAM)
        \\t(d.sendto, '\u2620', ('127.0.0.1', 9)); t(d.sendto, b'x', 0, None)
        \\u = _socket.socket(_socket.AF_UNIX)
        \\u.bind('')
        \\print(type(u.getsockname()).__name__, len(u.getsockname()), u.getsockname()[:1])
        \\listener = _socket.socket(_socket.AF_INET6)
        \\listener.bind(('::', 0))
        \\listener.listen()
        \\client = _socket.socket()
        \\client.connect(('127.0.0.1', listener.getsockname()[1]))
        \\fd, addr = listener._accept()
        \\server = _socket.socket(_socket.AF_INET6, _socket.SOCK_STREAM, 0, fd)
        \\print(addr[0], server.getsockname()[0])
        \\client.close()
        \\print(server.send(b'first'))
        \\t(server.send, b'second')
    , 0,
        \\ValueError Cannot convert negative int
        \\OverflowError Python int too large for C uint32_t
        \\OverflowError CMSG_LEN() argument out of range
        \\OverflowError getnameinfo(): flowinfo must be 0-1048575.
        \\('ff02::1de:c0:face:8d%lo', '1234')
        \\[(10, 2, 17, '', ('ff02::1de:c0:face:8d', 1234, 0, 1))]
        \\'2001:db8::1:0:0:1'
        \\gaierror [Errno -2] Name or service not known
        \\OverflowError Python int too large for C unsigned int
        \\OSError [Errno 19] No such device
        \\OverflowError Python int too large to convert to C long
        \\TypeError socket option should be int, bytes-like object or None (got dict)
        \\TypeError must be real number, not str
        \\TypeError 'float' object cannot be interpreted as an integer
        \\ValueError negative file descriptor
        \\OSError [Errno 9] Bad file descriptor
        \\OSError [Errno 88] Socket operation on non-socket
        \\OSError [Errno 9] Bad file descriptor
        \\OSError [Errno 9] Bad file descriptor
        \\OSError [Errno 9] Bad file descriptor
        \\TypeError a bytes-like object is required, not 'str'
        \\TypeError sendto(): AF_INET address must be tuple, not NoneType
        \\bytes 6 b'\x00'
        \\::ffff:127.0.0.1 ::ffff:127.0.0.1
        \\5
        \\BrokenPipeError [Errno 32] Broken pipe
        \\
    , "");
}

test "py: a failed lookup names its attribute and object, and identifiers normalize to NFKC" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The prelude's call of `__getattr__` leaves no traceback entry, as C code leaves none.
    try expectPython(box.py,
        \\import sys, _suggestions
        \\class A:
        \\    blech = None
        \\    def __getattr__(self, attr):
        \\        raise AttributeError()
        \\try:
        \\    A().bluch
        \\except AttributeError as e:
        \\    tb, depth = e.__traceback__, 0
        \\    while tb:
        \\        tb, depth = tb.tb_next, depth + 1
        \\    print(e.name, type(e.obj).__name__, depth)
        \\class B:
        \\    pass
        \\try:
        \\    B.missing
        \\except AttributeError as e:
        \\    print(e.name, e.obj is B)
        \\ﬁⁿₐˡᵢᶻₐᵗᵢᵒₙ = 3
        \\print(finalization, 'path' in sys.__dir__(), 'io' in sys.stdlib_module_names)
        \\print(_suggestions._generate_suggestions(dir(''), 'trim'))
    , 0, "bluch A 2\nmissing True\n3 True True\nstrip\n", "");
}

test "py: isinstance reads a proxy's __class__, and special methods bind through __get__" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A signal the run sends itself runs its handler, and keyword names normalize to NFKC.
    try expectPython(box.py,
        \\import _signal, posix
        \\class Proxy:
        \\    def __init__(self, target):
        \\        self._target = target
        \\    @property
        \\    def __class__(self):
        \\        return type(self._target)
        \\print(isinstance(Proxy(3), int), isinstance(Proxy(3), (str, int)), isinstance(Proxy(3), str))
        \\class Handler:
        \\    def __get__(self, obj, cls):
        \\        return lambda *args: print('exit', type(obj).__name__, args[0] is None)
        \\class Manager:
        \\    __enter__ = lambda self: 'entered'
        \\    __exit__ = Handler()
        \\with Manager() as value:
        \\    print(value)
        \\class Callable:
        \\    __call__ = staticmethod(lambda **kwargs: sorted(kwargs))
        \\print(Callable()(f=1, obj=2))
        \\_signal.signal(_signal.SIGUSR1, lambda signum, frame: print('got', signum))
        \\posix.kill(posix.getpid(), _signal.SIGUSR1)
        \\def ﬁⁿ(ﬁⁿ=0):
        \\    return ﬁⁿ
        \\print(fin(fin=4))
    , 0,
        \\True True False
        \\entered
        \\exit Manager True
        \\['f', 'obj']
        \\got 10
        \\4
        \\
    , "");
}

test "py: a failed module lookup or from import names its likely cause" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A spec still initializing marks a circular import, and a missing `__import__` refuses.
    try expectPython(box.py,
        \\import sys
        \\class Spec:
        \\    has_location = True
        \\    origin = '/srv/cycle.py'
        \\    _initializing = True
        \\    _uninitialized_submodules = ['child']
        \\m = type(sys)('cycle')
        \\m.__spec__ = Spec()
        \\sys.modules['cycle'] = m
        \\for name in ('missing', 'child'):
        \\    try:
        \\        getattr(m, name)
        \\    except AttributeError as e:
        \\        print(e, e.name, e.obj is m)
        \\try:
        \\    from cycle import b
        \\except ImportError as e:
        \\    print(e, e.name, e.path, e.name_from)
        \\Spec._initializing = False
        \\try:
        \\    m.child
        \\except AttributeError as e:
        \\    print(e)
        \\class NotAModule:
        \\    pass
        \\sys.modules['plain'] = NotAModule()
        \\try:
        \\    from plain import missing_symbol
        \\except ImportError as e:
        \\    print(e)
        \\m.__dict__[b'key'] = 1
        \\try:
        \\    exec('from cycle import *', {})
        \\except TypeError as e:
        \\    print(e)
        \\import builtins
        \\saved = builtins.__import__
        \\del builtins.__import__
        \\try:
        \\    import os
        \\except ImportError as e:
        \\    print(e)
        \\builtins.__import__ = saved
    , 0,
        \\partially initialized module 'cycle' from '/srv/cycle.py' has no attribute 'missing' (most likely due to a circular import) missing True
        \\partially initialized module 'cycle' from '/srv/cycle.py' has no attribute 'child' (most likely due to a circular import) child True
        \\cannot import name 'b' from partially initialized module 'cycle' (most likely due to a circular import) (/srv/cycle.py) cycle /srv/cycle.py b
        \\cannot access submodule 'child' of module 'cycle' (most likely due to a circular import)
        \\cannot import name 'missing_symbol' from '<unknown module name>' (unknown location)
        \\Key in cycle.__dict__ must be str, not bytes
        \\__import__ not found
        \\
    , "");
}

test "py: object.__new__, slots and three-argument pow check their types as CPython does" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Duplicate bases and extra arguments refuse, and a subclass's own methods take over.
    try expectPython(box.py,
        \\class Base:
        \\    pass
        \\try:
        \\    type('Twice', (Base, Base), {})
        \\except TypeError as e:
        \\    print(e)
        \\class Plain:
        \\    pass
        \\class WithNew:
        \\    def __new__(cls, size):
        \\        return object.__new__(cls)
        \\for cls in (Plain, WithNew):
        \\    try:
        \\        object.__new__(cls, 5)
        \\    except TypeError as e:
        \\        print(e)
        \\class Point:
        \\    __module__ = 'shapes'
        \\    __slots__ = ('x',)
        \\try:
        \\    Point().x
        \\except AttributeError as e:
        \\    print(e)
        \\class Octets(str):
        \\    def __str__(self):
        \\        return 'hex:' + self.encode('ascii').hex()
        \\print(str(Octets('A')))
        \\class Mod(int):
        \\    def __rpow__(self, other, mod=None):
        \\        return ('rpow', other, int(self), mod)
        \\print(pow(2, Mod(3), 5))
        \\for call in (lambda: int(x=1), lambda: (7).__pow__()):
        \\    try:
        \\        call()
        \\    except TypeError as e:
        \\        print(e)
    , 0,
        \\duplicate base class Base
        \\Plain() takes no arguments
        \\object.__new__() takes exactly one argument (the type to instantiate)
        \\'shapes.Point' object has no attribute 'x'
        \\hex:41
        \\('rpow', 2, 3, 5)
        \\int() got an unexpected keyword argument 'x'
        \\expected 1 or 2 arguments, got 0
        \\
    , "");
}

test "py: containers refuse hashing, empty tuples are shared and set subclasses compare" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // `Hashable` reads `list.__hash__`, and a set subclass compares by its keys.
    try expectPython(box.py,
        \\import _typing
        \\print(list.__dict__['__hash__'], dict.__dict__['__hash__'])
        \\class UserId:
        \\    __call__ = _typing._idfunc
        \\print(UserId()(5))
        \\def fallback(value=()):
        \\    return value
        \\empty = ()
        \\print(fallback() is empty, tuple() is empty)
        \\try:
        \\    iter(int | str)
        \\except TypeError:
        \\    print('union is not iterable')
        \\class Tags(set):
        \\    pass
        \\print({'a', 'b'} >= Tags({'a'}), Tags({'a'}) < frozenset('ab'))
    , 0,
        \\None None
        \\5
        \\True True
        \\union is not iterable
        \\True True
        \\
    , "");
}

test "py: a call reports keyword errors before extra positional arguments" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The count of extra positional arguments names the keyword-only arguments passed too.
    try expectPython(box.py,
        \\def area(width, height=1, *, unit='m'):
        \\    return width * height
        \\def scale(factor):
        \\    return factor
        \\calls = (lambda: area(1, 2, 3), lambda: area(1, 2, 3, unit='cm'), lambda: scale(1, 2),
        \\         lambda: scale(1, 2, factor=3), lambda: scale(1, bogus=2), lambda: (lambda: 0)(1, x=1),
        \\         lambda: area(1, 2, 3, 4, unit='cm'))
        \\for call in calls:
        \\    try:
        \\        call()
        \\    except TypeError as e:
        \\        print(e)
    , 0,
        \\area() takes from 1 to 2 positional arguments but 3 were given
        \\area() takes from 1 to 2 positional arguments but 3 positional arguments (and 1 keyword-only argument) were given
        \\scale() takes 1 positional argument but 2 were given
        \\scale() got multiple values for argument 'factor'
        \\scale() got an unexpected keyword argument 'bogus'
        \\<lambda>.<locals>.<lambda>() got an unexpected keyword argument 'x'
        \\area() takes from 1 to 2 positional arguments but 4 positional arguments (and 1 keyword-only argument) were given
        \\
    , "");
}

test "py: a method descriptor binds through __get__ and names a wrong receiver" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A slot wrapper and a method word a wrong receiver differently, as in CPython.
    try expectPython(box.py,
        \\bound = str.lower.__get__('ABC')
        \\print(bound(), type(bound).__name__, bound.__self__)
        \\print(str.lower.__get__(None, str) is str.lower)
        \\calls = (lambda: set.add(0, 1), lambda: set.add.__get__(0), lambda: int.__repr__('x'),
        \\         lambda: str.lower.__get__(None, None))
        \\for call in calls:
        \\    try:
        \\        call()
        \\    except TypeError as e:
        \\        print(e)
    , 0,
        \\abc builtin_function_or_method ABC
        \\True
        \\descriptor 'add' for 'set' objects doesn't apply to a 'int' object
        \\descriptor 'add' for 'set' objects doesn't apply to a 'int' object
        \\descriptor '__repr__' requires a 'int' object but received a 'str'
        \\__get__(None, None) is invalid
        \\
    , "");
}

test "py: deleting a function's defaults leaves None" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A delete stores None, as CPython's `func_set_defaults` does.
    try expectPython(box.py,
        \\def area(width=1, *, unit='m'):
        \\    return width
        \\del area.__defaults__, area.__kwdefaults__
        \\print(area.__defaults__, area.__kwdefaults__)
    , 0,
        \\None None
        \\
    , "");
}

// Lane A: the compiler, code objects and tracing.

test "py: class and mapping patterns bind their parts and refuse conflicting names" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The checks run before any code is emitted, as CPython's compiler runs them.
    try expectPython(box.py,
        \\match {"a": 1, "b": 2}:
        \\    case {"a": 1, **rest}: print(rest)
        \\match True:
        \\    case bool(z): print(z)
        \\for src in ["case a | 'a': pass", "case [a, [b] | [c]]: pass", "case {0: _, False: _}: pass"]:
        \\    try:
        \\        compile("match x:\n    " + src + "\n", "<t>", "exec")
        \\    except SyntaxError as e:
        \\        print(e.msg)
    , 0,
        \\{'b': 2}
        \\True
        \\name capture 'a' makes remaining patterns unreachable
        \\alternative patterns bind different names
        \\mapping pattern checks duplicate key (False)
        \\
    , "");
}

test "py: a type alias evaluates lazily and a docstring is a flagged constant" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // A comment ends a field's line in a single-quoted f-string, and `=` drops it.
    try expectPython(box.py,
        \\type Pair[T] = tuple[T, T]
        \\print(Pair.__value__, Pair.__type_params__, Pair.__name__)
        \\def f(a=1, b=2): pass
        \\def g():
        \\    "doc"
        \\print(f.__doc__, g.__doc__, f.__code__.co_consts, (lambda: "x").__code__.co_consts)
        \\print(f"{1+2 = # sum
        \\}")
    , 0, "tuple[T, T] (T,) Pair\nNone doc (None,) ('x',)\n1+2 = \n3\n", "");
}

test "py: a lazy import binds a placeholder that the first read imports" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The read replaces the binding, and `lazy` is refused outside module level (PEP 810).
    try expectPython(box.py,
        \\import sys, types
        \\lazy import json
        \\lazy from json import dumps
        \\print(type(globals()['json']) is types.LazyImportType, 'json' in sys.lazy_modules)
        \\print(dumps([1]), type(globals()['json']).__name__, 'json' in sys.lazy_modules)
        \\print(json.loads('2'), type(globals()['json']).__name__)
        \\try:
        \\    exec("lazy import os", {}, {})
        \\except SyntaxError as e:
        \\    print(e)
        \\try:
        \\    compile("def f():\n    lazy import os\n", "<t>", "exec")
        \\except SyntaxError as e:
        \\    print(e.msg)
    , 0,
        \\True True
        \\[1] lazy_import False
        \\2 module
        \\'lazy import' is only allowed at module level
        \\lazy import not allowed inside functions
        \\
    , "");
}

test "py: setrecursionlimit refuses a limit below the depth and bounds recursion" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython raises when the new limit does not exceed the current depth.
    try expectPython(box.py,
        \\import sys
        \\def inner():
        \\    try:
        \\        sys.setrecursionlimit(1)
        \\    except RecursionError as e:
        \\        print(type(e).__name__, str(e).split(' to ')[0])
        \\old = sys.getrecursionlimit()
        \\inner()
        \\sys.setrecursionlimit(80)
        \\print(sys.getrecursionlimit())
        \\def down(n):
        \\    return down(n + 1)
        \\try:
        \\    down(0)
        \\except RecursionError as e:
        \\    print('RecursionError', e)
        \\sys.setrecursionlimit(old)
        \\print(sys.getrecursionlimit() == old)
    , 0,
        \\RecursionError cannot set the recursion limit
        \\80
        \\RecursionError maximum recursion depth exceeded
        \\True
        \\
    , "");
}

test "py: an invalid target or keyword reports CPython's syntax message" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each message is the one CPython 3.15 reports for the source.
    try expectPython(box.py,
        \\for src in ['def f():\n    lazy from os import *', 'class C:\n    lazy from os import path',
        \\            'del *x', 'def __debug__(): pass', 'f(a=1, a=2)', 'x + 1 += 1', 'del f()',
        \\            '(x < y) = 1', 'x < y = 1', 'f() = 1']:
        \\    try:
        \\        compile(src, 's', 'exec')
        \\    except SyntaxError as e:
        \\        print(e.msg)
    , 0,
        \\lazy from ... import not allowed inside functions
        \\lazy from ... import not allowed inside classes
        \\cannot delete starred
        \\cannot assign to __debug__
        \\keyword argument repeated: a
        \\'expression' is an illegal expression for augmented assignment
        \\cannot delete function call
        \\cannot assign to comparison here. Maybe you meant '==' instead of '='?
        \\cannot assign to comparison
        \\cannot assign to function call here. Maybe you meant '==' instead of '='?
        \\
    , "");
}

test "py: an annotation scope in a class reads the class's names" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Annotations and type parameter scopes read the class namespace first (PEP 649, PEP 695).
    try expectPython(box.py,
        \\class C:
        \\    x = int
        \\    T = "class"
        \\    def m(self, a: x): pass
        \\    def g[T](self, a: x) -> T: pass
        \\    type Alias = x
        \\print(C.m.__annotations__, C.g.__annotations__, C.Alias.__value__)
        \\def f[T: int](): pass
        \\T, = f.__type_params__
        \\bound = T.evaluate_bound
        \\print(bound.__defaults__, bound.__code__.co_posonlyargcount, bound(2))
        \\try:
        \\    bound(4)
        \\except NotImplementedError:
        \\    print('NotImplementedError')
        \\def cell():
        \\    v = 0
        \\    return (lambda: v).__closure__[0]
        \\print(type(cell())(5).cell_contents)
        \\for src in ['def f[**A: str](): pass', 'def f[T=int, U](): pass', 'def f[A, *A](): pass']:
        \\    try:
        \\        compile(src, 's', 'exec')
        \\    except SyntaxError as e:
        \\        print(e.msg)
    , 0,
        \\{'a': <class 'int'>} {'a': <class 'int'>, 'return': 'class'} <class 'int'>
        \\(1,) 1 <class 'int'>
        \\NotImplementedError
        \\5
        \\cannot use bound with ParamSpec
        \\non-default type parameter 'U' follows default type parameter
        \\duplicate type parameter 'A'
        \\
    , "");
}

test "py: a future import keeps annotations as their source text" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The names stay unevaluated, so an undefined one raises nothing (PEP 563). The runtime's
    // library has no `__future__`, so the source supplies the module the statement imports.
    try expectPython(box.py,
        \\import sys, types
        \\sys.modules['__future__'] = types.ModuleType('__future__')
        \\sys.modules['__future__'].annotations = None
        \\exec('''from __future__ import annotations
        \\def f(x: Undefined[int], *a: 'q') -> List[int]: pass
        \\print(f.__annotations__)
        \\class C:
        \\    a: Missing | None = 3
        \\print(C.__annotations__['a'])
        \\''', {})
    , 0,
        \\{'x': 'Undefined[int]', 'a': "'q'", 'return': 'List[int]'}
        \\Missing | None
        \\
    , "");
}

test "py: a SyntaxError reports the offset CPython reports" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each offset is the one CPython 3.15 reports, a 1-based column of the line.
    try expectPython(box.py,
        \\for src in ['x = 1 +', 'f(a=1, a=2)', 'def f[**A: str](): pass', 'x = )',
        \\            'if x\n  pass', 'a b', 'return 1', 'del f()']:
        \\    try:
        \\        compile(src, 's', 'exec')
        \\    except SyntaxError as e:
        \\        print(e.lineno, e.offset)
    , 0,
        \\1 8
        \\1 8
        \\1 10
        \\1 5
        \\1 5
        \\1 3
        \\1 1
        \\1 5
        \\
    , "");
}

test "py: deleting a class's missing attribute names it and the class for suggestions" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    try expectPython(box.py,
        \\class M(type): pass
        \\class C(metaclass=M): pass
        \\for target in (C, C()):
        \\    try:
        \\        delattr(target, 'foo')
        \\    except AttributeError as e:
        \\        print(e, e.name, e.obj is target)
    , 0, "type object 'C' has no attribute 'foo' foo True\n" ++
        "'C' object has no attribute 'foo' foo True\n", "");
}

test "py: indentation errors end at -1 and codec handlers check an error's real type" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    try expectPython(box.py,
        \\import _codecs
        \\for src in ("  1", "if 1:\n    1\n  2"):
        \\    try:
        \\        compile(src, "<s>", "exec")
        \\    except IndentationError as e:
        \\        print(e.msg, e.offset, e.end_lineno, e.end_offset)
        \\class Fake(Exception):
        \\    __class__ = UnicodeEncodeError
        \\try:
        \\    _codecs.lookup_error("replace")(Fake())
        \\except TypeError as e:
        \\    print(e)
    , 0, "unexpected indent 2 1 -1\n" ++
        "unindent does not match any outer indentation level 4 3 -1\n" ++
        "don't know how to handle Fake in error callback\n", "");
}

// Lane S: the packed standard library and `python3` scripts in the shell.

test "py: the packed standard library runs datetime, functools, typing, dataclasses and email" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The expected lines are CPython 3.15's output for the same script.
    try expectPython(box.py,
        \\import datetime as dt, functools
        \\from dataclasses import dataclass, field, asdict, replace
        \\from typing import NamedTuple, Optional, get_type_hints
        \\start = dt.datetime(2024, 2, 28, 22, 30)
        \\due = start + dt.timedelta(days=1, hours=3)
        \\print(due, due - start, due.strftime("%a %d %b"), dt.date(2024, 12, 31).isocalendar()[1])
        \\@functools.lru_cache(maxsize=None)
        \\def fib(n):
        \\    return n if n < 2 else fib(n - 1) + fib(n - 2)
        \\print(fib(80), fib.cache_info())
        \\class Point(NamedTuple):
        \\    x: int
        \\    y: int = 0
        \\@dataclass(order=True)
        \\class Item:
        \\    name: str
        \\    price: float = 0.0
        \\    tags: list = field(default_factory=list, compare=False)
        \\def area(p: Point, scale: Optional[float] = None) -> float:
        \\    return p.x * p.y * (scale or 1)
        \\item = Item("apple", 1.5)
        \\print(Point(3), replace(item, price=2.0) > item, asdict(item))
        \\print(get_type_hints(area))
        \\import importlib
        \\print(importlib.import_module("email.utils").parseaddr("Ada <ada@example.com>"))
    , 0,
        \\2024-03-01 01:30:00 1 day, 3:00:00 Fri 01 Mar 1
        \\23416728348467685 CacheInfo(hits=78, misses=81, maxsize=None, currsize=81)
        \\Point(x=3, y=0) True {'name': 'apple', 'price': 1.5, 'tags': []}
        \\{'p': <class '__main__.Point'>, 'scale': float | None, 'return': <class 'float'>}
        \\('Ada', 'ada@example.com')
        \\
    , "");
}

test "py: a dict or set finds a key with a Python hash by its hash, not by equality alone" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    // CPython 3.15 prints these: an equal key with another hash is absent.
    try expectPython(box.py,
        \\class Key:
        \\    def __hash__(self):
        \\        return 7
        \\    def __eq__(self, other):
        \\        return other == "O"
        \\d = {"O": 1}
        \\print(Key() in d, Key() in {"O"}, Key() in frozenset({"O"}))
        \\print(Key() in d.keys(), d.get(Key()))
        \\d[Key()] = 2
        \\print(Key() in d, len(d))
    , 0, "False False False\nFalse None\nTrue 2\n", "");
}

test "py: pathlib from the packed standard library walks the volume" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.python() } });
    defer box.deinit();
    try expectPython(box.py,
        \\from pathlib import Path
        \\root = Path("reports")
        \\(root / "2024").mkdir(parents=True)
        \\(root / "2024" / "q1.txt").write_text("revenue 10\n")
        \\(root / "notes.md").write_text("# Notes\n")
        \\print(sorted(str(p) for p in root.rglob("*")))
        \\print([p.name for p in root.glob("*/*.txt")], (root / "notes.md").read_text().strip())
        \\p = root / "2024" / "q1.txt"
        \\print(p.suffix, p.stem, p.parent.name, p.stat().st_size)
        \\print(p.exists(), p.with_name("q2.txt").exists(), p.relative_to(root))
    , 0,
        \\['reports/2024', 'reports/2024/q1.txt', 'reports/notes.md']
        \\['q1.txt'] # Notes
        \\.txt q1 2024 11
        \\True False 2024/q1.txt
        \\
    , "");
}

test "py: argparse, decimal, logging, enum and textwrap come from the packed library" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    try expectPython(box.py,
        \\import argparse, enum, logging, sys, textwrap
        \\from decimal import Decimal, ROUND_HALF_UP
        \\parser = argparse.ArgumentParser(prog="report")
        \\parser.add_argument("totals", nargs="+", type=Decimal)
        \\parser.add_argument("--round", action="store_true")
        \\args = parser.parse_args(["1.005", "2.115", "--round"])
        \\total = sum(args.totals)
        \\print(args.round, total, total.quantize(Decimal("0.01"), rounding=ROUND_HALF_UP))
        \\logging.basicConfig(stream=sys.stdout, format="%(levelname)s %(name)s: %(message)s")
        \\logging.getLogger("report").warning("total is %s", total)
        \\class Level(enum.IntEnum):
        \\    LOW = 1
        \\    HIGH = enum.auto()
        \\print(Level.HIGH, Level(1).name, list(Level))
        \\print(textwrap.fill("The quick brown fox jumps over the lazy dog.", width=16))
    , 0,
        \\True 3.120 3.12
        \\WARNING report: total is 3.120
        \\2 LOW [<Level.LOW: 1>, <Level.HIGH: 2>]
        \\The quick brown
        \\fox jumps over
        \\the lazy dog.
        \\
    , "");
}

test "py: the shell runs python3 scripts, stdin and modules as CPython's command line does" {
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{}), sdk.sh(), sdk.python() },
        .files = &.{
            .{ .path = "/work/tools/greet.py", .data =
            \\import sys
            \\names = sys.argv[1:]
            \\if not names:
            \\    raise SystemExit("usage: greet NAME...")
            \\print(__name__, sys.argv, __file__, sys.path[0])
            \\for name in names:
            \\    print(f"hello {name}")
            \\
            },
            .{ .path = "/work/fail.py", .data =
            \\def parse(text):
            \\    return int(text)
            \\
            \\parse("ten")
            \\
            },
            .{ .path = "/work/test_math.py", .data =
            \\import unittest
            \\
            \\class TestMath(unittest.TestCase):
            \\    def test_add(self):
            \\        self.assertEqual(1 + 1, 2)
            \\
            \\    def test_floor(self):
            \\        self.assertEqual(7 // 2, 4)
            \\
            },
        },
    });
    defer box.deinit();
    // The expected output is bash 5.3's with CPython 3.15 as `python3`. The filters drop the
    // source and caret lines of tracebacks, which the machine does not print, and mask the
    // tests' elapsed time.
    var cell = try box.sh.spawn(
        \\python3 tools/greet.py Ada Bo
        \\python3 tools/greet.py 2>&1; echo "status $?"
        \\python3 fail.py 2>err; echo "status $?"; grep -v '^    ' err
        \\echo 'import sys; print(sys.argv, __name__, sum(range(5)))' | python3 - x
        \\python3 missing.py 2>&1; echo "status $?"
        \\python3 -m unittest test_math 2>err; echo "status $?"
        \\grep -v '^    ' err | sed 's/in [0-9.]*s$/in T/'
        \\echo '{"b": [1, 2], "a": "x"}' | python3 -m json.tool --sort-keys
    , .{});
    defer cell.deinit();
    try expect(try cell.next() == null);
    var result = try cell.result(null);
    defer result.deinit();
    const Reply = struct { exitCode: u8, stderr: []const u8, stdout: []const u8 };
    const parsed = try std.json.parseFromSlice(Reply, gpa, result.value.?, .{});
    defer parsed.deinit();
    try expectEqualStrings(
        \\__main__ ['tools/greet.py', 'Ada', 'Bo'] /work/tools/greet.py /work/tools
        \\hello Ada
        \\hello Bo
        \\usage: greet NAME...
        \\status 1
        \\status 1
        \\Traceback (most recent call last):
        \\  File "/work/fail.py", line 4, in <module>
        \\  File "/work/fail.py", line 2, in parse
        \\ValueError: invalid literal for int() with base 10: 'ten'
        \\['-', 'x'] __main__ 10
        \\python3: can't open file '/work/missing.py': [Errno 2] No such file or directory
        \\status 2
        \\status 1
        \\.F
        \\======================================================================
        \\FAIL: test_floor (test_math.TestMath.test_floor)
        \\----------------------------------------------------------------------
        \\Traceback (most recent call last):
        \\  File "/work/test_math.py", line 8, in test_floor
        \\AssertionError: 3 != 4
        \\
        \\----------------------------------------------------------------------
        \\Ran 2 tests in T
        \\
        \\FAILED (failures=1)
        \\{
        \\    "a": "x",
        \\    "b": [
        \\        1,
        \\        2
        \\    ]
        \\}
        \\
    , parsed.value.stdout);
    try expectEqualStrings("", parsed.value.stderr);
    try expectEqual(0, parsed.value.exitCode);
}

// Lane PI: interpreter gaps that numpy and pandas hit.

test "py: struct packs into and unpacks from any buffer, as CPython's buffer protocol" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.15 prints these: a view with an offset, an array and a `__buffer__` class.
    try expectPython(box.py,
        \\import array, struct
        \\raw = bytearray(8)
        \\struct.pack_into("<i", memoryview(raw)[2:6], 0, -2)
        \\print(raw.hex())
        \\numbers = array.array("h", [1, 2, 3])
        \\struct.Struct("<h").pack_into(numbers, 2, 99)
        \\print(numbers, struct.unpack_from("<2h", numbers, 2))
        \\print(struct.unpack_from("<h", memoryview(numbers)[1:], 2))
        \\class Packet:
        \\    def __buffer__(self, flags):
        \\        return memoryview(b"\x05\x00")
        \\print(struct.unpack("<h", Packet()))
        \\try:
        \\    struct.pack_into("<h", memoryview(b"read"), 0, 1)
        \\except TypeError as e:
        \\    print(e)
        \\try:
        \\    struct.unpack_from("<h", "text")
        \\except TypeError as e:
        \\    print(e)
    , 0,
        \\0000feffffff0000
        \\array('h', [1, 99, 3]) (99, 3)
        \\(3,)
        \\(5,)
        \\pack_into() argument 2 must be read-write bytes-like object, not memoryview
        \\a bytes-like object is required, not 'str'
        \\
    , "");
}

test "py: collections, weakref, os and builtin generics subscript to a generic alias" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.15 prints these. A subclass of `ChainMap[K, V]` is pandas' `DeepChainMap`.
    try expectPython(box.py,
        \\import collections, os, types, typing, weakref
        \\from string.templatelib import Template
        \\K = typing.TypeVar("K")
        \\V = typing.TypeVar("V")
        \\class Scope(collections.ChainMap[K, V]):
        \\    pass
        \\print(collections.ChainMap[K, V], Scope.__orig_bases__, Scope({"a": 1})["a"])
        \\print(collections.deque[int], collections.UserDict[str, int], collections.UserList[int])
        \\print(frozendict[str, int], types.MappingProxyType[str, int])
        \\print(types.CoroutineType[int, int, int])
        \\print(weakref.WeakKeyDictionary[K, V], weakref.WeakSet[int].__args__, Template[int])
        \\print(os.PathLike[str], os.stat_result[int], os.DirEntry[str].__origin__.__name__)
    , 0,
        \\collections.ChainMap[~K, ~V] (collections.ChainMap[~K, ~V],) 1
        \\collections.deque[int] collections.UserDict[str, int] collections.UserList[int]
        \\frozendict[str, int] mappingproxy[str, int]
        \\coroutine[int, int, int]
        \\weakref.WeakKeyDictionary[~K, ~V] (<class 'int'>,) string.templatelib.Template[int]
        \\os.PathLike[str] os.stat_result[int] DirEntry
        \\
    , "");
}

test "py: a ModuleType subclass's __getattr__ answers after the module's own lookup" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.15 prints these: the PEP 562 hook in the module's dict answers first.
    try expectPython(box.py,
        \\import sys, types
        \\class Lazy(types.ModuleType):
        \\    def __getattr__(self, name):
        \\        if name.startswith("_"):
        \\            raise AttributeError(name)
        \\        return "loaded " + name
        \\lazy = Lazy("lazy")
        \\lazy.kept = 1
        \\print(lazy.kept, lazy.numpy, getattr(lazy, "pandas"), hasattr(lazy, "_hidden"))
        \\sys.modules["lazy"] = lazy
        \\from lazy import scipy
        \\print(scipy)
        \\plain = types.ModuleType("plain")
        \\plain.__getattr__ = lambda name: "pep 562 " + name
        \\print(plain.anything)
        \\class Both(types.ModuleType):
        \\    def __getattr__(self, name):
        \\        return "class " + name
        \\both = Both("both")
        \\both.__getattr__ = lambda name: "module " + name
        \\print(both.first)
        \\try:
        \\    types.ModuleType("bare").missing
        \\except AttributeError as e:
        \\    print(e)
    , 0,
        \\1 loaded numpy loaded pandas False
        \\loaded scipy
        \\pep 562 anything
        \\module first
        \\module 'bare' has no attribute 'missing'
        \\
    , "");
}

test "py: a lazy module takes the module class back at its first read" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // `_LazyModule.__getattribute__` sets `__class__` to `module`, a built-in class, which
    // CPython allows between ModuleType classes and refuses for any other.
    try expectPython(box.py,
        \\import importlib.abc, importlib.util, sys
        \\class Loader(importlib.abc.Loader):
        \\    def exec_module(self, module):
        \\        module.answer = 42
        \\spec = importlib.util.spec_from_loader("lazy_mod", importlib.util.LazyLoader(Loader()))
        \\module = importlib.util.module_from_spec(spec)
        \\sys.modules["lazy_mod"] = module
        \\spec.loader.exec_module(module)
        \\print(type(module).__name__)
        \\print(module.answer, type(module).__name__)
        \\try:
        \\    module.__class__ = int
        \\except TypeError as e:
        \\    print(e)
    , 0,
        \\_LazyModule
        \\42 module
        \\__class__ assignment only supported for mutable types or ModuleType subclasses
        \\
    , "");
}

test "py: unittest is CPython's package, with case, util and mock" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.15 prints these, with the filter the script applies to its own report.
    try expectPython(box.py,
        \\import io, os, re, unittest
        \\from unittest import mock
        \\from unittest.case import SkipTest
        \\from unittest.util import safe_repr
        \\print(SkipTest is unittest.SkipTest, safe_repr("x" * 90, short=True)[-20:])
        \\prices = mock.MagicMock()
        \\prices.lookup.return_value = 3
        \\print(prices.lookup("apple"), prices.lookup.call_args, prices.lookup.call_count)
        \\with mock.patch("os.getcwd", return_value="/patched"):
        \\    print(os.getcwd())
        \\class Cart(unittest.TestCase):
        \\    def test_total(self):
        \\        self.assertEqual([1, 2, 3], [1, 2, 4])
        \\    @mock.patch("os.getcwd", return_value="/x")
        \\    def test_patched(self, getcwd):
        \\        self.assertEqual(os.getcwd(), "/x")
        \\out = io.StringIO()
        \\suite = unittest.defaultTestLoader.loadTestsFromTestCase(Cart)
        \\unittest.TextTestRunner(stream=out, verbosity=0).run(suite)
        \\# Source lines and carets depend on the file, so the filter drops them and the path.
        \\for line in out.getvalue().splitlines():
        \\    if not line.startswith("    "):
        \\        print(re.sub(r'File ".*"|in [0-9.]+s$', "F", line))
    , 0,
        \\True xxxxx [truncated]...
        \\3 call('apple') 1
        \\/patched
        \\======================================================================
        \\FAIL: test_total (__main__.Cart.test_total)
        \\----------------------------------------------------------------------
        \\Traceback (most recent call last):
        \\  F, line 13, in test_total
        \\AssertionError: Lists differ: [1, 2, 3] != [1, 2, 4]
        \\
        \\First differing element 2:
        \\3
        \\4
        \\
        \\- [1, 2, 3]
        \\?        ^
        \\
        \\+ [1, 2, 4]
        \\?        ^
        \\
        \\
        \\----------------------------------------------------------------------
        \\Ran 2 tests F
        \\
        \\FAILED (failures=1)
        \\
    , "");
}

test "py: ctypes holds the simple C types and their sizes, without foreign calls" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.15 prints these on x86_64 Linux. pandas imports ctypes unconditionally.
    try expectPython(box.py,
        \\import ctypes as c
        \\print(c.sizeof(c.c_int), c.sizeof(c.c_long), c.sizeof(c.c_void_p))
        \\print(c.alignment(c.c_double), c.c_longlong is c.c_long, c.c_size_t.__name__)
        \\print(c.c_int(2**32 + 5), c.c_int8(200).value, c.c_float(1.1).value)
        \\print(c.c_bool(5), c.c_char(97), c.c_void_p(0).value, c.c_double(2))
        \\class Count(c.c_uint16):
        \\    pass
        \\print(Count(-1).value, c.sizeof(Count(3)), repr(Count(3)).startswith("<Count object at"))
        \\for bad in (lambda: c.c_int(1.5), lambda: c.c_wchar("ab"), lambda: c.sizeof(3)):
        \\    try:
        \\        bad()
        \\    except TypeError as e:
        \\        print(e)
    , 0,
        \\4 8 8
        \\8 True c_ulong
        \\c_int(5) -56 1.100000023841858
        \\c_bool(True) c_char(b'a') None c_double(2.0)
        \\65535 2 True
        \\'float' object cannot be interpreted as an integer
        \\a unicode character expected, not a string of length 2
        \\this type has no size
        \\
    , "");
}

test "py: _lzma decodes a stream longer than its dictionary" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // liblzma wrote the first stream from 10,240 bytes with a dictionary of 4,096. The second
    // reaches 5,008 bytes back, and its header here names the smaller dictionary, which
    // CPython refuses too.
    try expectPython(box.py,
        \\import _lzma, binascii
        \\data = binascii.a2b_base64(b'EgAQAAD//////////wAAAEJERYGVD0JzxCnS/fGLqIOesKowdQse85NmtBf5'
        \\                           b'ALSeeJ6YvEdDgvkoz+N2IsJahvubeRNHZnehpp7YWrxKuqd788tPJbNa84Ne'
        \\                           b'Sim2nCa3S/vFHfEU9EzQjToXP/JbhBSxXfzC3Rr///vv4AA=')
        \\want = bytes(range(64)) * 160
        \\d = _lzma.LZMADecompressor()
        \\print(d.decompress(data) == want, d.eof)
        \\f = [{'id': _lzma.FILTER_LZMA1, 'dict_size': 4096, 'lc': 0, 'lp': 2, 'pb': 0}]
        \\print(_lzma.LZMADecompressor(_lzma.FORMAT_RAW, filters=f).decompress(data[13:]) == want)
        \\far = binascii.a2b_base64(b'XQAAAQD//////////wAzGEqmJ001+k/rtVvsnGYrunnn0tOGz5bMXs439xOR'
        \\                          b'+SUHWGo6l8B2o///8SVXwA==')
        \\print(_lzma.LZMADecompressor().decompress(far) == b'far away' + bytes(5000) + b'far away')
        \\try:
        \\    _lzma.LZMADecompressor().decompress(far[:1] + b'\0\x10\0\0' + far[5:])
        \\except _lzma.LZMAError as e:
        \\    print(e)
    , 0, "True True\nTrue\nTrue\nCorrupt input data\n", "");
}

test "sh: awk keeps the last record for END after a rule rebuilds it" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // gawk 5.2.1 printed this. Each `$0` is long enough to live outside the first scratch block.
    try expectScript(box.sh,
        \\seq 1 3 | awk '{ $0 = $0 sprintf("%03000d", $1); $2 = "end" } END { print length($0), substr($1, 1, 3), $2 }'
        \\printf 'a b\nc d\n' | awk '{ $2 = $2 "x" } END { s = "12345678" "9"; print $0; print $2, NF, s }'
        \\printf 'a1b\n' | awk -v FS=1 '{ $0 = $0 "1c" } END { print $3; print gensub(/[a-c]/, "<&>", "g") }'
    , 0, "3005 300 end\nc dx\ndx 2 123456789\nc\n<a>1<b>1<c>\n", "");
}

test "sh: awk takes a huge gensub count and compares a NaN" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // gawk 5.2.1 printed this: a NaN differs from every number and sorts after them.
    try expectScript(box.sh,
        \\awk 'BEGIN {
        \\  print gensub(/a/, "b", 1e300, "aaa"), gensub(/a/, "b", 4294967297, "aaa"), gensub(/a/, "b", 2, "aaa")
        \\  n = log(-1)
        \\  print (n < 1), (n > 1), (n == 1), (n != 1), (n == n), (n <= 1), (n >= 1), (1 < n), (1 > n)
        \\  a[1] = n; a[2] = 5; a[3] = "x"; a[4] = -1
        \\  k = asort(a)
        \\  print k, a[1], a[2], a[4], mktime("9223372036854775807 1 1 0 0 0")
        \\}' 2>&1
        \\echo x | awk '{ print $(log(-1)) }' 2>&1
        \\echo x | awk '{ print $(-1e300) }' 2>&1
    , 2, "aaa aaa aba\n0 0 0 1 0 0 0 0 0\n4 -1 5 x -1\n" ++
        "awk: cmd. line:1: fatal: attempt to access field -2147483648\n" ++
        "awk: cmd. line:1: fatal: attempt to access field -2147483648\n", "");
}

test "sh: jq checks a slice named by an object path" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // jq 1.7.1 printed this.
    try expectScript(box.sh,
        \\for p in 'delpaths([[{"a":1}]])' 'delpaths([[{}]])' 'delpaths([[{"start":"x","end":1}]])' 'setpath([{"end":1}];[3])' 'getpath([{"a":1}])' 'setpath([20000000000];3)' 'delpaths([[{"end":1,"start":0}]])' 'setpath([{"start":0,"end":1,"z":2}];[3])'; do
        \\  jq -nc "[1,2] | try $p catch ."
        \\done
    , 0, "\"Array/string slice indices must be integers\"\n" ++
        "\"Array/string slice indices must be integers\"\n" ++
        "\"Array/string slice indices must be integers\"\n" ++
        "\"Array/string slice indices must be integers\"\n" ++
        "\"Array/string slice indices must be integers\"\n" ++
        "\"Array index too large\"\n[2]\n[3,2]\n", "");
}

test "py: _lzma encodes LZMA1 without literal context" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // liblzma reads the stream back, and writes the same bytes for three literals.
    try expectPython(box.py,
        \\import _lzma
        \\for lc in 0, 1, 4:
        \\    f = [{'id': _lzma.FILTER_LZMA1, 'lc': lc, 'lp': 0, 'pb': 0}]
        \\    c = _lzma.LZMACompressor(_lzma.FORMAT_RAW, filters=f)
        \\    packed = c.compress(b'abc') + c.flush()
        \\    print(packed.hex(), _lzma.LZMADecompressor(_lzma.FORMAT_RAW, filters=f).decompress(packed))
    , 0, "003099abd6190d36fff3210000 b'abc'\n003099abd6190d36fff3210000 b'abc'\n" ++
        "0030994dd89588a4fff66f4000 b'abc'\n", "");
}

test "sh: date carries months past 1,200 and refuses times out of range" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // GNU coreutils 9.7 printed the `-d` lines, and `-v` sets a month as BSD date does.
    try expectScript(box.sh,
        \\export TZ=UTC
        \\date -d '2024-01-31 1300 months' +%F
        \\date -d '2024-01-31 200 years ago' +%F
        \\date -d '2024-01-31 999999999 years' +%Y
        \\date -d '2024-01-31 99999999999 years' +%F 2>&1
        \\date -d '2024-01-31 9223372036854775807 months ago' +%F 2>&1
        \\date -d '@9223372036854775807' +%F 2>&1
        \\date -r 0 -v 2024m +%F
        \\date -r 0 -v +9223372036854775807y +%F 2>&1
    , 1, "2132-05-31\n1824-01-31\n1000002023\n" ++
        "date: invalid date ‘2024-01-31 99999999999 years’\n" ++
        "date: invalid date ‘2024-01-31 9223372036854775807 months ago’\n" ++
        "date: invalid date ‘@9223372036854775807’\n" ++
        "2138-08-01\ndate: +9223372036854775807y: illegal time adjustment\n", "");
}

test "sh: diff refuses a width of 0" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // GNU diffutils 3.10 printed this.
    try expectScript(box.sh,
        \\printf 'a\nb\n' > one; printf 'a\nc\n' > two
        \\diff -y -W 0 one two 2>&1
        \\diff -y -W 1 one two
    , 1, "diff: invalid width '0'\ndiff: Try 'diff --help' for more information.\n" ++
        " \n|\n", "");
}

test "sh: seq counts past 128 bits" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // GNU coreutils 9.7 printed this.
    try expectScript(box.sh,
        \\seq 170141183460469231731687303715884105728 170141183460469231731687303715884105728
        \\seq 170141183460469231731687303715884105727 170141183460469231731687303715884105729
        \\seq 170141183460469231731687303715884105728 | head -n 2
    , 0, "170141183460469231731687303715884105728\n" ++
        "170141183460469231731687303715884105727\n170141183460469231731687303715884105728\n" ++
        "170141183460469231731687303715884105729\n1\n2\n", "");
}

test "sh: jq refuses a date out of range" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // jq 1.7.1 printed this.
    try expectScript(box.sh,
        \\for q in '1e300|gmtime' 'nan|gmtime' '1e300|todate' '1e12|gmtime|.[0]' \
        \\  '[1e300,0,1,0,0,0]|mktime' '[2024,1e10,1,0,0,0]|mktime' '[1e300,0,1,0,0,0]|strftime("%Y")'; do
        \\  jq -nc "try ($q) catch ."
        \\done
    , 0, "\"error converting number of seconds since epoch to datetime\"\n" ++
        "\"error converting number of seconds since epoch to datetime\"\n" ++
        "\"error converting number of seconds since epoch to datetime\"\n" ++ "33658\n" ++
        "\"mktime requires parsed datetime inputs\"\n" ++
        "\"mktime requires parsed datetime inputs\"\n" ++
        "\"strftime/1 requires parsed datetime inputs\"\n", "");
}

test "py: assignments to a function or an exception check their type" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this. The calls ran with the bad value before.
    try expectPython(box.py,
        \\def f(a=1, *, b=2): return a + b
        \\def outer():
        \\    x = 1
        \\    def inner(): return x
        \\    return inner
        \\e = ValueError()
        \\def attempt(o, name, value):
        \\    try:
        \\        setattr(o, name, value)
        \\    except (TypeError, ValueError) as x:
        \\        print(type(x).__name__, x)
        \\for name in ("__defaults__", "__kwdefaults__", "__code__", "__name__", "__qualname__", "__dict__"):
        \\    attempt(f, name, 5)
        \\attempt(f, "__code__", outer().__code__)
        \\for name in "__traceback__", "__context__", "__suppress_context__":
        \\    attempt(e, name, 5)
        \\try:
        \\    e.with_traceback(5)
        \\except TypeError as x:
        \\    print(x)
        \\try:
        \\    type(f)(outer().__code__, {}, "g", None, (5,))
        \\except TypeError as x:
        \\    print(x)
        \\f.__defaults__, f.__kwdefaults__ = (5,), None
        \\print(f(b=1), f(b=2))
        \\f.__defaults__ = None
        \\f.__code__ = (lambda: 7).__code__
        \\print(f())
        \\def g(a): return a
        \\f.__defaults__ = g.__defaults__ = 1, 2
        \\print(f(), g(), g(5))
        \\try:
        \\    f(1)
        \\except TypeError as x:
        \\    print(x)
    , 0,
        \\TypeError __defaults__ must be set to a tuple object
        \\TypeError __kwdefaults__ must be set to a dict object
        \\TypeError __code__ must be set to a code object
        \\TypeError __name__ must be set to a string object
        \\TypeError __qualname__ must be set to a string object
        \\TypeError __dict__ must be set to a dictionary, not a 'int'
        \\ValueError f() requires a code object with 0 free vars, not 1
        \\TypeError __traceback__ must be a traceback or None
        \\TypeError exception context must be None or derive from BaseException
        \\TypeError attribute value type must be bool
        \\__traceback__ must be a traceback or None
        \\arg 5 (closure) expected cell, found int
        \\6 7
        \\7
        \\7 2 5
        \\f() takes from -2 to 0 positional arguments but 1 was given
        \\
    , "");
}

test "py: sys._getframe refuses a depth that is no integer" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this, but for the wording of a depth past a C int.
    try expectPython(box.py,
        \\import sys
        \\for args in ("a",), (1.5,), (None,), (1, 2), (10**30,), (50,):
        \\    try:
        \\        sys._getframe(*args)
        \\    except (TypeError, ValueError, IndexError) as e:
        \\        print(e)
        \\print(sys._getframe(-1) is sys._getframe(), sys._getframe(True and 0).f_code.co_name)
    , 0,
        \\'str' object cannot be interpreted as an integer
        \\'float' object cannot be interpreted as an integer
        \\'NoneType' object cannot be interpreted as an integer
        \\_getframe expected at most 1 argument, got 2
        \\cannot fit 'int' into an index-sized integer
        \\call stack is not deep enough
        \\True <module>
        \\
    , "");
}

test "py: a comparison or hash of deep nesting raises RecursionError" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython raises RecursionError for the lists that hold themselves, and has no fixed bound
    // for the others. Every one of these overflowed the native stack before.
    try expectPython(box.py,
        \\import types
        \\def deep(wrap):
        \\    x = ()
        \\    for _ in range(60000):
        \\        x = wrap(x)
        \\    return x
        \\def attempt(name, f):
        \\    try:
        \\        print(name, f())
        \\    except RecursionError as e:
        \\        print(name, e)
        \\a, b = [], []
        \\a.append(a)
        \\b.append(b)
        \\attempt("==", lambda: a == b)
        \\attempt("<", lambda: a < b)
        \\attempt("in", lambda: a in [b])
        \\s, t = deep(lambda x: (x,)), deep(lambda x: (x,))
        \\attempt("tuple", lambda: s == t)
        \\attempt("order", lambda: s < t)
        \\attempt("hash", lambda: hash(s))
        \\attempt("dict", lambda: deep(lambda x: {1: x}) == deep(lambda x: {1: x}))
        \\attempt("slice", lambda: hash(deep(lambda x: slice(x))))
        \\attempt("method", lambda: hash(deep(lambda x: types.MethodType(x or len, 1))))
        \\s = t = ()
        \\for _ in range(900):
        \\    s, t = (s,), (t,)
        \\print(s == t, hash(s) == hash(t), s < t)
    , 0,
        \\== maximum recursion depth exceeded in comparison
        \\< maximum recursion depth exceeded in comparison
        \\in maximum recursion depth exceeded in comparison
        \\tuple maximum recursion depth exceeded in comparison
        \\order maximum recursion depth exceeded in comparison
        \\hash maximum recursion depth exceeded in comparison
        \\dict maximum recursion depth exceeded in comparison
        \\slice maximum recursion depth exceeded in comparison
        \\method maximum recursion depth exceeded in comparison
        \\True True False
        \\
    , "");
}

test "py: a set keeps each member when it grows" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The hashes share their low bits, so each insert fills a run and jumps past it.
    try expectPython(box.py,
        \\s = {n << 20 for n in range(24)}
        \\print(len(s), all(n << 20 in s for n in range(24)), len(s | {n << 20 for n in range(24)}))
        \\for shift in range(4, 40):
        \\    for size in 5, 24, 100, 700:
        \\        s = set(n << shift for n in range(size))
        \\        assert all(n << shift in s for n in range(size)), (shift, size)
        \\        s.difference_update([n << shift for n in range(size)])
        \\        assert not s, (shift, size)
    , 0,
        \\24 True 24
        \\
    , "");
}

test "py: async without for in a comprehension is a syntax error" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this.
    try expectPython(box.py,
        \\for source in "[x async y]", "{x async y}", "(x async y)", "f(x async y)", "{x: 1 async y}", "[x for y in z async w]":
        \\    try:
        \\        compile(source, "", "eval")
        \\    except SyntaxError as e:
        \\        print(e.msg, e.offset)
    , 0,
        \\invalid syntax 10
        \\invalid syntax 10
        \\invalid syntax 10
        \\invalid syntax 11
        \\invalid syntax 13
        \\invalid syntax 21
        \\
    , "");
}

test "py: a tuple without items may end at the heap's last byte" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .memory_bytes = 64 << 20 } });
    // Each sum is a header without items. The live bytes keep the heap at its full size, and
    // the pads move the cells, so in one of the rounds a header ends where the heap does.
    try expectPython(view.py,
        \\class T(tuple):
        \\    pass
        \\u = T()
        \\keep = [b"x" * 1000000 for _ in range(45)]
        \\for r in range(3):
        \\    pad = b"y" * (8 * r)
        \\    for n in range(1000000):
        \\        s = u + u
        \\print(s)
    , 0, "()\n", "");
}

test "py: a subclass of int or str is not bytes" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this. The first call stopped the host before.
    try expectPython(box.py,
        \\import struct
        \\class I(int): pass
        \\class S(str): pass
        \\class B(bytes): pass
        \\for fmt, v in ("3s", I(5)), ("3s", S("a")), ("c", S("a")), ("p", I(3)), ("3s", B(b"ab")):
        \\    try:
        \\        print(struct.pack(fmt, v))
        \\    except struct.error as e:
        \\        print(e)
    , 0,
        \\argument for 's' must be a bytes object
        \\argument for 's' must be a bytes object
        \\char format requires a bytes object of length 1
        \\argument for 'p' must be a bytes object
        \\b'ab\x00'
        \\
    , "");
}

test "py: the methods of a property check their argument count" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this.
    try expectPython(box.py,
        \\p = property(lambda self: 1, lambda self, v: None, lambda self: None)
        \\for name in "__set__", "__delete__", "getter", "setter", "deleter":
        \\    for args in (), (1,), (1, 2), (1, 2, 3):
        \\        try:
        \\            print(name, len(args), type(getattr(p, name)(*args)).__name__)
        \\        except TypeError as e:
        \\            print(name, len(args), e)
    , 0,
        \\__set__ 0  expected 2 arguments, got 0
        \\__set__ 1  expected 2 arguments, got 1
        \\__set__ 2 NoneType
        \\__set__ 3  expected 2 arguments, got 3
        \\__delete__ 0 expected 1 argument, got 0
        \\__delete__ 1 NoneType
        \\__delete__ 2 expected 1 argument, got 2
        \\__delete__ 3 expected 1 argument, got 3
        \\getter 0 property.getter() takes exactly one argument (0 given)
        \\getter 1 property
        \\getter 2 property.getter() takes exactly one argument (2 given)
        \\getter 3 property.getter() takes exactly one argument (3 given)
        \\setter 0 property.setter() takes exactly one argument (0 given)
        \\setter 1 property
        \\setter 2 property.setter() takes exactly one argument (2 given)
        \\setter 3 property.setter() takes exactly one argument (3 given)
        \\deleter 0 property.deleter() takes exactly one argument (0 given)
        \\deleter 1 property
        \\deleter 2 property.deleter() takes exactly one argument (2 given)
        \\deleter 3 property.deleter() takes exactly one argument (3 given)
        \\
    , "");
}

test "py: a weak cell has a class to show" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython has no such cell, so this is the machine's own answer.
    try expectPython(box.py,
        \\import weakref
        \\class A:
        \\    pass
        \\a = A()
        \\cell = weakref.ref(a)._wr_cell
        \\print(type(cell), isinstance(cell, object))
    , 0, "<class 'object'> True\n", "");
}

test "sh: a tool that the command hash finds waits on a full pipe" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // The first call hashes the tool, and the next finds it by its hash.
    try expectScript(box.sh,
        \\seq 1; seq 50000 | wc -l
        \\/usr/bin/seq 50000 | wc -l
        \\seq 50000 | tail -n 1
    , 0,
        \\1
        \\50000
        \\50000
        \\50000
        \\
    , "");
}

test "sh: rg shows a line with two multiline matches once" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // ripgrep 14.1.0 printed this.
    try expectScript(box.sh,
        \\printf 'foo boo\nbar oo\n' > f
        \\rg -U 'o+' f; rg -nU 'oo\nbar|oo' f
    , 0,
        \\foo boo
        \\bar oo
        \\1:foo boo
        \\2:bar oo
        \\
    , "");
}

test "sh: git reports a commit or a stash without parents" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // git 2.55.0 printed this.
    try expectScript(box.sh,
        \\{
        \\export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@b GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@b
        \\git init -q -b main r; cd r
        \\git commit --amend; echo "amend $?"
        \\echo a > a; git add a; git commit -qm one
        \\mkdir -p .git/logs/refs; git rev-parse HEAD > .git/refs/stash
        \\printf '%040d %s a <a@b> 1 +0000\tx\n' 0 $(git rev-parse HEAD) > .git/logs/refs/stash
        \\for c in show pop apply; do git stash $c; echo "stash $c $?"; done
        \\git rev-parse --short=50 HEAD | wc -c
        \\} 2>&1
    , 0,
        \\fatal: You have nothing to amend.
        \\amend 128
        \\fatal: 'refs/stash@{0}' is not a stash-like commit
        \\stash show 128
        \\fatal: 'refs/stash@{0}' is not a stash-like commit
        \\stash pop 128
        \\fatal: 'refs/stash@{0}' is not a stash-like commit
        \\stash apply 128
        \\41
        \\
    , "");
}

test "sh: git refuses each work tree command in a bare repository" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // git 2.55.0 printed this.
    try expectScript(box.sh,
        \\{
        \\export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@b GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@b
        \\git init -q -b main r; git init -q -b main --bare b; cd r
        \\echo a > a; git add a; git commit -qm one
        \\git remote add o ../b; git push -q o main 2> /dev/null; cd ../b
        \\for c in 'commit -a -m y' 'commit --amend -m y' 'checkout main' 'checkout -b x' \
        \\    'switch -c x' 'add a' 'rm a' 'mv a b' 'restore a' stash 'stash list' 'rebase main' \
        \\    status diff 'diff HEAD' 'grep a' 'ls-files -m' 'ls-files -o' 'ls-files -d'; do
        \\  said=$(git $c 2>&1); echo "$? $said"
        \\done | sort | uniq -c
        \\git ls-files; echo "ls $?"; git log --format=%s
        \\} 2>&1
    , 0,
        \\     19 128 fatal: this operation must be run in a work tree
        \\ls 0
        \\one
        \\
    , "");
}

test "sh: jq orders a NaN below every number" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // jq 1.7 printed this. A NaN is also below another NaN on its right, so none equals itself.
    try expectScript(box.sh,
        \\jq -nc '[nan,1,nan,2]|sort, ([1,nan]|min), ([nan,1]|max), ([nan,nan,1]|unique|length)'
        \\jq -nc '[nan<nan, nan==nan, nan>nan, 1<nan, nan<=nan, nan>=nan, nan!=nan, [nan]<[nan]]'
        \\jq -nc '([nan,nan]|group_by(.)|length), ([nan,1]|sort_by(.)), ([[nan,1],[nan,0]]|sort)'
        \\jq -nc '[range(40)|if . % 3 == 0 then nan else 40 - . end]|sort|.[14:18]'
    , 0,
        \\[null,null,1,2]
        \\null
        \\1
        \\3
        \\[true,false,false,false,true,false,true,true]
        \\2
        \\[null,1]
        \\[[null,1],[null,0]]
        \\[2,3,5,6]
        \\
    , "");
}

test "py: a power of 0, 1 or -1 takes no time for its exponent" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this. One step for each unit of the exponent would take minutes.
    try expectPython(box.py,
        \\n = 10 ** 12
        \\print(1 ** n, 0 ** n, (-1) ** n, (-1) ** (n + 1), 0 ** 0, True ** n)
        \\print((1).__pow__(n), pow(-1, n + 1), pow(-1, n + 1, 7), pow(0, n, 7), n.__rpow__(1))
        \\print(2 ** 62, (-2) ** 63, 3 ** 40)
    , 0,
        \\1 0 1 -1 1 1
        \\1 -1 6 0 1
        \\4611686018427387904 -9223372036854775808 12157665459056928801
        \\
    , "");
}

test "py: an empty bytes repeated takes no time for its count" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this. One step for each repetition would take minutes.
    try expectPython(box.py,
        \\n = 10 ** 12
        \\print(b"" * n, bytearray() * n, "" * n, () * n, [] * n, b"ab" * 0, bytearray(b"ab") * 2)
    , 0, "b'' bytearray(b'')  () [] b'' bytearray(b'abab')\n", "");
}

test "py: int reads long digits in linear time or charges for them" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    const view = try box.scope(.{ .limits = .{ .fuel = 1 << 24 } });
    // CPython 3.13 printed this. A digit of base 32 or 8 crosses limbs.
    try expectPython(view.py,
        \\s = "f1_e0" + "9a" * 1000000
        \\print(hex(int(s, 16)) == "0x" + s.replace("_", ""))
        \\print(int("vutsr0123456789", 32), int("-0o7654321076543210765432107", 0), int("1" * 70, 2))
        \\print(int("z" * 1000, 36) == 36 ** 1000 - 1)
    , 0,
        \\True
        \\37739618817081529801993 -37007935826994711114823 1180591620717411303423
        \\True
        \\
    , "");
    try expectError(error.Limit, view.py.exec("int('1' * 2000000, 36)", .{}));
}

test "sh: a last pipeline command that ends early gives back the shell's input" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // bash 5.2.37 printed this.
    try expectScript(box.sh,
        \\shopt -s lastpipe
        \\exec <<END
        \\one
        \\two
        \\three
        \\END
        \\echo a | while read l; do [[ ${l:0:1e} == x ]]; done 2>/dev/null
        \\read x; echo "$? [$x]"
        \\for i in 1 2; do echo b | { read y; break; }; done
        \\read x; echo "$? [$x] $i $y"
        \\f() { echo c | { read y; return 3; }; }
        \\f; echo $?
        \\read x; echo "$? [$x] $y"
        \\echo d | cat
    , 0,
        \\0 [one]
        \\0 [two] 1 b
        \\3
        \\0 [three] c
        \\d
        \\
    , "");
}

test "sh: a function with arguments that nests too deep ends with its limit" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // The bound falls between the frame of a call and the frame of its body for one of the two.
    try expectError(error.Limit, box.sh.exec("f() { f a b; }; f a"));
    try expectError(error.Limit, box.sh.exec("f() { f a b; }; x=1 f a"));
    try expectScript(box.sh, "f() { echo $# $2; }; f a b", 0, "2 b\n", "");
}

test "tools: a call inside awk, sed or fd fails in exec instead of waiting" {
    var peer: Peer = .{};
    defer peer.log.deinit(gpa);
    var site: Site = .{};
    defer site.sent.deinit(gpa);
    var box = try Runtime.create(gpa, io, .{
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{
            sdk.fs(.{}),                                                                                             sdk.sh(),
            sdk.python(),                                                                                            sdk.network(.{ .context = &site, .send = Site.send }),
            sdk.tool(.{ .name = "market", .actions = &.{.{ .name = "price", .context = &peer, .run = Peer.run }} }),
        },
    });
    defer box.deinit();
    // These tools keep no frames, so a shell inside one cannot wait for the host.
    const held =
        \\awk 'BEGIN { system("market.price 1; echo $?") }'
        \\awk 'BEGIN { "market.price 2" | getline x; print "[" x "]" }'
        \\awk 'BEGIN { print 3 | "xargs market.price" }'
        \\awk 'BEGIN { system("curl -s https://api.example.org/price; echo $?") }'
        \\echo | sed 'e market.price 4'
        \\awk 'BEGIN { system("python3 -c \"print(6 * 7)\nfor n in range(200000): pass\"") }'
        \\market.price 5
    ;
    var ran = try box.sh.exec(held);
    defer ran.deinit();
    try expectEqualStrings("1\n[]\n7\n\n42\n5\n", ran.stdout);
    // `curl -s` says nothing, and `sed` leaves out what its command printed to stderr.
    try expectEqualStrings(
        \\market.price: cannot wait inside another command
        \\market.price: cannot wait inside another command
        \\market.price: cannot wait inside another command
        \\
    , ran.stderr);
    try expectEqualStrings("5 ", peer.log.items);
    try expectEqual(0, site.sent.items.len);
    // `xargs`, `find` and `timeout` run their commands in the shell's own frames, which wait.
    try expectScript(box.sh, "echo 6 | xargs market.price; timeout 9 market.price 7; env market.price 8", 0, "6\n7\n8\n", "");
}

test "tools: python3 inside awk ends a call after its first slice" {
    var peer: Peer = .{};
    defer peer.log.deinit(gpa);
    var box = try Runtime.create(gpa, io, .{ .tools = &.{
        sdk.fs(.{}),
        sdk.sh(),
        sdk.python(),
        sdk.tool(.{ .name = "market", .actions = &.{.{ .name = "price", .context = &peer, .run = Peer.run }} }),
    } });
    defer box.deinit();
    // The loop outlasts one slice, so the call falls in a later one.
    try expectScript(box.sh,
        \\echo 'for n in range(300000): pass
        \\try: tools.market.price(1)
        \\except Exception as e: print(e)
        \\print("after")' > call.py
        \\awk 'BEGIN { system("python3 call.py") }'
        \\echo end
    , 0, "cannot wait inside another command\nafter\nend\n", "");
    try expectEqualStrings("", peer.log.items);
}

test "sh: touch refuses a time its files cannot hold" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // 2^63 nanoseconds end at 2262-04-11T23:47:16Z.
    try expectScript(box.sh,
        \\touch -d @9223372036 last && stat -c %Y last
        \\touch -d @-9223372036 first && stat -c %Y first
        \\touch -d 2262-04-11T23:47:16Z iso && stat -c %Y iso
        \\for t in @9223372037 @68719476736 @-9223372037 9999-01-01 2262-04-11T23:47:17Z '9999999999 days ago' '99999999999999 weeks'
        \\do touch -d "$t" q 2>&1; done
        \\touch -t 999901010000 q 2>&1
        \\ls
    , 0,
        \\9223372036
        \\-9223372036
        \\9223372036
        \\touch: invalid date format ‘@9223372037’
        \\touch: invalid date format ‘@68719476736’
        \\touch: invalid date format ‘@-9223372037’
        \\touch: invalid date format ‘9999-01-01’
        \\touch: invalid date format ‘2262-04-11T23:47:17Z’
        \\touch: invalid date format ‘9999999999 days ago’
        \\touch: invalid date format ‘99999999999999 weeks’
        \\touch: invalid date format ‘999901010000’
        \\first
        \\iso
        \\last
        \\
    , "");
}

test "sh: inspect reports a command with an empty name" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh(), sdk.python() } });
    defer box.deinit();
    for ([_][]const u8{
        "if ''; then echo a; fi",     "\"\" x > out",     "while ! ''; do break; done",
        "f() { '' a; }; f; cd /; ''", "'' | '' & x=1 ''", "echo x > a; cp a b; '' b",
    }) |source| {
        for ([_]bool{ false, true }) |exec| {
            var inspection = try box.sh.inspect(source, .{ .exec = exec });
            defer inspection.deinit();
            const empty = for (inspection.report.commands) |c| {
                if (c.name) |name| if (name.len == 0) break c;
            } else return error.Missing;
            try expectEqual(.unknown, empty.kind);
        }
    }
    try expectScript(box.sh, "if ''; then echo a; else echo $?; fi", 0, "127\n", "sh: line 1: : command not found\n");
}

test "sh: an empty name is no command, variable or hashed tool" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // bash 5.2.37 printed this, with its own name before each message.
    try expectScript(box.sh,
        \\exec 2>&1
        \\hash ''; echo $?
        \\test -v ''; echo $?; [[ -v '' ]]; echo $?; [[ -v '[1]' ]]; echo $?
        \\set -o posix; '' a; echo $?; f() { ''; }; f; echo $?
    , 0,
        \\sh: line 2: hash: : not found
        \\1
        \\1
        \\1
        \\1
        \\sh: line 4: : command not found
        \\127
        \\sh: line 4: : command not found
        \\127
        \\
    , "");
}

test "sh: declare and hash take an empty name and an empty path" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // bash 5.2.37 printed this, with its own name before each message.
    try expectScript(box.sh,
        \\exec 2>&1; > z
        \\declare -p ''; typeset -p '' x
        \\hash -t ''; echo $?; hash -p /bin/ls ''; hash | tr '\t' '|'; hash -l; hash -t ''
        \\'' z; type ''; type -a ''; type -t ''; command -v ''; command -V ''; \
        \\  hash -d ''; hash -d ''; echo $?
        \\type -a ''; '' z; echo $?
        \\hash -p '' ls ''; hash -t ls; hash -l; ls z; echo $?; ''; echo $?; type ls
        \\hash -r; hash -p '' ls; command -v ls; type -aP ''; echo $?
        \\hash -p nofile ls; ls z; echo $?; hash -p /bin/bash ''; '' -c 'echo in'; dirs -v +0
    , 0,
        \\sh: line 2: declare: : not found
        \\sh: line 2: typeset: : not found
        \\sh: line 2: typeset: x: not found
        \\sh: line 3: hash: : not found
        \\1
        \\hits|command
        \\   0|/bin/ls
        \\builtin hash -p /bin/ls 
        \\/bin/ls
        \\z
        \\ is hashed (/bin/ls)
        \\sh: line 4: type: : not found
        \\file
        \\/bin/ls
        \\ is hashed (/bin/ls)
        \\sh: line 5: hash: : not found
        \\1
        \\sh: line 6: type: : not found
        \\sh: line 6: : command not found
        \\127
        \\
        \\builtin hash -p  ls
        \\builtin hash -p  
        \\sh: line 7: : No such file or directory
        \\127
        \\sh: line 7: : No such file or directory
        \\127
        \\ls is hashed ()
        \\
        \\1
        \\sh: line 9: nofile: No such file or directory
        \\127
        \\in
        \\ 0  /work
        \\
    , "");
}

test "sh: cat reports an empty operand" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    const missing = "cat: '': No such file or directory\n";
    try expectScript(box.sh, "echo a > f; cat '' f; echo $?", 0, "a\n1\n", missing);
}

test "sh: wait, pushd, shift and caller take numbers outside their range" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // bash 5.2.37 printed this, with its own name before each message.
    try expectScript(box.sh,
        \\exec 2>&1
        \\wait 0; echo $?
        \\cd /work; pushd +0; pushd +-0; echo $?
        \\pushd --9223372036854775807; echo $?
        \\set -- a b; shift 4294967296; echo $? $#
        \\shopt -s shift_verbose; shift 9223372036854775807; echo $?
        \\caller 4294967295; echo $?
    , 0,
        \\sh: line 2: wait: pid 0 is not a child of this shell
        \\127
        \\/work
        \\/work
        \\0
        \\sh: line 4: pushd: directory stack empty
        \\1
        \\1 2
        \\sh: line 6: shift: 9223372036854775807: shift count out of range
        \\1
        \\1
        \\
    , "");
}

test "sh: a substring takes the longest length" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    try expectScript(box.sh, "x=hello; echo ${x:1:9223372036854775807} ${x: -2:9223372036854775807}", 0, "ello lo\n", "");
}

test "sh: sed takes a range of any length" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // GNU sed 4.9 printed this.
    try expectScript(box.sh,
        \\seq 5 | sed -n '4,+18446744073709551615p'
        \\seq 5 | sed -n '3,~18446744073709551615p' | wc -l
        \\seq 5 | sed -n '2,~4p' | tr '\n' ' '
    , 0, "4\n5\n3\n2 3 4 ", "");
}

test "sh: diff takes a context longer than its files" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    try expectScript(box.sh,
        \\seq 9 > a; seq 9 | sed '1d;9d' > b
        \\diff -U 4294967295 a b | tail -n +3 | tr '\n' ' '
        \\diff -C 4294967295 a b | tail -n +3 | head -n 3 | tr '\n' ' '
    , 0, "@@ -1,9 +1,7 @@ -1  2  3  4  5  6  7  8 -9 *************** *** 1,9 **** - 1 ", "");
}

test "sh: sort -g orders a NaN below every number" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // GNU sort 9.7 printed this.
    try expectScript(box.sh,
        \\printf '%s\n' nan -nan 1 -0 x inf -inf 0 | sort -g | tr '\n' ' '
        \\printf '%s\n' nan -nan 1 -0 x inf -inf 0 | sort -gr | tr '\n' ' '
    , 0, "x -nan nan -inf -0 0 1 inf inf 1 0 -0 -inf nan -nan x ", "");
}

test "sh: a redirection refuses a descriptor past the table" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // bash 5.2.37 under `ulimit -n 256` printed this.
    try expectScript(box.sh,
        \\exec 2>&1
        \\300>&1 echo a; echo $?
        \\{ echo b; } 1000000>&1; echo $?
        \\echo x > f; cat 300<f; echo $?
        \\255>&1 echo c; 300>&- echo d
    , 0,
        \\sh: line 2: 1: Bad file descriptor
        \\1
        \\sh: line 3: 1: Bad file descriptor
        \\1
        \\sh: line 4: 300: Bad file descriptor
        \\1
        \\c
        \\d
        \\
    , "");
}

test "sh: an array's index wraps past the largest one" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // bash 5.2.37 printed this.
    try expectScript(box.sh,
        \\a=([9223372036854775807]=x y); echo ${#a[@]} ${a[-1]} ${a[9223372036854775807]}
        \\b[9223372036854775807]=1; b+=(2); echo ${#b[@]}
        \\b[-1]=3; echo ${b[9223372036854775807]}; unset 'b[-1]'; echo ${#b[@]}
        \\c=(1 2 3); c[-1]=9; echo ${c[@]} ${c[-3]}; c+=(4 [-1]=5); echo ${c[@]}
    , 0, "2 x x\n2\n3\n1\n1 2 9 1\n1 2 9 5\n", "");
}

test "sh: tr bounds the characters of a set and looks each up once" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // GNU tr printed these, on ASCII sets.
    try expectScript(box.sh, "echo abcd | tr a-d '[x*3]y'; echo abcd | tr a-c 'xyz[-*]'", 0, "xxxy\nxyzd\n", "");
    try expectError(error.Limit, box.sh.exec("echo abc | tr a-c '[x*65536]y'"));
    // A set of 65,280 characters maps a text of 200,000 without a scan of the set for each.
    try expectScript(box.sh, "printf %0200000d 7 | sed 's/0/\u{d7a3}/g' | tr '\u{100}-\u{ffff}' x | cut -c199998-", 0, "xx7\n", "");
}

test "sh: rg passes over its input once with -B and -U" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // ripgrep printed these. Work for each line or match on all before it would take minutes.
    try expectScript(box.sh,
        \\seq 400000 > f; rg -B 200000 zz f; rg -B 300000 '^400000$' f | cksum
        \\seq 20 > s; rg -n -B 2 '^(5|6|12|20)$' s | tr '\n' ' '; echo
        \\rg -U '1\n' f | cksum; rg -Un '9\n1|7' s | tr '\n' ' '; echo
        \\tr '\n' ' ' < f > g; rg -Uo '9 ' g | wc -l
    , 0,
        \\1121926857 2100007
        \\3-3 4-4 5:5 6:6 -- 10-10 11-11 12:12 -- 18-18 19-19 20:20 
        \\2978388568 268889
        \\7:7 9:9 10:10 17:17 
        \\40000
        \\
    , "");
}

test "py: byteswap refuses bytes that are no whole number of items" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    try expectPython(box.py,
        \\import array, gc
        \\swap = gc._native.array_swap
        \\for size in (1, 7, 9):
        \\    try: swap(bytearray(size), "d")
        \\    except ValueError as e: print(e)
        \\b = bytearray(range(8)); swap(b, "d"); swap(bytearray(), "d"); print(b.hex())
        \\a = array.array("H", [1, 256]); a.byteswap(); print(a.tolist())
    , 0, "bytes length not a multiple of item size\n" ++ "bytes length not a multiple of item size\n" ++
        "bytes length not a multiple of item size\n" ++ "0706050403020100\n[256, 1]\n", "");
}

test "py: a slice with a step passes over text once" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this. A walk from the start for each character would take hours.
    try expectPython(box.py,
        \\s = "aé€😀" * 250000
        \\print(s[::-1][:5], len(s[::-1]), s[::-1][::-1] == s, s[::3][:5], len(s[1::3]))
        \\print("aé€😀x"[::-2], "aé€😀x"[-2:0:-1], "aé€😀x"[3:0:-2], "aé€😀x"[1::4], "é"[::-1], "éa"[5::-3])
        \\print("aé€"[::2 ** 62], "aé€"[::-2 ** 63], "abcdef"[::-2], b"abc"[::-1], bytes(range(250, 256)).hex())
    , 0,
        \\😀€éa😀 1000000 True a😀€éa 333333
        \\x€a 😀€é 😀é é é a
        \\a € fdb b'cba' fafbfcfdfeff
        \\
    , "");
}

test "py: normalize orders a long run of marks in linear time" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this. A sort in quadratic time would take minutes.
    try expectPython(box.py,
        \\from unicodedata import normalize
        \\from hashlib import sha256
        \\marks = "\u0301\u0316\u0345\u031b\u0327" * 100000
        \\for form in ("NFC", "NFD"): print(sha256(normalize(form, "e" + marks).encode()).hexdigest()[:8])
        \\print(ascii(normalize("NFD", "\u0301\u0316" * 20))[:30], len(normalize("NFC", "e\u0301 " * 5000)))
    , 0,
        \\d9817153
        \\0fae788f
        \\'\u0316\u0316\u0316\u0316\u031 10000
        \\
    , "");
}

test "py: a float with a million decimals takes no time for its zeros" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this. Digits of 10^1000000 for each call would take minutes.
    try expectPython(box.py,
        \\from hashlib import sha256
        \\for i in range(20): a, b = "%.1000000f" % 1.5, format(5e-324, ".999999e")
        \\print(len(a), a[:4], set(a[3:]), len(b), b[:8], b[-8:])
        \\print(*(sha256(("%.*f" % (p, x)).encode()).hexdigest()[:8] for x in (5e-324, 1/3, 1.7e308) for p in (1073, 1074, 1075, 1300)))
        \\print(sha256(("%.1300g" % (1/3)).encode()).hexdigest()[:8], round(1.5, 99999))
    , 0,
        \\1000002 1.50 {'0'} 1000006 4.940656 000e-324
        \\09fa2ca2 f45aeb15 c1502b63 dfa88a6d 496764e0 3913227b bc6e5adf f3022049 3b1dd2ab 9e8299f0 e1216a71 0ebc8c70
        \\70a8ad7c 1.5
        \\
    , "");
}

test "py: a call on a huge int charges for its size" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each loop passes over 1 GB of an int or its digits, which the fuel must bound.
    const view = try box.scope(.{ .limits = .{ .fuel = 1 << 18 } });
    for ([_][]const u8{
        "-n",                "abs(m)", "+True + ~n", "hash(n)", "n.bit_count()", "n == k",   "n < k",      "n.to_bytes(1000001)",
        "int.from_bytes(b)", "hex(n)", "oct(n)",     "bin(n)",  "f'{n:x}'",      "'%x' % n", "int(s, 16)", "n.conjugate() | n",
    }) |call| {
        var buf: [256]u8 = undefined;
        const source = try std.fmt.bufPrint(&buf,
            \\n = 1 << 8000000; k = n + 0 + (1 << 3); m = -n; b = bytes(1000000); s = "f" * 2000000
            \\for i in range(1000): {s}
        , .{call});
        expectError(error.Limit, view.py.exec(source, .{})) catch |err| {
            std.debug.print("{s} charged too little\n", .{call});
            return err;
        };
    }
}

test "py: a native charges for the text, bytes and items it passes over" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each loop but the first passes over most of a gigabyte or more, which the fuel must bound.
    const view = try box.scope(.{ .limits = .{ .fuel = 1 << 20 } });
    for ([_][]const u8{
        "pass",
        "s + 'b'",
        "s.upper()",
        "s.find('b')",
        "s.rfind('b')",
        "s.count('b')",
        "'b' in s",
        "s.isalpha()",
        "s.isascii()",
        "s.islower()",
        "s.replace('b', 'c')",
        "s.split('b')",
        "s.partition('b')",
        "s.strip('a')",
        "s == q",
        "s < q",
        "s.startswith(q)",
        "int(s, 9)",
        "float(' ' + s)",
        "b.find(1)",
        "b.count(1)",
        "1 in b",
        "b == bytes(c)",
        "b.startswith(b)",
        "b.replace(b'1', b'')",
        "-1 in l",
        "l.count(-1)",
        "l == k",
        "t == u",
        "hash(t)",
        "l.insert(0, l.pop())",
        "f'{1:500000}'",
        "'%.99999f' % 1",
        "l.append(l.pop(0))",
        "l + l",
        "d == e",
        "x <= y",
        "s[::-1]",
        "('\u{e9}' * 99999)[::2]",
        "gc.collect()",
        "compile('a=1\\n' * 5000, '', 'exec')",
    }) |call| {
        var buf: [512]u8 = undefined;
        const source = try std.fmt.bufPrint(&buf,
            \\import gc
            \\s = "a" * 250000; q = "a" * 249999 + "a"; b = c = bytes(250000)
            \\l = list(range(20000)); k = l[:]; t = tuple(l); u = tuple(l)
            \\d = dict.fromkeys(l); e = dict(d); x = set(l); y = set(l)
            \\for i in range(5000):
            \\    try: {s}
            \\    except ValueError: pass
        , .{call});
        if (std.mem.eql(u8, call, "pass")) {
            try expectPython(view.py, source, 0, "", "");
            continue;
        }
        expectError(error.Limit, view.py.exec(source, .{})) catch |err| {
            std.debug.print("{s} charged too little\n", .{call});
            return err;
        };
    }
    // A short text and a scan from match to match cost what they did.
    try expectPython(box.py,
        \\s = "word " * 200000; i = n = 0
        \\while (i := s.find(" ", i) + 1): n += 1
        \\print(n, sum(w in "a b c" for w in "abcd" * 1000))
    , 0, "200000 3000\n", "");
}

/// Whether `source` ends within `fuel` units on a heap of `memory` bytes.
fn endsWithin(box: Runtime, fuel: u64, memory: u32, source: []const u8) !bool {
    const view = try box.scope(.{ .limits = .{ .fuel = fuel, .memory_bytes = memory } });
    var result = view.py.exec(source, .{}) catch |err| {
        try expectEqual(error.Limit, err);
        return false;
    };
    defer result.deinit();
    try expectEqualStrings("", result.stderr);
    return true;
}

/// The least fuel that `source` ends within, the same on a large heap and on the smallest.
fn pythonFuel(box: Runtime, source: []const u8) !u64 {
    var enough: u64 = 1 << 18;
    var short: u64 = 0;
    try expect(try endsWithin(box, enough, 64 << 20, source));
    while (enough - short > 1) {
        const middle = short + (enough - short) / 2;
        if (try endsWithin(box, middle, 64 << 20, source)) enough = middle else short = middle;
    }
    try expect(try endsWithin(box, enough, 4 << 20, source));
    try expect(!try endsWithin(box, short, 4 << 20, source));
    return enough;
}

test "py: an instruction charges the same bytes on every path and heap" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // Each loop writes `bytes` or more. The small heap collects more often, and an instruction
    // that a collection ran again took another path.
    const Case = struct { bytes: u64, setup: []const u8 = "", step: []const u8 };
    for ([_]Case{
        .{ .bytes = 24_000, .step = "l[a:]" },
        .{ .bytes = 12_000, .step = "l[::2]" },
        .{ .bytes = 24_000, .step = "t[a:]" },
        .{ .bytes = 24_000, .step = "l[a:] = k" },
        .{ .bytes = 12_000, .step = "l[::2] = l[a:1501]" },
        .{ .bytes = 24_000, .step = "l[a:a] = k; del l[a:3000]" },
        .{ .bytes = 8_000, .setup = "exec('def f():\\n return\\n ' + ';'.join('v%d=0' % i for i in range(1000)))", .step = "f()" },
        .{ .bytes = 4_096, .setup = "class R: __slots__ = ['r%d' % i for i in range(256)]\nclass S(R):\n    __slots__ = ['s%d' % i for i in range(256)]\n    def __init__(self): pass", .step = "S()" },
        .{ .bytes = 4_000, .setup = "def f(*x): return x\nu = (1,) * 500", .step = "f(*u)" },
        .{ .bytes = 100_000, .setup = "s = 'a' * 100000; d = {s: 1}; j = s[1:] + 'a'", .step = "d[j]" },
        .{ .bytes = 100_000, .setup = "s = 'a' * 100000; d = {s}; j = s[1:] + 'a'", .step = "j in d" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.step});
        var buf: [512]u8 = undefined;
        var used: [2]u64 = undefined;
        for (&used, [_]u32{ 100, 0 }) |*fuel, count| {
            const source = try std.fmt.bufPrint(&buf,
                \\l = list(range(3000)); t = tuple(l); k = l[1:]; a = 1
                \\{s}
                \\for i in range({d}):
                \\    {s}
            , .{ case.setup, count, case.step });
            fuel.* = try pythonFuel(box, source);
        }
        try expect(used[0] - used[1] >= 100 * case.bytes / 256);
    }
}

test "py: compile takes a tree with any position it may hold" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // CPython 3.13 printed this.
    try expectPython(box.py,
        \\import ast
        \\def shown(tree, mode="exec", **at):
        \\    for node in ast.walk(tree):
        \\        for name in node._attributes: setattr(node, name, at.get(name, 0))
        \\    names = {"a": 1}
        \\    try: exec(compile(tree, "f", mode), names)
        \\    except Exception as e: return "%s: %s" % (type(e).__name__, e)
        \\    return names.get("b")
        \\pattern = "match a:\n    case 2 | -3: pass\n    case [x, *y] | {'k': x, **y}: pass\n    case c: b = c"
        \\source = ["b = a", "b = [x for x in (a,)]", pattern, "def f[*T](*a: *T): return 5\nb = f()", "type b[T] = T; b = 6"]
        \\for text in source:
        \\    print(shown(ast.parse(text)), shown(ast.parse(text), end_lineno=1, end_col_offset=1), shown(ast.parse(text), lineno=-1, end_lineno=-1))
        \\one = dict(lineno=0, col_offset=0, end_lineno=1, end_col_offset=1)
        \\print(eval(compile(ast.Expression(ast.Constant((1, 2j), **one)), "f", "eval")))
        \\empty = ast.JoinedStr([ast.JoinedStr([], **one)], **one)
        \\print(repr(eval(compile(ast.Expression(empty), "f", "eval"))))
        \\print([eval(compile(ast.fix_missing_locations(ast.Expression(node([]))), "f", "eval")) for node in (ast.Set, ast.List, ast.Tuple)])
        \\print(shown(ast.parse("match a:\n    case x: pass\n    case y: pass")), shown(ast.parse("b = a"), lineno=2))
    , 0,
        \\1 1 1
        \\[1] [1] [1]
        \\1 1 1
        \\5 5 5
        \\6 6 6
        \\(1, 2j)
        \\''
        \\[set(), [], ()]
        \\SyntaxError: name capture 'x' makes remaining patterns unreachable (f, line 0) ValueError: AST node line range (2, 0) is not valid
        \\
    , "");
}

test "py: compile refuses a tree without the lists it needs" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.python()} });
    defer box.deinit();
    // The library checks a tree first, and a script can replace that check.
    try expectPython(box.py,
        \\import _ast, ast
        \\for name in list(vars(_ast)):
        \\    if name.startswith("_validate"): setattr(_ast, name, lambda *a: None)
        \\def empty(text, node, field, value=()):
        \\    tree = ast.parse(text)
        \\    for n in ast.walk(tree):
        \\        if type(n).__name__ == node: setattr(n, field, list(value))
        \\    try: compile(tree, "f", "exec")
        \\    except SystemError as e: return
        \\    print(text, "compiled")
        \\for case in [("a and b", "BoolOp", "values"), ("a < b", "Compare", "ops"), ("{1: 2}", "Dict", "keys"), ("[x for x in a]", "ListComp", "generators"),
        \\    ("def f(): pass", "FunctionDef", "body"), ("class A: pass", "ClassDef", "body"), ("try: pass\nexcept: pass", "Try", "handlers"),
        \\    ("match a:\n    case 1 | 2: pass", "MatchOr", "patterns"), ("match a:\n    case {1: b}: pass", "MatchMapping", "keys"),
        \\    ("match a:\n    case A(b=c): pass", "MatchClass", "kwd_attrs"), ("a = 1", "Assign", "targets"), ("del a", "Delete", "targets"),
        \\    ("with a: pass", "With", "items"), ("import a", "Import", "names"), ("def f(*, a): pass", "arguments", "kw_defaults")]: empty(*case)
        \\print("refused")
    , 0, "refused\n", "");
}

test "create: refuses a locale file whose offsets lie outside it" {
    const de = localeFile("de");
    const damaged = try gpa.dupe(u8, de);
    defer gpa.free(damaged);
    const len: u32 = @intCast(de.len);
    // The string ends, the string pool and the directory, each past the end or in the header.
    const Field = struct { at: u32, value: u32 };
    for ([_]Field{
        .{ .at = 76, .value = len + 1 },              .{ .at = 80, .value = len + 1 },
        .{ .at = 80, .value = std.math.maxInt(u32) }, .{ .at = 80, .value = len },
        .{ .at = 88, .value = len + 1 },              .{ .at = 88, .value = 0 },
    }) |field| {
        @memcpy(damaged, de);
        std.mem.writeInt(u32, damaged[field.at..][0..4], field.value, .little);
        const locales: []const Runtime.Locale = &.{.{ .tag = "de", .bytes = damaged }};
        try expectError(error.InvalidLocale, Runtime.create(gpa, io, .{ .tools = &.{localeTool(locales)} }));
    }
}

test "sh: wait, xargs, fd, bind and diff take an empty word" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // bash 5.2.37, GNU findutils 4.10 and the matcher of ripgrep printed this.
    try expectScript(box.sh,
        \\exec 2>&1
        \\sleep 0 & wait -p '' $!; echo $?; wait -p 'a b'; echo $?; wait; echo $?
        \\echo a | xargs -I '' echo b; echo $?; echo a | xargs -I '' echo ''; echo a | xargs -I ''
        \\mkdir d; > d/f; fd -E ''; echo $?; fd -E x; bind -p '' 2> /dev/null
        \\diff '' ''; echo $?; diff -N '' ''; echo $?; diff -N '' nofile; echo $?
    , 0,
        \\sh: line 2: wait: `': not a valid identifier
        \\1
        \\sh: line 2: wait: `a b': not a valid identifier
        \\1
        \\0
        \\xargs: command too long
        \\1
        \\a
        \\
        \\0
        \\d/
        \\d/f
        \\#  (not bound)
        \\diff: : No such file or directory
        \\2
        \\diff: : No such file or directory
        \\2
        \\diff: : No such file or directory
        \\2
        \\
    , "");
}

test "sh: mv and cut refuse the options they lack" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // GNU coreutils 9.7 refuses each, and its cut names the letter.
    try expectScript(box.sh,
        \\exec 2>&1; > a; > b
        \\mv -l a b; echo $?; cut -O x a; echo $?; cut -C -b 1 a; echo $?; ls
    , 0,
        \\mv: invalid option -- 'l'
        \\Try 'mv --help' for more information.
        \\1
        \\cut: invalid option
        \\Try 'cut --help' for more information.
        \\1
        \\cut: invalid option
        \\Try 'cut --help' for more information.
        \\1
        \\a
        \\b
        \\
    , "");
}

test "sh: printf, awk and seq print each digit of a float" {
    var box = try Runtime.create(gpa, io, .{ .tools = &.{ sdk.fs(.{}), sdk.sh() } });
    defer box.deinit();
    // bash 5.2.37, gawk 5.2.1 and GNU coreutils 9.7 printed this, but for the line with a
    // precision of 4,000,000,000, which bash refuses.
    try expectScript(box.sh,
        \\printf %.350f 1 | wc -c; printf %.400f 0.5 | tail -c 5; echo; printf %.100f 1e300 | wc -c
        \\printf %.350e 1.5 | tail -c 6; echo; printf '%#.400g' 1.5 | wc -c; printf '%.400g\n' 1.5
        \\awk 'BEGIN { printf "%.400f", 0.5 }' | wc -c; seq -f %.400f 1 | wc -c; \
        \\  seq -f %.350e 1 | wc -c
        \\printf '%.1e %.4000000000g\n' 1.5e-323 1
        \\printf '%.16e %.1e %.0e\n' 1.7976931348623157e308 9.99e-308 0
    , 0, "352\n00000\n402\n00e+00\n401\n1.5\n402\n403\n357\n1.5e-323 1\n" ++
        "1.7976931348623157e+308 1.0e-307 0e+00\n", "");
}

// Refuse every new allocation after seeding. A crossing range must go straight into
// the caller's buffer. A failed large splice must leave the observation usable.
test "files: windows, appends and small edits allocate nothing after seeding" {
    var allocator = std.testing.FailingAllocator.init(gpa, .{});
    var box = try Runtime.createLite(allocator.allocator(), io, .{
        .tools = &.{sdk.fs(.{})},
    });
    defer box.deinit();
    var data: [8195]u8 = @splat('x');
    @memcpy(data[4094..4098], "1234");
    @memcpy(data[8192..], "\nA\n");
    try expect(try box.fs.writeFile(.{
        .mode = .create,
        .path = "a",
        .data = &data,
    }) == .committed);
    @memcpy(data[8190..], "\n\xf0\x9f\x90\x88");
    try expect(try box.fs.writeFile(.{
        .mode = .create,
        .path = "b",
        .data = data[0..8193],
    }) == .committed);
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    var buf: [4]u8 = undefined;
    const tail: Runtime.Files.Lines = .{ .path = "b", .start_line = 2, .buffer = &buf };
    try expectError(error.InvalidText, box.fs.readText(tail));
    for (data[8193..]) |byte| {
        try expect(try box.fs.appendFile(.{ .path = "b", .data = &.{byte} }) == .committed);
    }
    try expectEqualStrings(data[8191..], (try box.fs.readText(tail)).text);
    const range: Runtime.Files.Read = .{ .path = "a", .offset = 4094, .buffer = &buf };
    try expectEqualStrings("1234", try box.fs.readFile(range));
    try expectError(error.Limit, box.fs.readText(.{ .path = "a", .buffer = &buf }));
    const line = try box.fs.readText(.{ .path = "a", .start_line = 2, .buffer = &buf });
    try expectEqualStrings("A\n", line.text);
    try expect(!allocator.has_induced_failure);
    var edit: Runtime.Files.Edit = .{ .file = line.file, .old_text = "A", .new_text = &data };
    try expectError(error.OutOfMemory, box.fs.edit(edit));
    try expect(allocator.has_induced_failure);
    edit.new_text = "B";
    try expect(try box.fs.edit(edit) == .committed);
    try expect(try box.fs.appendFile(.{ .path = "a", .data = "C" }) == .committed);
    try expectEqualStrings("B\nC", try box.fs.readFile(.{ .path = "a", .offset = 8193, .buffer = &buf }));
    try expectEqualStrings("1234", try box.fs.readFile(range));

    // Three private pages already fit this replacement. Its last scalar spans two pages.
    try expect(try box.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = &data,
    }) == .committed);
    const last = try box.fs.readText(.{ .path = "a", .start_line = 2, .buffer = &buf });
    try expectEqualStrings("🐈", last.text);
    try expect(last.file.start_byte == 8191);
    try expect(try box.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = "X\n",
    }) == .committed);
    try expectEqualStrings("X\n", (try box.fs.readText(.{ .path = "a", .buffer = &buf })).text);
    try expectEqualStrings(data[8191..], (try box.fs.readText(tail)).text);
}

// Exhaust a slab mid-growth, then reuse the original version without another allocation.
test "files: a replacement that fails leaves the original version for the next one" {
    const boundary = 2 << 20;
    const size = boundary + 3;
    const input = try gpa.alloc(u8, size + (192 << 10));
    defer gpa.free(input);
    const buf = try gpa.alloc(u8, size);
    defer gpa.free(buf);
    @memset(input, 'x');
    @memcpy(input[boundary - 2 .. size], "\n🐈");
    var allocator = std.testing.FailingAllocator.init(gpa, .{});
    var box = try Runtime.createLite(allocator.allocator(), io, .{
        .tools = &.{sdk.fs(.{})},
        .files = &.{.{ .path = "/work/a", .data = input[0..size] }},
    });
    defer box.deinit();
    const original = try box.fs.readText(.{ .path = "a", .buffer = buf });
    try expect(std.mem.eql(u8, original.text, input[0..size]));
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    input[0] = 'y';
    try expectError(error.OutOfMemory, box.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = input,
    }));
    try expectEqualStrings("x", try box.fs.readFile(.{ .path = "a", .buffer = buf[0..1] }));
    input[63] = 0xff;
    const change: Runtime.Files.WriteText = .{
        .target = .{ .file = original.file },
        .text = input[0..size],
    };
    try expectError(error.InvalidText, box.fs.writeText(change));
    @memcpy(input[63..66], "文");
    try expect(try box.fs.writeText(change) == .committed);
    try expectEqualStrings(input[0..size], try box.fs.readFile(.{ .path = "a", .buffer = buf }));
    const last = try box.fs.readText(.{ .path = "a", .start_line = 2, .buffer = buf[0..4] });
    try expectEqualStrings("🐈", last.text);
    try expect(last.file.start_byte == boundary - 1);
}
