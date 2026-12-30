//! The runtime core as a shared object, as a language's extension module links it. The host in
//! `shared.zig` loads it.

extern fn zembed_runtime_open() void;

/// Links the core's archive, whose C ABI (`include/zembed.h`) the shared object then exports.
export const zembed_shared_core: *const anyopaque = &zembed_runtime_open;
