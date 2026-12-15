//! Runtime images: the linked realm after trusted setup scripts ran once. A sandbox that
//! registers `javascript(.{ .image = bytes })` starts every cell from it, so cells skip the
//! setup. The bytes match the TypeScript and Rust SDKs, so a host can build an image once and
//! ship it to the others with the same library.
const std = @import("std");
const backend = @import("backend");

pub const BuildOptions = struct {
    /// Trusted scripts in execution order. Setup must be synchronous and deterministic.
    scripts: []const []const u8,
    /// The heap for setup, which also bounds the image.
    memory_bytes: u64 = 64 << 20,
    /// Receives a script's syntax error or exception text.
    diagnostic: ?*std.Io.Writer = null,
};

pub const BuildError = backend.BuildError;

/// Runs `options.scripts` once on the linked realm and returns the image, in memory from `gpa`
/// that the caller owns. A clock read, a random draw, a queued job or more than
/// 100 million units of fuel fails the build.
pub fn build(gpa: std.mem.Allocator, options: BuildOptions) BuildError![]u8 {
    var discard: std.Io.Writer.Discarding = .init(&.{});
    return backend.buildImage(gpa, options.memory_bytes, options.scripts, options.diagnostic orelse &discard.writer);
}

/// Accepts an image that `build` wrote on this build's linked realm and library, from any SDK.
/// Returns `error.InvalidImage` for another version, library or engine, or damaged bytes.
pub fn validate(bytes: []const u8) backend.ImageError!void {
    return backend.checkImage(bytes);
}
