//! Translate the utility subset in specs/core/010-network/programs.md into one HTTP request.
//! Unlike host programs these commands never open files, consult configuration or run helpers.
//! Git exposes individual smart HTTP exchanges, not a local repository or pack negotiation.

const std = @import("std");
const assert = std.debug.assert;
const Bytes = []const u8;
const Header = [2]Bytes;
const max_args = 128;
const max_bytes = 1 << 20;
const max_headers = 64;

pub const Request = struct {
    url: Bytes,
    method: Bytes,
    headers: []const Header,
    body: Bytes,
    follow: bool,
};

const Error = error{
    InvalidArguments,
    InvalidHeader,
    InvalidUrl,
    OutOfMemory,
    RequestTooLarge,
    UnsupportedMethod,
    UnsupportedOption,
    UnsupportedProgram,
};

/// The request borrows argv and stdin. Keep both and the caller's arena alive through dispatch.
pub fn parse(gpa: std.mem.Allocator, argv: []const Bytes, stdin: Bytes) Error!Request {
    if (argv.len == 0) return error.InvalidArguments;
    if (argv.len > max_args or stdin.len > max_bytes) return error.RequestTooLarge;
    var remaining: u32 = max_bytes;
    for (argv) |arg| {
        if (arg.len > remaining) return error.RequestTooLarge;
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArguments;
        remaining -= @intCast(arg.len);
    }

    if (std.mem.eql(u8, argv[0], "git")) return git(gpa, argv[1..], stdin);
    const wget = std.mem.eql(u8, argv[0], "wget");
    if (!wget and !std.mem.eql(u8, argv[0], "curl")) return error.UnsupportedProgram;
    var command: Command = .{ .follow = wget };
    var args = argv[1..];
    while (args.len != 0) {
        const arg = args[0];
        args = args[1..];
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (command.url != null) return error.InvalidArguments;
            try checkUrl(arg);
            command.url = arg;
            continue;
        }
        if (silentFlags(arg, wget, &command.follow)) continue;
        const options: []const Option = if (wget) &wget_options else &curl_options;
        for (options) |option| {
            if (try option.match(arg, &args)) |value| {
                try command.apply(option.kind, value, stdin);
                break;
            }
        } else return error.UnsupportedOption;
    }
    assert(args.len == 0);
    assert(command.count <= max_headers);
    return command.request(gpa);
}

fn checkUrl(url: Bytes) Error!void {
    assert(url.len <= max_bytes);
    const prefix = "https://";
    if (!std.mem.startsWith(u8, url, prefix)) return error.InvalidUrl;
    const rest = url[prefix.len..];
    const end = std.mem.findAny(u8, rest, "/?") orelse rest.len;
    if (end == 0 or std.mem.findScalar(u8, rest[0..end], '@') != null) return error.InvalidUrl;
    for (rest) |c| if (c <= ' ' or c == 127 or c == '\\' or c == '#') return error.InvalidUrl;
    assert(end <= rest.len);
}

fn silentFlags(arg: Bytes, wget: bool, follow: *bool) bool {
    assert(arg.len > 0);
    assert(arg[0] == '-');
    if (wget) {
        for ([_]Bytes{ "-q", "--quiet", "-qO-" }) |flag| {
            if (std.mem.eql(u8, arg, flag)) return true;
        }
        return false;
    }
    if (std.mem.eql(u8, arg, "--location")) {
        follow.* = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--silent") or std.mem.eql(u8, arg, "--show-error")) return true;
    if (arg.len < 2) return false;
    for (arg[1..]) |c| switch (c) {
        's', 'S' => {},
        'L' => follow.* = true,
        else => return false,
    };
    return true;
}

const Kind = enum { method, header, data, binary, upload, output, head };
const Option = struct {
    name: Bytes,
    kind: Kind,

    fn match(self: Option, arg: Bytes, args: *[]const Bytes) Error!?Bytes {
        assert(self.name.len >= 2);
        assert(self.name[0] == '-');
        if (!std.mem.startsWith(u8, arg, self.name)) return null;
        const tail = arg[self.name.len..];
        if (self.kind == .head) return if (tail.len == 0) "HEAD" else null;
        if (tail.len != 0) {
            if (self.name[1] != '-') return tail;
            return if (tail[0] == '=') tail[1..] else null;
        }
        if (args.len == 0) return error.InvalidArguments;
        const value = args.*[0];
        args.* = args.*[1..];
        return value;
    }
};

const curl_options = [_]Option{
    .{ .name = "-I", .kind = .head },
    .{ .name = "--head", .kind = .head },
    .{ .name = "-X", .kind = .method },
    .{ .name = "--request", .kind = .method },
    .{ .name = "-H", .kind = .header },
    .{ .name = "--header", .kind = .header },
    .{ .name = "-d", .kind = .data },
    .{ .name = "--data", .kind = .data },
    .{ .name = "--data-binary", .kind = .binary },
    .{ .name = "-T", .kind = .upload },
    .{ .name = "--upload-file", .kind = .upload },
};

const wget_options = [_]Option{
    .{ .name = "-O", .kind = .output },
    .{ .name = "--output-document", .kind = .output },
    .{ .name = "--method", .kind = .method },
    .{ .name = "--header", .kind = .header },
    .{ .name = "--post-data", .kind = .data },
    .{ .name = "--body-data", .kind = .data },
};

const Command = struct {
    url: ?Bytes = null,
    method: ?Bytes = null,
    headers: [max_headers]Header = undefined,
    count: u8 = 0,
    body: ?Bytes = null,
    upload: bool = false,
    follow: bool,

    fn apply(self: *Command, kind: Kind, value: Bytes, stdin: Bytes) Error!void {
        assert(value.len <= max_bytes);
        assert(stdin.len <= max_bytes);
        switch (kind) {
            .head, .method => {
                if (self.method != null) return error.InvalidArguments;
                for ([_]Bytes{ "GET", "HEAD", "POST", "PUT" }) |method| {
                    if (std.mem.eql(u8, method, value)) {
                        self.method = method;
                        return;
                    }
                }
                return error.UnsupportedMethod;
            },
            .header => {
                if (self.count == max_headers) return error.RequestTooLarge;
                self.headers[self.count] = try header(value);
                self.count += 1;
            },
            .data, .binary, .upload => {
                if (self.body != null) return error.InvalidArguments;
                self.upload = kind == .upload;
                if (self.upload) {
                    if (!std.mem.eql(u8, value, "-")) return error.UnsupportedOption;
                    self.body = stdin;
                } else if (std.mem.startsWith(u8, value, "@")) {
                    if (kind != .binary or !std.mem.eql(u8, value, "@-"))
                        return error.UnsupportedOption;
                    self.body = stdin;
                } else self.body = value;
            },
            .output => if (!std.mem.eql(u8, value, "-")) return error.UnsupportedOption,
        }
    }

    fn request(self: *const Command, gpa: std.mem.Allocator) Error!Request {
        assert(self.count <= max_headers);
        if (self.upload) assert(self.body != null);
        const default: Bytes = if (self.upload) "PUT" else if (self.body != null) "POST" else "GET";
        const method = self.method orelse default;
        if (self.body != null and !std.mem.eql(u8, method, "POST") and
            !std.mem.eql(u8, method, "PUT")) return error.InvalidArguments;
        return .{
            .url = self.url orelse return error.InvalidArguments,
            .method = method,
            .headers = try gpa.dupe(Header, self.headers[0..self.count]),
            .body = self.body orelse "",
            .follow = self.follow,
        };
    }
};

fn header(line: Bytes) Error!Header {
    assert(line.len <= max_bytes);
    const colon = std.mem.findScalar(u8, line, ':') orelse return error.InvalidHeader;
    const name = line[0..colon];
    if (name.len == 0) return error.InvalidHeader;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null)
            return error.InvalidHeader;
    }
    for ([_]Bytes{
        "Authorization",     "Proxy-Authorization", "Cookie",  "Host",    "Content-Length",
        "Transfer-Encoding", "Connection",          "Upgrade", "Trailer", "TE",
    }) |reserved| if (std.ascii.eqlIgnoreCase(name, reserved)) return error.InvalidHeader;
    assert(colon < line.len);
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    if (value.len == 0) return error.InvalidHeader;
    for (value) |c| if ((c < ' ' and c != '\t') or c == 127) return error.InvalidHeader;
    return .{ name, value };
}

fn git(gpa: std.mem.Allocator, args: []const Bytes, stdin: Bytes) Error!Request {
    assert(args.len < max_args);
    assert(stdin.len <= max_bytes);
    if (args.len < 2 or args.len > 3) return error.InvalidArguments;
    const discovery = std.mem.eql(u8, args[0], "ls-remote");
    var action: Bytes = if (discovery) "upload-pack" else args[0];
    if (args.len == 3) {
        if (!discovery) return error.InvalidArguments;
        if (std.mem.eql(u8, args[1], "--receive-pack")) {
            action = "receive-pack";
        } else if (!std.mem.eql(u8, args[1], "--heads")) return error.UnsupportedOption;
    }
    const url = args[args.len - 1];
    try checkUrl(url);
    if (std.mem.findScalar(u8, url, '?') != null) return error.InvalidUrl;
    const base = std.mem.trimEnd(u8, url, "/");
    inline for (.{ "upload-pack", "receive-pack" }) |name| {
        const service = "git-" ++ name;
        const mime = "application/x-" ++ service;
        const matches = std.mem.eql(u8, action, name);
        if (matches and discovery) return .{
            .url = try std.mem.concat(gpa, u8, &.{ base, "/info/refs?service=" ++ service }),
            .method = "GET",
            .headers = &.{.{ "Accept", mime ++ "-advertisement" }},
            .body = "",
            .follow = true,
        };
        if (matches) return .{
            .url = try std.mem.concat(gpa, u8, &.{ base, "/" ++ service }),
            .method = "POST",
            .headers = &.{
                .{ "Content-Type", mime ++ "-request" },
                .{ "Accept", mime ++ "-result" },
            },
            .body = stdin,
            .follow = false,
        };
    }
    return error.UnsupportedOption;
}
