//! Pure HTTPS planner. Only DNS names and visible ASCII targets enter a host request.
//! A redirect consumes the same body budgets and repeats admission before the next claim.
const std = @import("std");
const eql = std.mem.eql;
const Allocator = std.mem.Allocator;
const programs = @import("programs.zig");
pub const journal = @import("journal.zig");
pub const Request = programs.Request;
pub const Names = []const []const u8;
pub const Error = error{ OutOfMemory, Invalid, Denied, Unsupported, Limit, Redirect };
pub const Limits = struct {
    request: u32 = 65536,
    response: u32 = 65536,
    redirects: u32 = 5,

    pub fn validate(self: Limits) Error!void {
        if (self.request > 1 << 20 or self.response > 1 << 20 or self.redirects > 10)
            return error.Limit;
    }
};

pub fn command(gpa: Allocator, argv: Names, stdin: []const u8) Error!Request {
    return programs.parse(gpa, argv, stdin) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.RequestTooLarge => error.Limit,
        error.InvalidUrl, error.InvalidHeader => error.Denied,
        else => error.Unsupported,
    };
}

fn contains(names: Names, value: []const u8) bool {
    for (names) |name| if (eql(u8, name, value)) return true;
    return false;
}

// Numeric final labels include alternate IPv4 forms that URL libraries reinterpret.
pub fn validHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 253) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    var last: []const u8 = "";
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-')
            return false;
        last = label;
    }
    return std.ascii.isLower(last[0]);
}

fn target(url: []const u8) Error![]const u8 {
    if (url.len > 8192) return error.Limit;
    if (!std.mem.startsWith(u8, url, "https://")) return error.Denied;
    for (url) |c| if (c <= 32 or c >= 127 or c == '\\' or c == '#') return error.Invalid;
    const rest = url[8..];
    const host = rest[0 .. std.mem.findAny(u8, rest, "/?") orelse rest.len];
    if (!validHost(host)) return error.Denied;
    return host;
}

fn join(gpa: Allocator, url: []const u8, location: []const u8) Error![]const u8 {
    if (location.len == 0 or location.len > 8192) return error.Redirect;
    if (std.mem.startsWith(u8, location, "https://")) return location;
    if (std.mem.startsWith(u8, location, "//")) return gpa.print("https:{s}", .{location});
    const origin = url[0 .. 8 + (try target(url)).len];
    if (location[0] == '/') return gpa.print("{s}{s}", .{ origin, location });
    const path = url[0 .. std.mem.findScalar(u8, url, '?') orelse url.len];
    if (location[0] == '?') return gpa.print("{s}{s}", .{ path, location });
    if (std.mem.findScalar(u8, location, ':') != null) return error.Redirect;
    if (path.len == origin.len) return gpa.print("{s}/{s}", .{ origin, location });
    const slash = std.mem.findScalarLast(u8, path, '/').?;
    return gpa.print("{s}{s}", .{ path[0 .. slash + 1], location });
}

// WHATWG clients also shorten percent-encoded dot segments. Keep empty path components.
fn dots(segment: []const u8) u8 {
    var rest = segment;
    for (0..2) |i| {
        if (rest.len == 0) return @intCast(i);
        if (rest[0] == '.') {
            rest = rest[1..];
        } else if (std.ascii.startsWithIgnoreCase(rest, "%2e")) {
            rest = rest[3..];
        } else return 0;
    }
    return if (rest.len == 0) 2 else 0;
}

fn resolve(gpa: Allocator, url: []const u8, location: []const u8) Error![]const u8 {
    const next = try join(gpa, url, location);
    const root = 8 + (try target(next)).len;
    const end = std.mem.findScalar(u8, next, '?') orelse next.len;
    if (root == end) return next;
    const out = try gpa.dupe(u8, next);
    var n = root;
    var parts = std.mem.splitScalar(u8, next[root + 1 .. end], '/');
    while (parts.next()) |part| {
        const count = dots(part);
        if (count == 2 and n > root) n = std.mem.findScalarLast(u8, out[0..n], '/').?;
        if (count != 0 and parts.index != null) continue;
        out[n] = '/';
        n += 1;
        if (count == 0) {
            @memcpy(out[n..][0..part.len], part);
            n += part.len;
        }
    }
    std.debug.assert(n > root);
    std.debug.assert(n <= end);
    @memcpy(out[n..][0 .. next.len - end], next[end..]);
    return out[0 .. n + next.len - end];
}

fn checkHeaders(headers: []const [2][]const u8) Error!void {
    if (headers.len > 64) return error.Limit;
    var room: u32 = 16384;
    for (headers) |pair| {
        for (pair) |s| {
            if (s.len > room) return error.Limit;
            room -= @intCast(s.len);
        }
        if (pair[0].len == 0) return error.Invalid;
        for (pair[0]) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.Invalid;
        for (pair[1]) |c| if (c < 32 or c >= 127) return error.Invalid;
        const reserved = [_][]const u8{
            "host",           "cookie",  "authorization", "connection", "transfer-encoding",
            "content-length", "upgrade", "te",            "trailer",    "expect",
            "forwarded",
        };
        for (reserved) |name| if (std.ascii.eqlIgnoreCase(name, pair[0])) return error.Denied;
        if (std.ascii.startsWithIgnoreCase(pair[0], "proxy-")) return error.Denied;
    }
}

pub const Exchange = struct {
    hosts: Names,
    methods: Names,
    request: Request,
    remaining: Limits,

    /// Keep the same journal identity across the native and Wasm hosts.
    pub fn write(self: Exchange, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const r = self.request;
        try out.print("{{\"url\":{f},\"method\":{f},\"headers\":{f},\"body\":\"", .{
            std.json.fmt(r.url, .{}), std.json.fmt(r.method, .{}), std.json.fmt(r.headers, .{}),
        });
        // Admission bounds the body to 1 MiB. Reserve once instead of writing each digit.
        const pairs = comptime blk: {
            const digits = "0123456789abcdef";
            var table: [256][2]u8 = undefined;
            for (&table, 0..) |*pair, i| pair.* = .{ digits[i >> 4], digits[i & 15] };
            break :blk table;
        };
        const hex = try out.writableSlice(2 * r.body.len);
        for (r.body, 0..) |byte, i| hex[2 * i ..][0..2].* = pairs[byte];
        try out.print("\",\"follow\":{},\"maxResponseBytes\":{d}}}", .{
            r.follow, self.remaining.response,
        });
    }

    pub fn admit(self: *Exchange) Error!void {
        const r = self.request;
        try self.remaining.validate();
        if (r.body.len > self.remaining.request) return error.Limit;
        if (!contains(self.hosts, try target(r.url))) return error.Denied;
        if (!contains(&.{ "GET", "HEAD", "POST", "PUT" }, r.method) or
            !contains(self.methods, r.method)) return error.Unsupported;
        if (r.body.len != 0 and contains(&.{ "GET", "HEAD" }, r.method)) return error.Invalid;
        try checkHeaders(r.headers);
        self.remaining.request -= @intCast(r.body.len);
    }

    pub fn redirect(self: *Exchange, gpa: Allocator, hop: Hop) Error!void {
        if (!self.request.follow or self.remaining.redirects == 0) return error.Redirect;
        if (hop.bytes > self.remaining.response) return error.Limit;
        const r = &self.request;
        const next = try resolve(gpa, r.url, hop.location);
        const change = switch (hop.status) {
            301, 302 => eql(u8, r.method, "POST"),
            303 => !eql(u8, r.method, "HEAD"),
            307, 308 => false,
            else => return error.Redirect,
        };
        if (change) {
            r.method = "GET";
            r.body = "";
            r.headers = &.{};
        }
        if (!eql(u8, try target(next), try target(r.url))) {
            if (r.body.len != 0) return error.Denied;
            r.headers = &.{};
        }
        self.remaining.response -= hop.bytes;
        self.remaining.redirects -= 1;
        r.url = next;
        try self.admit();
    }
};

pub const Hop = struct { status: u16, location: []const u8, bytes: u32 };
