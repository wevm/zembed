//! The buffer protocol of the C API. A C type exports its memory through `tp_as_buffer`,
//! and a bytes object exports its bytes read-only. A guest object with no C memory, such as
//! a bytearray, exports nothing, since its bytes move with each collection.
const std = @import("std");
const assert = std.debug.assert;
const abi = @import("abi.zig");
const cast = @import("cast.zig");
const convert = @import("convert.zig");
const api = @import("api.zig");

const Object = abi.Object;
const Ssize = abi.Ssize;

/// `Py_buffer`, as CPython 3.13 lays it out.
pub const Buffer = extern struct {
    buf: ?*anyopaque,
    obj: ?*Object,
    len: Ssize,
    itemsize: Ssize,
    readonly: c_int,
    ndim: c_int,
    format: ?[*:0]u8,
    shape: ?[*]Ssize,
    strides: ?[*]Ssize,
    suboffsets: ?[*]Ssize,
    internal: ?*anyopaque,
};

const buf_writable: c_int = 0x0001;
const buf_format: c_int = 0x0004;
const buf_nd: c_int = 0x0008;
const buf_strides: c_int = 0x0010 | buf_nd;

const GetBuffer = *const fn (*Object, *Buffer, c_int) callconv(.c) c_int;
const ReleaseBuffer = *const fn (*Object, *Buffer) callconv(.c) void;

/// Fill `view` with `len` contiguous bytes at `buf` that `obj` owns, as one dimension of
/// unsigned bytes.
pub export fn PyBuffer_FillInfo(view: ?*Buffer, obj: ?*Object, buf: ?*anyopaque, len: Ssize, readonly: c_int, flags: c_int) c_int {
    const v = view orelse {
        api.raise(api.enter(), .BufferError, "PyBuffer_FillInfo: view==NULL argument is obsolete");
        return -1;
    };
    if (flags & buf_writable != 0 and readonly != 0) {
        api.raise(api.enter(), .BufferError, "Object is not writable.");
        return -1;
    }
    assert(len >= 0);
    if (obj) |o| convert.incref(o);
    v.* = .{
        .buf = buf,
        .obj = obj,
        .len = len,
        .itemsize = 1,
        .readonly = readonly,
        .ndim = 1,
        .format = if (flags & buf_format != 0) @constCast("B") else null,
        .shape = if (flags & buf_nd != 0) @ptrCast(&v.len) else null,
        .strides = if (flags & buf_strides == buf_strides) @ptrCast(&v.itemsize) else null,
        .suboffsets = null,
        .internal = null,
    };
    assert(v.ndim == 1);
    return 0;
}

pub export fn PyObject_GetBuffer(o: *Object, view: *Buffer, flags: c_int) c_int {
    const ty = o.ty orelse return noBuffer(o);
    if (ty.as_buffer) |procs| {
        if (procs.get) |get| return cast.call(GetBuffer, get, .{ o, view, flags });
    }
    if (ty.flags & abi.tpflags_bytes_subclass != 0) {
        const by: *abi.Bytes = @ptrCast(o);
        return PyBuffer_FillInfo(view, o, convert.bytesData(o), by.base.size, 1, flags);
    }
    return noBuffer(o);
}

fn noBuffer(o: *Object) c_int {
    const name = if (o.ty) |ty| std.mem.span(ty.name) else "NULL";
    api.raiseFmt(api.enter(), .TypeError, "a bytes-like object is required, not '{s}'", .{name});
    return -1;
}

pub export fn PyObject_CheckBuffer(o: *Object) c_int {
    const ty = o.ty orelse return 0;
    if (ty.flags & abi.tpflags_bytes_subclass != 0) return 1;
    const procs = ty.as_buffer orelse return 0;
    return @intFromBool(procs.get != null);
}

pub export fn PyBuffer_Release(view: *Buffer) void {
    const o = view.obj orelse return;
    if (o.ty) |ty| if (ty.as_buffer) |procs| if (procs.release) |release| {
        cast.call(ReleaseBuffer, release, .{ o, view });
    };
    view.obj = null;
    convert.decref(o);
}

pub export fn PyBuffer_IsContiguous(view: *const Buffer, order: u8) c_int {
    _ = order;
    return @intFromBool(view.strides == null or view.ndim <= 1);
}
