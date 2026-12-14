//! SH-018 reads archive bytes and writes only stdout. Compare nano 3bd6e6f9
//! crates/patches/psh/crates/psh-utils/src/{tar,zip}.rs for option and listing behavior.
const std = @import("std");
const c = @import("context.zig");
const zip = std.zip;
const Reader = std.Io.Reader;
const Bytes = []const u8;
const assert = std.debug.assert;
const max_bytes = 16 << 20;
const max_entries = 4096;
const max_args = 64;

pub const names = [_]Bytes{ "tar", "unzip", "zip" };

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

const Options = struct {
    archive: Bytes = "-",
    members: c.Args = &.{},
    list: bool = false,
    details: bool = false,
    gzip: bool = false,
    found: [max_args]bool = @splat(false),

    fn matches(self: *Options, name: Bytes) bool {
        assert(self.members.len <= max_args);
        var selected = self.members.len == 0;
        for (self.members, 0..) |arg, i| {
            if (!eq(arg, name)) continue;
            self.found[i] = true;
            selected = true;
        }
        return selected;
    }
};

fn parse(name: Bytes, args: c.Args) ?Options {
    if (args.len == 0 or args.len > max_args) return null;
    for (args) |arg| {
        if (arg.len == 0 or arg.len > 1024 or std.mem.findScalar(u8, arg, 0) != null) return null;
    }
    var opt = Options{};
    var i: u32 = 0;
    if (eq(name, "tar")) {
        var extract = false;
        var stdout = false;
        var file = false;
        while (i < args.len) {
            const arg = args[i];
            if (i != 0 and arg[0] != '-') break;
            const flags = arg[@intFromBool(arg[0] == '-')..];
            if (flags.len == 0) return null;
            i += 1;
            for (flags, 0..) |flag, j| switch (flag) {
                't' => if (opt.list) return null else {
                    opt.list = true;
                },
                'x' => if (extract) return null else {
                    extract = true;
                },
                'O' => stdout = true,
                'z' => opt.gzip = true,
                'f' => {
                    if (file or i == args.len) return null;
                    if (arg[0] == '-' and j + 1 != flags.len) return null;
                    file = true;
                    opt.archive = args[i];
                    i += 1;
                },
                else => return null,
            };
        }
        if (opt.list == extract or extract != stdout) return null;
    } else if (eq(name, "unzip")) {
        if (args.len < 2) return null;
        opt.details = eq(args[0], "-l");
        opt.list = opt.details or eq(args[0], "-Z1");
        if (!opt.list and !eq(args[0], "-p")) return null;
        opt.archive = args[1];
        i = 2;
    } else if (eq(name, "zip")) {
        while (i < args.len and !eq(args[i], "-")) : (i += 1) {
            if (args[i][0] != '-') return null;
            for (args[i][1..]) |flag| if (flag != 'q' and flag != '0') return null;
        }
        if (i + 1 >= args.len or !eq(args[i], "-")) return null;
        i += 1;
    } else return null;
    if (opt.archive.len > 1 and opt.archive[0] == '-') return null;
    opt.members = args[i..];
    for (opt.members) |arg| {
        if (arg[0] == '-' or std.mem.findAny(u8, arg, "*?[") != null) return null;
    }
    return opt;
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    return parse(name, args) != null;
}

/// A job reads one key borrowed from argv or stdin. Member selectors grant no reads.
pub fn jobInput(name: Bytes, args: c.Args) ?Bytes {
    for (names) |key| {
        if (eq(name, key)) break;
    } else return null;
    const opt = parse(name, args) orelse return null;
    if (!eq(name, "zip")) return opt.archive;
    if (opt.members.len != 1) return null;
    const key = opt.members[0];
    // Never publish an absolute or parent-relative member name to an extractor.
    var parts = std.mem.splitScalar(u8, key, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eq(part, "..") or eq(part, ".")) return null;
    }
    if (std.mem.findAny(u8, key, "\\:") != null) return null;
    return key;
}

fn lookup(ctx: c.Context, key: Bytes) c.Error!Bytes {
    assert(ctx.files.len <= max_entries);
    assert(key.len <= 1024);
    for (ctx.files) |entry| if (eq(key, entry.name)) return entry.value;
    return error.Denied;
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    var opt = parse(name, ctx.args) orelse return error.Unsupported;
    if (ctx.files.len > max_entries) return error.Limit;
    if (eq(name, "zip")) return create(ctx, opt.members);
    const data = if (eq(opt.archive, "-")) ctx.stdin else try lookup(ctx, opt.archive);
    if (data.len > max_bytes) return error.Limit;
    const tar = eq(name, "tar");
    if (tar) {
        if (opt.gzip or std.mem.startsWith(u8, data, "\x1f\x8b")) {
            if (data.len < 18) return error.Unsupported;
            const size = std.mem.readInt(u32, data[data.len - 4 ..][0..4], .little);
            if (size > max_bytes) return error.Limit;
            const buf = try ctx.allocator.alloc(u8, size);
            defer ctx.allocator.free(buf);
            try inflate(ctx, .{ .data = data, .dest = buf, .gzip = true });
            try readTar(ctx, &opt, buf);
        } else try readTar(ctx, &opt, data);
    } else try readZip(ctx, &opt, data);
    for (opt.found[0..opt.members.len]) |found| {
        if (!found) return if (tar) 2 else 11;
    }
    return 0;
}

const Inflate = struct { data: Bytes, dest: []u8, gzip: bool = false };

fn inflate(ctx: c.Context, input: Inflate) c.Error!void {
    assert(input.data.len <= max_bytes);
    assert(input.dest.len <= max_bytes);
    const flate = std.compress.flate;
    const window = try ctx.allocator.alloc(u8, flate.max_window_len);
    defer ctx.allocator.free(window);
    var src = Reader.fixed(input.data);
    var stream = flate.Decompress.init(&src, if (input.gzip) .gzip else .raw, window);
    var out = std.Io.Writer.fixed(input.dest);
    const size = stream.reader.streamRemaining(&out) catch return error.Unsupported;
    if (size != input.dest.len or src.bufferedLen() != 0) return error.Unsupported;
    if (input.gzip) {
        const footer = stream.container_metadata.gzip;
        if (footer.count != size or footer.crc != std.hash.Crc32.hash(input.dest))
            return error.Unsupported;
    }
}

fn octal(field: Bytes) c.Error!u32 {
    const digits = std.mem.trim(u8, field, " \x00");
    for (digits) |ch| if (ch < '0' or ch > '7') return error.Unsupported;
    return std.fmt.parseInt(u32, digits, 8) catch error.Unsupported;
}

fn readTar(ctx: c.Context, opt: *Options, data: Bytes) c.Error!void {
    assert(data.len <= max_bytes);
    var rest = data;
    var count: u32 = 0;
    while (rest.len >= 512) {
        const h = rest[0..512];
        if (std.mem.allEqual(u8, h, 0)) {
            if (rest.len < 1024 or !std.mem.allEqual(u8, rest, 0)) return error.Unsupported;
            return;
        }
        count += 1;
        if (count > max_entries) return error.Limit;
        var sum: u32 = 8 * ' ';
        for (h[0..148]) |byte| sum += byte;
        for (h[156..]) |byte| sum += byte;
        if (sum != try octal(h[148..156])) return error.Unsupported;
        const size = try octal(h[124..136]);
        rest = rest[512..];
        if (size > rest.len) return error.Unsupported;
        const padded = (size + 511) & ~@as(u32, 511);
        if (padded > rest.len) return error.Unsupported;
        assert(size <= padded);
        const regular = h[156] == 0 or h[156] == '0';
        if (!regular and (size != 0 or std.mem.findScalar(u8, "125", h[156]) == null))
            return error.Unsupported;
        var name: Bytes = std.mem.sliceTo(h[0..100], 0);
        if (name.len == 0) return error.Unsupported;
        var buf: [256]u8 = undefined;
        const prefix = std.mem.sliceTo(h[345..500], 0);
        if (eq(h[257..263], "ustar\x00") and prefix.len != 0)
            name = std.fmt.bufPrint(&buf, "{s}/{s}", .{ prefix, name }) catch unreachable;
        if (opt.matches(name)) {
            if (opt.list) try ctx.out.print("{s}\n", .{name}) else if (regular)
                try ctx.out.writeAll(rest[0..size]);
        }
        rest = rest[padded..];
    }
    return error.Unsupported;
}

fn take(reader: *Reader, size: u32) c.Error!Bytes {
    if (size > reader.bufferedLen()) return error.Unsupported;
    return reader.take(size) catch unreachable;
}

fn readZip(ctx: c.Context, opt: *Options, data: Bytes) c.Error!void {
    assert(data.len <= max_bytes);
    const end = std.mem.findLast(u8, data, &zip.end_record_sig) orelse return error.Unsupported;
    var tail = Reader.fixed(data[end..]);
    if (tail.bufferedLen() < @sizeOf(zip.EndRecord)) return error.Unsupported;
    const e = tail.takeStruct(zip.EndRecord, .little) catch return error.Unsupported;
    if (e.disk_number != 0 or e.central_directory_disk_number != 0 or
        e.record_count_disk != e.record_count_total or e.need_zip64() or
        tail.bufferedLen() != e.comment_len or e.central_directory_offset > end or
        end - e.central_directory_offset != e.central_directory_size) return error.Unsupported;
    if (e.record_count_total > max_entries) return error.Limit;
    if (opt.details) try ctx.out.print("Archive:  {s}\n" ++
        "  Length      Date    Time    Name\n---------  ---------- -----   ----\n", .{opt.archive});
    var dir = Reader.fixed(data[e.central_directory_offset..end]);
    var count: u32 = 0;
    var total: u64 = 0;
    var compressed: u32 = 0;
    for (0..e.record_count_total) |_| {
        if (dir.bufferedLen() < @sizeOf(zip.CentralDirectoryFileHeader)) return error.Unsupported;
        const h = dir.takeStruct(zip.CentralDirectoryFileHeader, .little) catch
            return error.Unsupported;
        if (!eq(&h.signature, &zip.central_file_header_sig) or h.disk_number != 0 or
            @as(u16, @bitCast(h.flags)) & ~@as(u16, 0x80e) != 0 or
            (h.compression_method != .store and h.compression_method != .deflate) or
            h.filename_len == 0 or h.uncompressed_size == 0xffffffff) return error.Unsupported;
        const name = try take(&dir, h.filename_len);
        if (std.mem.findScalar(u8, name, 0) != null) return error.Unsupported;
        _ = try take(&dir, @as(u32, h.extra_len) + h.comment_len);
        if (!opt.matches(name)) continue;
        count += 1;
        total += h.uncompressed_size;
        if (opt.details) {
            const date = h.last_modification_date;
            const time = h.last_modification_time;
            try ctx.out.print("{d:9}  {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}   ", .{
                h.uncompressed_size, 1980 + (date >> 9), date >> 5 & 15, date & 31,
                time >> 11,          time >> 5 & 63,
            });
        }
        if (opt.list) {
            try ctx.out.print("{s}\n", .{name});
        } else {
            // Multiple records can point at one compressed stream. Charge every use.
            if (total > max_bytes or h.compressed_size > max_bytes - compressed) return error.Limit;
            compressed += h.compressed_size;
            try emit(ctx, .{ .h = h, .name = name, .data = data[0..e.central_directory_offset] });
        }
    }
    assert(count <= e.record_count_total);
    if (dir.bufferedLen() != 0) return error.Unsupported;
    if (opt.details) try ctx.out.print("---------                     -------\n" ++
        "{d:9}                     {d} file{s}\n", .{ total, count, if (count == 1) "" else "s" });
}

const Member = struct { h: zip.CentralDirectoryFileHeader, name: Bytes, data: Bytes };

fn emit(ctx: c.Context, member: Member) c.Error!void {
    const h = member.h;
    assert(h.uncompressed_size <= max_bytes);
    assert(h.compressed_size <= max_bytes);
    if (h.local_file_header_offset > member.data.len) return error.Unsupported;
    var reader = Reader.fixed(member.data[h.local_file_header_offset..]);
    if (reader.bufferedLen() < @sizeOf(zip.LocalFileHeader)) return error.Unsupported;
    const local = reader.takeStruct(zip.LocalFileHeader, .little) catch return error.Unsupported;
    if (!eq(&local.signature, &zip.local_file_header_sig) or local.flags != h.flags or
        local.compression_method != h.compression_method) return error.Unsupported;
    const name = try take(&reader, local.filename_len);
    if (!eq(name, member.name)) return error.Unsupported;
    _ = try take(&reader, local.extra_len);
    const body = try take(&reader, h.compressed_size);
    if (h.uncompressed_size > ctx.out.unusedCapacitySlice().len) return error.Limit;
    const dest = try ctx.out.writableSlice(h.uncompressed_size);
    if (h.compression_method == .store) {
        if (body.len != dest.len) return error.Unsupported;
        @memcpy(dest, body);
    } else try inflate(ctx, .{ .data = body, .dest = dest });
    if (std.hash.Crc32.hash(dest) != h.crc32) return error.Unsupported;
}

fn create(ctx: c.Context, members: c.Args) c.Error!u8 {
    assert(members.len > 0);
    assert(members.len <= max_args);
    var headers: [max_args]zip.CentralDirectoryFileHeader = undefined;
    const start = ctx.out.end;
    var total: u32 = 0;
    for (members, 0..) |name, i| {
        const body = try lookup(ctx, name);
        if (body.len > max_bytes - total) return error.Limit;
        total += @intCast(body.len);
        var h = std.mem.zeroes(zip.CentralDirectoryFileHeader);
        h.signature = zip.central_file_header_sig;
        h.version_made_by = 20;
        h.version_needed_to_extract = 10;
        h.last_modification_date = 33;
        h.crc32 = std.hash.Crc32.hash(body);
        h.compressed_size = @intCast(body.len);
        h.uncompressed_size = h.compressed_size;
        h.filename_len = @intCast(name.len);
        h.local_file_header_offset = @intCast(ctx.out.end - start);
        headers[i] = h;
        try ctx.out.writeStruct(zip.LocalFileHeader{
            .signature = zip.local_file_header_sig,
            .version_needed_to_extract = h.version_needed_to_extract,
            .flags = h.flags,
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = h.last_modification_date,
            .crc32 = h.crc32,
            .compressed_size = h.compressed_size,
            .uncompressed_size = h.uncompressed_size,
            .filename_len = h.filename_len,
            .extra_len = 0,
        }, .little);
        try ctx.out.writeAll(name);
        try ctx.out.writeAll(body);
    }
    const offset = ctx.out.end;
    for (members, headers[0..members.len]) |name, header| {
        try ctx.out.writeStruct(header, .little);
        try ctx.out.writeAll(name);
    }
    try ctx.out.writeStruct(zip.EndRecord{
        .signature = zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(members.len),
        .record_count_total = @intCast(members.len),
        .central_directory_size = @intCast(ctx.out.end - offset),
        .central_directory_offset = @intCast(offset - start),
        .comment_len = 0,
    }, .little);
    return 0;
}
