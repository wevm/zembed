//! Records the realm image of the zembed engine (`src`): builds a realm with
//! `js.init`, which runs `builtins.js`, and writes it with `js.writeImage`, so a cell restores
//! the realm instead of building it (`js.restore`). It writes the image twice: compressed to
//! OUT, for the wasm cell, and stored to STORED, for native cells.
//!
//! The cell reserves source 1 for the prelude. Both images keep its compiled function
//! in `Realm.host` and retain the source for stack traces and Function.toString.
//!
//! ENGINE receives the realm's digest before any library script runs, as a little-endian
//! u64. The cell folds it into the checkpoint fingerprint (specs/core/010-versioning).
//!
//! jsimage OUT STORED PRELUDE COMPRESSED_SOURCE ENGINE [DEFERRED [CONTRACT SCRIPT...]]
const std = @import("std");
const js = @import("js");
const assert = std.debug.assert;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 6) {
        std.debug.print("usage: jsimage OUT STORED PRELUDE COMPRESSED_SOURCE ENGINE [DEFERRED [CONTRACT SCRIPT...]]\n", .{});
        std.process.exit(2);
    }
    const memory = try gpa.alignedAlloc(u8, .@"16", 64 << 20);
    defer gpa.free(memory);
    // Locale and calendar tables compile into one initializer with thousands of slots.
    const stack = try gpa.alloc(js.heap.Value, 1 << 16);
    defer gpa.free(stack);
    const frames = try gpa.alloc(js.vm.Frame, 256);
    defer gpa.free(frames);
    const handlers = try gpa.alloc(js.vm.Handler, 256);
    defer gpa.free(handlers);
    const marks = try gpa.alloc(u32, 1 << 16);
    defer gpa.free(marks);
    const regexp = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(regexp);
    const engine = try gpa.create(js.vm.Vm);
    defer gpa.destroy(engine);
    const buffers: js.Buffers = .{
        .memory = memory,
        .stack = stack,
        .frames = frames,
        .handlers = handlers,
        .marks = marks,
        .regexp = regexp,
    };
    try js.init(engine, gpa, buffers);
    const file = try std.Io.Dir.cwd().readFileAlloc(io, args[3], gpa, .unlimited);
    defer gpa.free(file);
    // The cell compiles and stores the compact form, which `cell.zig` sizes the same way.
    const compact = try gpa.alloc(u8, file.len);
    defer gpa.free(compact);
    const script = compact[0..js.compactSource(compact, file)];
    // Save the factory itself. The cell passes its capabilities as arguments, never globals.
    if (js.evaluate(engine, gpa, script, .script, 1) != .value) return error.ScriptFailed;
    const boot = try engine.key("__zc_boot");
    const factory = try js.vm.getProp(engine, .object(engine.realm.global), boot);
    if (!js.vm.isCallable(engine, factory)) return error.ScriptFailed;
    engine.realm.host = factory.payload();
    js.vm.deleteOwn(engine, engine.realm.global, boot);
    // Every library's image grows from this realm, so its digest holds for each selection.
    const realm_sum = std.hash.Wyhash.hash(js.layout, memory[0..engine.heap.top]);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[5], .data = std.mem.asBytes(&std.mem.nativeToLittle(u64, realm_sum)) });
    var deferred = std.Io.Writer.Allocating.init(gpa);
    defer deferred.deinit();
    if (args.len > 7) {
        try install(engine, io, gpa, args[7..], &deferred.writer);
        try js.setup.strip(engine);
    }
    if (args.len > 6) try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[6], .data = deferred.written() });
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    try js.lz.compressImage(gpa, script, &source.writer);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[4], .data = source.written() });
    // A collection before writing leaves out what building the realm left behind.
    js.gc.collect(engine);
    const scratch = try gpa.alloc(u8, engine.heap.top);
    defer gpa.free(scratch);
    // A builtin constant must not pull mutable identity into the shared prefix.
    if (js.gc.partitionImage(engine, scratch) != 0) return error.MutableBuiltinConstant;
    for ([_]bool{ false, true }, args[1..3]) |stored, path| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try js.writeImage(engine, gpa, &out.writer, stored);
        assert(out.written().len > 0);
        if (stored) {
            // Reuse the alignment gap for Function.toString and exception locations.
            if (script.len > js.stored_heap_offset - js.image_header) return error.PreludeTooLong;
            @memcpy(out.written()[js.image_header..][0..script.len], script);
        } else {
            // Keep the suffix table out of the public image writer's memory budget.
            try js.lz.decompress(out.written()[js.image_header..], scratch);
            out.writer.end = js.image_header;
            try js.realm.encode(init.arena.allocator(), scratch, &out.writer);
            // A cell may thaw a native snapshot on wasm. Both must hash the same realm.
            const decoded = try js.realm.decode(gpa, out.written()[js.image_header..], scratch);
            defer gpa.free(decoded);
            if (!std.mem.eql(u8, decoded, memory[0..engine.heap.top])) return error.RealmMismatch;
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
    }
}

fn install(engine: *js.vm.Vm, io: std.Io, gpa: std.mem.Allocator, inputs: []const [:0]const u8, deferred: *std.Io.Writer) !void {
    assert(inputs.len > 0);
    assert(engine.realm.host != 0);
    // A missing clock would silently bake the Unix epoch into every cell that uses the image.
    var probe: js.setup.Probe = .{};
    engine.journal = probe.sources();
    engine.fuel = js.setup.fuel;
    const sha = "__zembedSha256";
    const hash = try js.builtins.newNative(engine, js.builtins.nativeId("%ImageSha256%"));
    try js.vm.setOwn(engine, .object(engine.realm.global), try engine.key(sha), hash, js.vm.prop_hidden);
    const intl = "__zembedIntl";
    var has_intl = false;
    var identity = std.crypto.hash.sha2.Sha256.init(.{});
    identity.update(inputs[0]);
    identity.update(&.{0});
    var has_scripts = false;
    for (inputs[1..]) |path| {
        const script = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20));
        defer gpa.free(script);
        errdefer std.debug.print("image setup failed: {s}\n", .{path});
        if (!has_intl and std.mem.endsWith(u8, path, "lib/intl/native.js")) {
            // The native Intl surface keeps this native and formats through it.
            engine.image_call = &imageCall;
            const formatter = try js.builtins.newNative(engine, js.builtins.nativeId("%Intl%"));
            try js.vm.setOwn(engine, .object(engine.realm.global), try engine.key(intl), formatter, js.vm.prop_hidden);
            has_intl = true;
        }
        identity.update(&std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(script.len))));
        identity.update(script);
        if (std.mem.startsWith(u8, script, "// Deferred initializer.\n")) {
            // Validate the script now, but keep its code and constants out of the template.
            if (js.compile(engine, gpa, script, .script, js.setup.source_id) != .value) return error.InvalidScript;
            js.gc.collect(engine);
            if (!has_scripts) {
                const load = try js.builtins.newNative(engine, js.builtins.nativeId("%ImageScript%"));
                try js.vm.setOwn(engine, .object(engine.realm.global), try engine.key("__zembedScript"), load, js.vm.prop_hidden);
                has_scripts = true;
            }
            var packed_script = std.Io.Writer.Allocating.init(gpa);
            defer packed_script.deinit();
            try js.lzma.compress(gpa, script, &packed_script.writer);
            try deferred.writeInt(u32, @intCast(script.len), .little);
            try deferred.writeInt(u32, @intCast(packed_script.written().len), .little);
            try deferred.writeAll(packed_script.written());
            continue;
        }
        var message: [2048]u8 = undefined;
        var writer = std.Io.Writer.fixed(&message);
        js.setup.run(engine, gpa, script, &probe, &writer, .build) catch |err| {
            if (writer.buffered().len != 0) std.debug.print("image exception: {s}\n", .{writer.buffered()});
            return err;
        };
    }
    if (engine.realm.initializers != 0) {
        const index = try js.vm.getProp(engine, .object(engine.realm.js), try engine.key("indexIntl"));
        if (js.call(engine, index, .undefined, &.{}) != .value) return error.ScriptFailed;
    }
    // Evaluation can move both the global and its keys during collection.
    const global = js.heap.Value.object(engine.realm.global);
    if (has_scripts) js.vm.deleteOwn(engine, global.payload(), try engine.key("__zembedScript"));
    js.vm.deleteOwn(engine, global.payload(), try engine.key(sha));
    if (has_intl) js.vm.deleteOwn(engine, global.payload(), try engine.key(intl));
    const loader = try engine.key("__zembedImport");
    if (js.vm.findOwn(engine, global.payload(), loader) != null) {
        const callback = try js.vm.getProp(engine, global, loader);
        if (!js.vm.isCallable(engine, callback)) return error.InvalidImportHook;
        engine.realm.modules = callback.payload();
        js.vm.deleteOwn(engine, global.payload(), loader);
    }
    // The existing snapshot base hash covers the private prelude closure. Bind even
    // bytecode-equivalent scripts and host contract changes without storing their source.
    const stamp = std.fmt.bytesToHex(identity.finalResult(), .lower);
    const host = js.heap.Value.object(engine.realm.host);
    const key = try engine.key("imageContract");
    const value = js.heap.Value.string(try engine.heap.utf8(&stamp));
    try js.vm.setOwn(engine, host, key, value, js.vm.prop_hidden);
}

/// The image builder's `Vm.image_call`: the Intl formatter, which `native.js` keeps, and no
/// deferred scripts.
fn imageCall(vm: *js.vm.Vm, which: js.vm.ImageCall, args: []const js.heap.Value) js.vm.Error!js.heap.Value {
    assert(args.len <= std.math.maxInt(u32));
    return switch (which) {
        .script => vm.throwType("no deferred scripts", .{}),
        .intl => js.builtins.intlBridge(formatAll)(vm, args),
    };
}

/// The formatter over every locale the native build embeds. The builder binds no sandbox's set.
fn formatAll(locales: ?*const anyopaque, args: []const []const u8, out: []u8) ?u32 {
    assert(locales == null);
    assert(out.len > 1);
    return @import("intl").call(args, out);
}
