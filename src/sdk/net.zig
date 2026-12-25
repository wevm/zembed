//! Check guest `fetch` hops against exact HTTPS host grants and resolve redirects. The
//! runtime applies these rules before a transport sees a hop, as the TypeScript and Rust
//! hosts do. Only the authority decides a grant, so paths stay unnormalized.
const std = @import("std");
const assert = std.debug.assert;

/// Five redirects at most, as the TypeScript and Rust hosts count them.
pub const max_hops: u8 = 6;
/// A larger body rejects the request with `Limit`.
pub const max_body: u32 = 1 << 20;

const Authority = struct { host: []const u8, tail: []const u8 };

// WHATWG drops the default port, so `:443` and an empty port name the same origin.
fn authority(url: []const u8) ?Authority {
    const scheme = "https://";
    if (url.len < scheme.len or !std.ascii.eqlIgnoreCase(url[0..scheme.len], scheme)) return null;
    const rest = url[scheme.len..];
    const end = std.mem.findAny(u8, rest, "/\\?#") orelse rest.len;
    const name = rest[0..end];
    if (std.mem.findScalar(u8, name, '@') != null) return null;
    const host = if (std.mem.findScalar(u8, name, ':')) |colon| host: {
        const port = name[colon + 1 ..];
        if (port.len != 0 and !std.mem.eql(u8, port, "443")) return null;
        break :host name[0..colon];
    } else name;
    assert(host.len <= name.len);
    assert(end <= rest.len);
    return .{ .host = host, .tail = rest[end..] };
}

/// Report whether `url` is an `https` URL whose host is exactly one of `allow`. A URL with a
/// backslash, a space or a control byte is refused: parsers disagree on where its authority
/// ends (WHATWG reads `\` as `/`, RFC 3986 transports do not), so the transport could reach
/// a host the grant never saw. Resolved redirects pass through here too.
pub fn granted(url: []const u8, allow: []const []const u8) bool {
    for (url) |c| if (c <= ' ' or c == 0x7f or c == '\\') return false;
    const parts = authority(url) orelse return false;
    if (parts.host.len == 0) return false;
    for (allow) |name| {
        assert(name.len != 0);
        if (std.ascii.eqlIgnoreCase(name, parts.host)) return true;
    }
    return false;
}

/// Report whether a status with a `Location` header redirects.
pub fn redirect(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

fn schemed(location: []const u8) bool {
    const colon = std.mem.findScalar(u8, location, ':') orelse return false;
    const scheme = location[0..colon];
    if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return false;
    for (scheme) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    }
    assert(colon < location.len);
    return true;
}

/// Resolve a `Location` header against the hop that returned it. The result lives in
/// `scratch`. A base outside `https` cannot occur, since only granted hops reach a transport.
pub fn resolve(
    scratch: std.mem.Allocator,
    base: []const u8,
    location: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (schemed(location)) return scratch.dupe(u8, location);
    const starts = std.mem.startsWith;
    if (starts(u8, location, "//") or starts(u8, location, "\\\\"))
        return scratch.print("https:{s}", .{location});
    const parts = authority(base) orelse return scratch.dupe(u8, location);
    const origin = base[0 .. base.len - parts.tail.len];
    assert(origin.len >= "https://".len + parts.host.len);
    const path_end = std.mem.findAny(u8, parts.tail, "?#") orelse parts.tail.len;
    const path = parts.tail[0..path_end];
    if (location.len == 0 or location[0] == '#') return scratch.print("{s}{s}", .{ origin, path });
    return switch (location[0]) {
        '/', '\\' => scratch.print("{s}{s}", .{ origin, location }),
        '?' => scratch.print("{s}{s}{s}", .{ origin, path, location }),
        else => dir: {
            const dir = if (std.mem.findScalarLast(u8, path, '/')) |end| path[0 .. end + 1] else "/";
            break :dir scratch.print("{s}{s}{s}", .{ origin, dir, location });
        },
    };
}

/// Encode a final response as the guest reads it. Ill-formed UTF-8 decodes to U+FFFD as
/// WHATWG's decoder does. The caller owns the result.
pub fn reply(gpa: std.mem.Allocator, status: u16, body: []const u8) std.mem.Allocator.Error![]u8 {
    assert(body.len <= max_body);
    const text = try gpa.print("{f}", .{std.unicode.fmtUtf8(body)});
    defer gpa.free(text);
    // Each replacement takes three bytes, never fewer than the subpart it replaces.
    assert(text.len >= body.len);
    return std.json.Stringify.valueAlloc(gpa, .{ .body = text, .status = status }, .{});
}
