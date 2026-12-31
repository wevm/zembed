//! Setup images: the linked realm after trusted setup scripts ran once. A runtime that
//! registers `javascript(.{ .image = bytes })` starts every cell from it, so cells skip the
//! setup. Every SDK reads the same bytes on a library with the same image.
const std = @import("std");
const core = @import("core.zig");
const json = @import("json.zig");
const c = core.c;
const Allocator = std.mem.Allocator;

pub const BuildOptions = struct {
    /// Trusted scripts in execution order. Setup must be synchronous and deterministic.
    scripts: []const []const u8,
    /// The heap for setup, which also bounds the image.
    memory_bytes: u64 = c.ZEMBED_MEMORY_BYTES,
    /// Receives a script's syntax error or exception text.
    diagnostic: ?*std.Io.Writer = null,
};

pub const ImageError = error{ OutOfMemory, InvalidImage };
/// Why a setup refuses its scripts. `diagnostic` receives the text of the script's error.
const Refusal = error{
    ClockDuringSetup,
    InvalidScript,
    PendingJobs,
    RandomDuringSetup,
    ScriptFailed,
    SetupFuelExhausted,
};
pub const BuildError = Refusal || error{ OutOfMemory, Limit, InvalidJson };

/// Runs `options.scripts` once on the linked realm and returns the image, in memory from `gpa`
/// that the caller owns. A clock read, a random draw, a queued job or more than 100 million
/// units of fuel fails the build.
pub fn build(gpa: Allocator, options: BuildOptions) BuildError![]u8 {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    write(&text.writer, options) catch return error.OutOfMemory;
    var out: core.Buffer = .{};
    defer out.free();
    const status = c.zembed_images_build(core.str(text.written()), &out.raw);
    if (status == c.ZEMBED_STATUS_FAILED) {
        // The library writes the refusal's name, a colon and the script's text.
        const name, const detail = std.mem.cutScalar(u8, out.bytes(), ':') orelse .{ out.bytes(), "" };
        if (options.diagnostic) |writer| writer.writeAll(std.mem.trimStart(u8, detail, " ")) catch {};
        inline for (comptime @typeInfo(BuildError).error_set.error_names.?) |known| {
            if (std.mem.eql(u8, name, known)) return @field(BuildError, known);
        }
        return error.ScriptFailed;
    }
    try core.check(BuildError, error.ScriptFailed, status);
    return gpa.dupe(u8, out.bytes());
}

fn write(out: *std.Io.Writer, options: BuildOptions) std.Io.Writer.Error!void {
    var object = try json.Object.begin(out);
    try object.field("scripts", options.scripts);
    try object.field("memoryBytes", options.memory_bytes);
    try object.end();
}

/// Accepts an image that `build` wrote on this library's realm, from any SDK. Returns
/// `error.InvalidImage` for another version, image or engine, or damaged bytes.
pub fn validate(bytes: []const u8) ImageError!void {
    return core.check(ImageError, error.InvalidImage, c.zembed_images_check(core.str(bytes)));
}
