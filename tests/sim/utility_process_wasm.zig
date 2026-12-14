//! Run the same clock, ceiling and scoped child cases without any host imports.
export fn exercise() u32 {
    @import("utility_process.zig").exercise(@import("std").heap.wasm_allocator) catch return 1;
    return 0;
}
