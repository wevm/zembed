//! Translate prelude.js actions and the synchronous src/lib/fs.js workspace protocol.
//! Both use the same scoped Files handle. Only the workspace exchanges base64 payloads.
const std = @import("std");
const volume = @import("files");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const json = std.json;
const send = json.Stringify.value;
const parse = json.parseFromSliceLeaky;

pub fn Guest(comptime Files: type) type {
    return struct {
        const Self = @This();
        files: Files,
        scratch: Allocator,
        size: u32,
        /// A host call reads each commit's path and version, and a write's commit. Guests read
        /// only the status, as the declarations state.
        host: bool = false,
        /// A binary host call carries a write's bytes in `payload` and replies to a byte read
        /// with the raw bytes, so no byte crosses the core as JSON.
        binary: bool = false,
        payload: Bytes = "",

        pub const Action = enum {
            access,
            appendFile,
            apply,
            changes,
            chmod,
            chown,
            copyFile,
            cp,
            edit,
            glob,
            link,
            lstat,
            lutimes,
            mkdir,
            mkdtemp,
            prepare,
            readdir,
            readFile,
            readlink,
            readText,
            realpath,
            rename,
            rm,
            rmdir,
            stat,
            symlink,
            truncate,
            unlink,
            utimes,
            writeFile,
            writeText,
        };

        const Observation = struct {
            path: Bytes,
            version: Bytes,
            startByte: u32,
            endByte: u32,
            whole: bool,

            fn decode(self: Observation) Files.File {
                var version: Files.Version = .{ .machine = @splat(0), .revision = 0 };
                if (self.version.len > 33 and self.version[32] == ':') {
                    if (std.fmt.hexToBytes(&version.machine, self.version[0..32])) |_| {
                        const number = self.version[33..];
                        version.revision = std.fmt.parseUnsigned(u32, number, 10) catch 0;
                        var buf: [43]u8 = undefined;
                        const token = std.fmt.bufPrint(&buf, "{x}:{d}", .{
                            &version.machine, version.revision,
                        }) catch unreachable;
                        if (!std.mem.eql(u8, self.version, token)) version.revision = 0;
                    } else |_| {}
                }
                return .{
                    .path = self.path,
                    .version = version,
                    .start_byte = self.startByte,
                    .end_byte = self.endByte,
                    .whole = self.whole,
                };
            }
        };

        /// A time in seconds as milliseconds. A host's time must be finite and within the
        /// volume's nanoseconds, which end in the year 2262. A host's JSON writes a time that
        /// is not finite as null. A guest's time saturates, as before.
        fn millis(self: Self, seconds: ?f64) error{ InvalidRange, UnexpectedToken }!f64 {
            const max_ms = 9.2e12;
            const value = seconds orelse
                return if (self.host) error.InvalidRange else error.UnexpectedToken;
            const ms = value * 1000;
            if (self.host and !(@abs(ms) <= max_ms)) return error.InvalidRange;
            assert(!self.host or std.math.isFinite(ms));
            return ms;
        }

        fn encode(self: Self, version: Files.Version) !Bytes {
            return self.scratch.print("{x}:{d}", .{ &version.machine, version.revision });
        }

        fn commit(self: Self, result: Files.Commit, out: *Writer) !void {
            if (self.host and result == .committed) return send(.{
                .paths = result.committed.paths,
                .status = "committed",
                .version = try self.encode(result.committed.version),
            }, .{}, out);
            try send(.{
                .status = if (result == .no_match) "no-match" else @tagName(result),
            }, .{}, out);
        }

        fn text(self: Self, action: Action, input: Bytes, out: *Writer) !void {
            const Read = struct {
                path: Bytes,
                startLine: u32 = 1,
                lineCount: u32 = std.math.maxInt(u32),
            };
            const Write = struct { path: ?Bytes = null, file: ?Observation = null, text: Bytes };
            const Edit = struct {
                file: Observation,
                newText: Bytes,
                oldText: Bytes,
                replaceAll: bool = false,
                request: ?volume.storage.Request = null,
            };
            const gpa = self.scratch;
            switch (action) {
                .readText => {
                    const r = try parse(Read, gpa, input, .{});
                    const window = try self.files.readText(.{
                        .path = r.path,
                        .start_line = r.startLine,
                        .line_count = r.lineCount,
                        .buffer = try self.reply(self.size),
                    });
                    const file = window.file;
                    return send(.{
                        .file = Observation{
                            .path = file.path,
                            .version = try self.encode(file.version),
                            .startByte = file.start_byte,
                            .endByte = file.end_byte,
                            .whole = file.whole,
                        },
                        .lineCount = window.line_count,
                        .startLine = window.start_line,
                        .text = window.text,
                        .truncated = window.truncated,
                    }, .{}, out);
                },
                .writeText => {
                    const r = try parse(Write, gpa, input, .{});
                    if ((r.path == null) == (r.file == null)) return error.InvalidJson;
                    return self.commit(try self.files.writeText(.{
                        .target = if (r.file) |f|
                            .{ .file = f.decode() }
                        else
                            .{ .path = r.path.? },
                        .text = r.text,
                    }), out);
                },
                .edit => {
                    const r = try parse(Edit, gpa, input, .{});
                    return self.commit(try self.files.edit(.{
                        .file = r.file.decode(),
                        .old_text = r.oldText,
                        .new_text = r.newText,
                        .replace_all = r.replaceAll,
                        .request = r.request,
                    }), out);
                },
                else => unreachable,
            }
        }

        pub fn dispatch(self: Self, action: Action, input: Bytes, out: *Writer) !void {
            const gpa = self.scratch;
            const files = self.files;
            const List = struct { path: Bytes, withFileTypes: bool = false };
            const Read = struct {
                path: Bytes,
                encoding: ?enum { utf8, @"utf-8", buffer } = null,
                range: ?Range = null,
            };
            const Copy = struct {
                path: Bytes,
                dest: Bytes,
                mode: u32 = 0,
                exclusive: bool = false,
            };
            switch (action) {
                .readText, .writeText, .edit => return self.text(action, input, out),
                .access => try files.access(try parse(Files.Path, gpa, input, .{})),
                .copyFile => {
                    const r = try parse(Copy, gpa, input, .{});
                    try files.copyFile(.{
                        .path = r.path,
                        .dest = r.dest,
                        .exclusive = r.exclusive or r.mode & 1 != 0,
                    });
                },
                .cp => try files.cp(try parse(Files.Copy, gpa, input, .{})),
                .mkdir => try files.mkdir(try parse(Files.Directory, gpa, input, .{})),
                .rename => try files.rename(try parse(Files.Rename, gpa, input, .{})),
                .rm => try files.rm(try parse(Files.Remove, gpa, input, .{})),
                .rmdir => try files.rmdir(try parse(Files.Directory, gpa, input, .{})),
                .truncate => try files.truncate(try parse(Files.Truncate, gpa, input, .{})),
                .unlink => try files.unlink(try parse(Files.Path, gpa, input, .{})),
                .stat, .lstat, .mkdtemp, .realpath, .readlink => {
                    const r = try parse(Files.Path, gpa, input, .{});
                    if (action == .stat) return stats(try files.stat(r), out);
                    if (action == .lstat) return stats(try files.lstat(r), out);
                    if (action == .mkdtemp) return send(try files.mkdtemp(r), .{}, out);
                    if (action == .readlink) {
                        const buffer = try gpa.alloc(u8, volume.max_path);
                        const target = try files.readlink(.{ .path = r.path, .buffer = buffer });
                        // The host reads the raw target, and a guest reads it as Node decodes it.
                        return send(if (self.host) target else try self.utf8(target), .{}, out);
                    }
                    return send(try files.realpath(r), .{}, out);
                },
                .chmod => try files.chmod(try parse(Files.Chmod, gpa, input, .{})),
                .chown => try files.chown(try parse(Files.Chown, gpa, input, .{})),
                .link => try files.link(try parse(Files.HardLink, gpa, input, .{})),
                .symlink => try files.symlink(try parse(Files.Symlink, gpa, input, .{})),
                .utimes, .lutimes => {
                    // Node's numeric times count seconds.
                    const Times = struct { path: Bytes, atime: ?f64, mtime: ?f64 };
                    const r = try parse(Times, gpa, input, .{});
                    const times: Files.Utimes = .{
                        .path = r.path,
                        .atime_ms = try self.millis(r.atime),
                        .mtime_ms = try self.millis(r.mtime),
                    };
                    if (action == .lutimes) try files.lutimes(times) else try files.utimes(times);
                },
                .glob, .readdir => {
                    const r = try parse(List, gpa, input, .{});
                    if (action == .glob) return self.list(r.path, .glob, out);
                    return self.list(r.path, if (r.withFileTypes) .typed else .names, out);
                },
                .readFile => {
                    try strict(gpa, input, &.{ "encoding", "range" }, false);
                    const r = try parse(Read, gpa, input, .{});
                    const data = try self.read(r.path, r.range);
                    if (self.binary) return out.writeAll(data);
                    if (r.encoding == null or r.encoding == .buffer)
                        return send(data, .{ .emit_strings_as_arrays = true }, out);
                    return send(try self.utf8(data), .{}, out);
                },
                .writeFile, .appendFile => return self.write(action, input, out),
                // Only the host prepares the mounts, after an open whose backends answer later.
                .prepare => if (self.host) try files.prepare() else return error.Unsupported,
                // Only the host reads and sets a mount's edits.
                .changes, .apply => {
                    if (!self.host) return error.Unsupported;
                    if (action == .apply) return self.apply(input, out) else {
                        const r = try parse(Files.Path, gpa, input, .{});
                        return changes(try files.changes(gpa, r.path), out);
                    }
                },
            }
            try out.writeAll("null");
        }

        // File bytes cross as base64, since a mount's edits can hold any bytes.
        fn changes(edits: Files.Changes, out: *Writer) !void {
            const encoder = std.base64.standard.Encoder;
            try out.writeAll("{\"files\":[");
            for (edits.files, 0..) |file, i| {
                if (i != 0) try out.writeByte(',');
                try out.writeAll("{\"path\":");
                try send(file.path, .{}, out);
                try out.writeAll(",\"data\":\"");
                try encoder.encodeWriter(out, file.data);
                try out.writeAll("\"}");
            }
            try out.writeAll("],\"directories\":");
            try send(edits.directories, .{}, out);
            try out.writeAll(",\"deleted\":");
            try send(edits.deleted, .{}, out);
            try out.writeAll(",\"links\":");
            try send(edits.links, .{}, out);
            // One list holds every changed mode: each file's that is not 0o644, merged in path
            // order with each directory's.
            try out.writeAll(",\"modes\":[");
            var dirs = edits.modes;
            var first = true;
            for (edits.files) |file| {
                if (file.mode == 0o644) continue;
                while (dirs.len != 0 and std.mem.lessThan(u8, dirs[0].path, file.path)) {
                    try sendMode(dirs[0], &first, out);
                    dirs = dirs[1..];
                }
                try sendMode(.{ .path = file.path, .mode = file.mode }, &first, out);
            }
            for (dirs) |entry| try sendMode(entry, &first, out);
            try out.writeAll("],\"moved\":");
            try send(edits.moved, .{}, out);
            if (edits.version) |version| {
                try out.writeAll(",\"version\":");
                try send(version, .{}, out);
            }
            try out.writeByte('}');
        }

        fn sendMode(entry: Files.Changes.Mode, first: *bool, out: *Writer) !void {
            if (!first.*) try out.writeByte(',');
            first.* = false;
            try send(entry, .{}, out);
        }

        // The Hand's edits and its base cross in the form `changes` writes.
        fn apply(self: Self, input: Bytes, out: *Writer) !void {
            const File = struct { path: Bytes, data: Bytes };
            const Record = struct {
                version: ?Bytes = null,
                files: []const File = &.{},
                directories: []const Bytes = &.{},
                deleted: []const Bytes = &.{},
                links: []const Files.Changes.Link = &.{},
                modes: []const Files.Changes.Mode = &.{},
                moved: []const Files.Changes.Move = &.{},
            };
            const Apply = struct { path: Bytes, changes: Record, base: Record };
            const r = try parse(Apply, self.scratch, input, .{});
            const changes_ = try self.record(r.changes);
            const base = try self.record(r.base);
            const applied = try self.files.apply(self.scratch, r.path, .{ .changes = changes_, .base = base });
            try out.print("{{\"status\":\"{t}\",\"paths\":", .{applied.status});
            try send(applied.paths, .{}, out);
            if (applied.version) |version| {
                try out.writeAll(",\"version\":");
                try send(version, .{}, out);
            }
            try out.writeByte('}');
        }

        fn record(self: Self, r: anytype) !Files.Changes {
            const decoder = std.base64.standard.Decoder;
            const files = try self.scratch.alloc(Files.Changes.File, r.files.len);
            for (r.files, files) |file, *entry| {
                const size = decoder.calcSizeForSlice(file.data) catch return error.Unsupported;
                const data = try self.scratch.alloc(u8, size);
                decoder.decode(data, file.data) catch return error.Unsupported;
                entry.* = .{ .path = file.path, .data = data };
            }
            // A mode at a written file's path is the file's, and the rest are directories'.
            const Order = struct {
                fn less(_: void, a: Files.Changes.File, b: Files.Changes.File) bool {
                    return std.mem.lessThan(u8, a.path, b.path);
                }
                fn order(key: Bytes, file: Files.Changes.File) std.math.Order {
                    return std.mem.order(u8, key, file.path);
                }
            };
            std.sort.heap(Files.Changes.File, files, {}, Order.less);
            var dirs: std.ArrayList(Files.Changes.Mode) = .empty;
            for (r.modes) |entry| {
                if (entry.mode > 0o7777) return error.Unsupported;
                if (std.sort.binarySearch(Files.Changes.File, files, entry.path, Order.order)) |i| {
                    files[i].mode = entry.mode;
                } else try dirs.append(self.scratch, entry);
            }
            return .{
                .version = r.version,
                .files = files,
                .directories = r.directories,
                .deleted = r.deleted,
                .links = r.links,
                .modes = dirs.items,
                .moved = r.moved,
            };
        }

        // Guests read Node's `Stats` names, which every host writes in this order.
        fn stats(stat: Files.Stat, out: *Writer) !void {
            try send(.{
                .atimeMs = stat.atime_ms,
                .birthtimeMs = stat.birthtime_ms,
                .ctimeMs = stat.ctime_ms,
                .gid = stat.gid,
                .mode = stat.mode,
                .mtimeMs = stat.mtime_ms,
                .nlink = stat.nlink,
                .size = stat.size,
                .type = @tagName(stat.type),
                .uid = stat.uid,
            }, .{}, out);
        }

        // The Node adapter keeps `Stats` beside each entry it reads.
        fn metadata(stat: Files.Stat, out: *Writer) !void {
            try out.print(
                ",\"mode\":{d},\"uid\":{d},\"gid\":{d},\"nlink\":{d}",
                .{ stat.mode, stat.uid, stat.gid, stat.nlink },
            );
            try out.writeAll(",\"atimeMs\":");
            try send(stat.atime_ms, .{}, out);
            try out.writeAll(",\"mtimeMs\":");
            try send(stat.mtime_ms, .{}, out);
            try out.writeAll(",\"ctimeMs\":");
            try send(stat.ctime_ms, .{}, out);
            try out.writeAll(",\"birthtimeMs\":");
            try send(stat.birthtime_ms, .{}, out);
        }

        fn write(self: Self, action: Action, input: Bytes, out: *Writer) !void {
            const Flag = enum { a, @"a+", ax, @"ax+", w, @"w+", wx, @"wx+" };
            const Write = struct {
                path: Bytes,
                data: Bytes,
                flag: ?Flag = null,
                mode: @FieldType(Files.Write, "mode") = .upsert,
            };
            // A binary call names no `data`, so a payload never mixes with JSON bytes.
            const Binary = struct {
                path: Bytes,
                flag: ?Flag = null,
                mode: @FieldType(Files.Write, "mode") = .upsert,
            };
            try strict(self.scratch, input, &.{ "flag", "mode" }, true);
            const r: Write = if (self.binary) binary: {
                const b = try parse(Binary, self.scratch, input, .{});
                break :binary .{ .path = b.path, .data = self.payload, .flag = b.flag, .mode = b.mode };
            } else try parse(Write, self.scratch, input, .{});
            assert(self.binary or self.payload.len == 0);
            const flag: Flag = r.flag orelse if (action == .appendFile) .a else .w;
            const result = switch (flag) {
                .a, .@"a+" => try self.files.appendFile(.{ .path = r.path, .data = r.data }),
                else => try self.files.writeFile(.{
                    .path = r.path,
                    .data = r.data,
                    .mode = if (flag == .w or flag == .@"w+") r.mode else .create,
                }),
            };
            if (self.host) return self.commit(result, out);
            if (result == .conflict) return error.Exists;
            try out.writeAll("null");
        }

        // The JSON parser reads an integer as an enum's index and `null` as an absent field.
        // Guests name each option as Node does, so a listed key holds a string or an object,
        // and holds `null` only where `nullable` allows it.
        fn strict(gpa: Allocator, input: Bytes, comptime keys: []const []const u8, nullable: bool) !void {
            // Tokens alone settle each listed key's type, with no tree of the whole input. The
            // typed parse that follows rejects the rest, such as a duplicate key.
            var scanner: json.Scanner = .initCompleteInput(gpa, input);
            if (try scanner.next() != .object_begin) return error.InvalidJson;
            var fields: u32 = 0;
            while (true) : (fields += 1) {
                assert(fields <= input.len);
                const name = switch (try scanner.nextAlloc(gpa, .alloc_if_needed)) {
                    .object_end => break,
                    .string, .allocated_string => |name| name,
                    else => return error.SyntaxError,
                };
                const listed = inline for (keys) |key| {
                    if (std.mem.eql(u8, name, key)) break true;
                } else false;
                if (listed) switch (try scanner.peekNextTokenType()) {
                    .string, .object_begin => {},
                    .null => if (!nullable) return error.InvalidJson,
                    else => return error.InvalidJson,
                };
                try scanner.skipValue();
            }
            if (try scanner.next() != .end_of_document) return error.SyntaxError;
        }

        // Decode maximal invalid subparts as replacement characters like Node's Buffer.
        fn utf8(self: Self, data: Bytes) !Bytes {
            if (std.unicode.utf8ValidateSlice(data)) return data;
            var out = std.Io.Writer.Allocating.init(self.scratch);
            var rest = data;
            while (rest.len != 0) {
                const b = rest[0];
                const len: u32 = switch (b) {
                    0...0x7f => 1,
                    0xc2...0xdf => 2,
                    0xe0...0xef => 3,
                    0xf0...0xf4 => 4,
                    else => 0,
                };
                var used: u32 = 1;
                while (used < len and used < rest.len) : (used += 1) {
                    const c = rest[used];
                    if (c < 0x80 or c > 0xbf) break;
                    if (used != 1) continue;
                    if (b == 0xe0 and c < 0xa0 or b == 0xed and c >= 0xa0) break;
                    if (b == 0xf0 and c < 0x90 or b == 0xf4 and c >= 0x90) break;
                }
                try out.writer.writeAll(if (used == len) rest[0..used] else "�");
                rest = rest[used..];
            }
            return out.written();
        }

        const Range = struct { offset: u64, length: u32 };
        // A host read in one typed parse: each option rejects `null`, as `strict` does, and
        // an absent range reads the whole file.
        const HostRead = struct {
            path: Bytes,
            encoding: enum { utf8, @"utf-8", buffer } = .buffer,
            range: Range = .{ .offset = 0, .length = std.math.maxInt(u32) },
        };

        // A reply buffer spans the whole limit, up to 16 MiB, and the volume returns only the
        // bytes it wrote. rawAlloc skips the fill that alloc writes in the safe modes, which
        // touched every page of the buffer on each call.
        fn reply(self: Self, size: usize) ![]u8 {
            assert(size > 0);
            const bytes = self.scratch.rawAlloc(size, .@"1", @returnAddress()) orelse
                return error.OutOfMemory;
            return bytes[0..size];
        }

        // One extra byte distinguishes a complete read from a truncated prefix.
        fn read(self: Self, path: Bytes, range: ?Range) !Bytes {
            const len = if (range) |r| @min(r.length, volume.max_file) else volume.max_file;
            const size = @min(self.size + 1, len);
            const data = try self.files.readFile(.{
                .path = path,
                .offset = if (range) |r| r.offset else 0,
                .buffer = try self.reply(size),
            });
            assert(data.len <= size);
            if (data.len > self.size) return error.Limit;
            return data;
        }

        /// A host's binary read, in one allocation of `gpa` that the caller frees with
        /// `rawFree`. The volume copies the bytes straight into it, and raw calls skip the safe
        /// modes' fill of bytes the read overwrites.
        pub fn readOwned(self: Self, gpa: Allocator, input: Bytes) ![]u8 {
            const r = parse(HostRead, self.scratch, input, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidJson,
            };
            // A read to the end takes the file's size, so its buffer never spans the whole
            // limit, which the allocator could not shrink in place.
            const len = if (r.range.length < volume.max_file) r.range.length else @min(
                volume.max_file,
                (try self.files.stat(.{ .path = r.path })).size,
            );
            const size = @min(self.size + 1, len);
            const room = @max(size, 1);
            const buffer = (gpa.rawAlloc(room, .@"1", @returnAddress()) orelse
                return error.OutOfMemory)[0..room];
            errdefer gpa.rawFree(buffer, .@"1", @returnAddress());
            const data = try self.files.readFile(.{
                .path = r.path,
                .offset = r.range.offset,
                .buffer = buffer[0..size],
            });
            assert(data.len <= size);
            if (data.len > self.size) return error.Limit;
            if (data.len == 0) {
                gpa.rawFree(buffer, .@"1", @returnAddress());
                return &.{};
            }
            assert(data.ptr == buffer.ptr);
            if (gpa.rawResize(buffer, .@"1", data.len, @returnAddress())) return buffer[0..data.len];
            const exact = gpa.rawAlloc(data.len, .@"1", @returnAddress()) orelse
                return error.OutOfMemory;
            @memcpy(exact[0..data.len], data);
            gpa.rawFree(buffer, .@"1", @returnAddress());
            return exact[0..data.len];
        }

        const Format = enum { glob, names, typed, workspace };

        fn list(self: Self, path: Bytes, format: Format, out: *Writer) !void {
            const r: Files.List = .{
                .path = path,
                .buffer = try self.reply(self.size),
            };
            try out.writeByte('[');
            var comma = false;
            if (format == .names or format == .glob) {
                var it = if (format == .glob) try self.files.glob(r) else try self.files.readdir(r);
                while (it.next()) |name| {
                    if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidText;
                    if (comma) try out.writeByte(',');
                    comma = true;
                    try send(name, .{}, out);
                }
            } else {
                var it = try self.files.readdirWithFileTypes(r);
                while (try it.next()) |entry| {
                    if (!std.unicode.utf8ValidateSlice(entry.name)) return error.InvalidText;
                    if (comma) try out.writeByte(',');
                    comma = true;
                    if (format == .workspace) {
                        const label: Bytes = switch (entry.type) {
                            .directory => "dir",
                            .symlink => "link",
                            .file => "file",
                        };
                        try send(.{ entry.name, label }, .{}, out);
                    } else try send(entry, .{}, out);
                }
            }
            try out.writeByte(']');
        }

        pub fn workspace(view: Files, gpa: Allocator, input: json.Value, out: *Writer) !void {
            const op = input.object.get("op").?.string;
            var files = view;
            // Writes stamp the cell's clock, so a deterministic cell repeats its file times.
            if (input.object.get("time")) |time| {
                const ms = try numeric(time);
                if (!(@abs(ms) <= 9.2e12)) return error.InvalidJson;
                files.time = volume.nanoseconds(ms);
            }
            if (std.mem.eql(u8, op, "rename") or std.mem.eql(u8, op, "link")) {
                const from = input.object.get("from").?.string;
                const to = input.object.get("to").?.string;
                if (op[0] == 'r') {
                    try files.rename(.{ .path = from, .dest = to });
                } else try files.link(.{ .path = from, .dest = to });
                return out.writeAll("null");
            }
            const path = input.object.get("path").?.string;
            const self: Self = .{
                .files = files,
                .scratch = gpa,
                .size = @intCast(out.buffer.len),
            };
            if (std.mem.eql(u8, op, "list")) {
                try out.writeAll("{\"entries\":");
                try self.list(path, .workspace, out);
                return out.writeByte('}');
            }
            if (std.mem.eql(u8, op, "read")) return self.describe(path, out);
            if (std.mem.eql(u8, op, "chmod")) {
                const mode = try numeric(input.object.get("mode") orelse return error.InvalidJson);
                try files.chmod(.{ .path = path, .mode = try integer(mode) });
            } else if (std.mem.eql(u8, op, "chown")) {
                const uid = try numeric(input.object.get("uid") orelse return error.InvalidJson);
                const gid = try numeric(input.object.get("gid") orelse return error.InvalidJson);
                try files.chown(.{ .path = path, .uid = try integer(uid), .gid = try integer(gid) });
            } else if (std.mem.eql(u8, op, "utimes") or std.mem.eql(u8, op, "lutimes")) {
                const atime = try numeric(input.object.get("atime") orelse return error.InvalidJson);
                const mtime = try numeric(input.object.get("mtime") orelse return error.InvalidJson);
                const times: Files.Utimes = .{ .path = path, .atime_ms = atime, .mtime_ms = mtime };
                if (op[0] == 'l') try files.lutimes(times) else try files.utimes(times);
            } else if (std.mem.eql(u8, op, "symlink")) {
                const target = input.object.get("target") orelse return error.InvalidJson;
                if (target != .string) return error.InvalidJson;
                try files.symlink(.{ .target = target.string, .path = path });
            } else if (std.mem.eql(u8, op, "mkdir")) {
                try files.mkdir(.{ .path = path, .recursive = true });
            } else if (std.mem.eql(u8, op, "remove")) {
                try files.rm(.{ .path = path, .recursive = true, .force = true });
            } else {
                const data = input.object.get("data") orelse return error.InvalidJson;
                if (data != .string) return error.InvalidJson;
                const decoder = std.base64.standard.Decoder;
                const bytes = try gpa.alloc(u8, try decoder.calcSizeForSlice(data.string));
                try decoder.decode(bytes, data.string);
                if (std.mem.eql(u8, op, "append")) {
                    _ = try files.appendFile(.{ .path = path, .data = bytes });
                } else {
                    _ = try files.writeFile(.{ .path = path, .data = bytes });
                }
            }
            try out.writeAll("null");
        }

        // Describe a path without following a final link: its kind, its metadata, and a
        // file's bytes or a link's target.
        fn describe(self: Self, path: Bytes, out: *Writer) !void {
            const stat = self.files.lstat(.{ .path = path }) catch |err| switch (err) {
                error.NotFound, error.NotDirectory => return out.writeAll("{\"kind\":\"none\"}"),
                else => return err,
            };
            if (stat.type == .directory) {
                try out.writeAll("{\"kind\":\"dir\"");
                try metadata(stat, out);
                return out.writeByte('}');
            }
            if (stat.type == .symlink) {
                const buffer = try self.scratch.alloc(u8, volume.max_path);
                const target = try self.files.readlink(.{ .path = path, .buffer = buffer });
                try out.writeAll("{\"kind\":\"link\",\"target\":");
                try send(try self.utf8(target), .{}, out);
                try metadata(stat, out);
                return out.writeByte('}');
            }
            const data = try self.read(path, null);
            try out.writeAll("{\"kind\":\"file\"");
            try metadata(stat, out);
            try out.writeAll(",\"data\":\"");
            const encoder = std.base64.standard.Encoder;
            if (encoder.calcSize(data.len) + 2 > out.unusedCapacityLen()) return error.Limit;
            const dest = try out.writableSlice(encoder.calcSize(data.len));
            _ = encoder.encode(dest, data);
            return out.writeAll("\"}");
        }

        fn numeric(value: json.Value) !f64 {
            return switch (value) {
                .integer => |n| @floatFromInt(n),
                .float => |f| f,
                else => error.InvalidJson,
            };
        }

        fn integer(value: f64) !u32 {
            if (!(value >= 0 and value <= std.math.maxInt(u32))) return error.InvalidJson;
            if (@trunc(value) != value) return error.InvalidJson;
            return @intFromFloat(value);
        }
    };
}
