//! The arguments each `_native` function takes. A `_native` function reads its arguments'
//! layouts, and a guest reaches one through a library module's globals (`gc._native`), so
//! `natives.call` checks every call against the function's row here and raises TypeError. A
//! function without a row checks its own arguments, and `self_checked` names it. A function
//! in neither table is a compile error, so a new one cannot miss its check.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const object = @import("object.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const num = @import("num.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;

/// What one argument must be. A kind names the heap cell a function reads, so an instance of a
/// subclass with the same cell passes.
const Kind = enum {
    any,
    /// An int that needs no heap cell.
    small,
    int,
    /// An int of 64 bits or fewer, such as a hash.
    word,
    str,
    str_or_none,
    small_or_none,
    bytes,
    /// A str or bytes.
    text,
    list,
    list_or_none,
    /// A list or a tuple.
    sequence,
    tuple_or_none,
    dict,
    /// A set or a frozenset.
    set,
    /// A dict, a set or a frozenset.
    table,
    bytearray,
    class,
    function,
    code,
    generator,
    enumerate,
    traceback_or_none,

    fn holds(kind: Kind, vm: *Vm, v: Value) bool {
        const cell: ?heap_mod.Kind = if (v.isRef()) vm.heap.kind(v.asRef()) else null;
        return switch (kind) {
            .any => true,
            .small => v.isSmall(),
            .small_or_none => v.isSmall() or v == .none,
            .int => num.isInt(vm, v),
            .word => num.isInt(vm, v) and num.toI64(vm, v) != null,
            .str => text.isStr(vm, v),
            .str_or_none => v == .none or text.isStr(vm, v),
            .bytes => seq.isBytes(vm, v),
            .text => text.isStr(vm, v) or seq.isBytes(vm, v),
            .list => cell == .list,
            .list_or_none => v == .none or cell == .list,
            .sequence => cell == .list or cell == .tuple,
            .tuple_or_none => v == .none or cell == .tuple,
            .dict => cell == .dict,
            .set => cell == .set or cell == .frozenset,
            .table => cell == .dict or cell == .set or cell == .frozenset,
            .bytearray => cell == .bytearray,
            .class => object.isClass(vm, v),
            .function => cell == .function,
            .code => cell == .code,
            .generator => cell == .generator,
            .enumerate => object.isInstance(vm, v, vm.class(.enumerate)),
            .traceback_or_none => v == .none or object.classOf(vm, v) == vm.class(.traceback),
        };
    }
};

const Row = struct { name: []const u8, args: []const Kind };

const rows = [_]Row{
    .{ .name = "bits_float", .args = &.{ .any, .small } },
    .{ .name = "box", .args = &.{ .class, .any } },
    .{ .name = "bytearray_set", .args = &.{ .bytearray, .bytes } },
    .{ .name = "bytearray_splice", .args = &.{ .bytearray, .small, .small, .bytes } },
    .{ .name = "bytes_from_list", .args = &.{.sequence} },
    .{ .name = "candidates", .args = &.{ .table, .word } },
    .{ .name = "class_body", .args = &.{ .function, .any } },
    .{ .name = "class_dict", .args = &.{.class} },
    .{ .name = "class_dict_del", .args = &.{ .class, .str } },
    .{ .name = "class_dict_set", .args = &.{ .class, .str, .any } },
    .{ .name = "class_layout", .args = &.{.class} },
    .{ .name = "clock_ns", .args = &.{.any} },
    .{ .name = "code_lines", .args = &.{.code} },
    .{ .name = "code_make", .args = &.{.any} },
    .{ .name = "code_parts", .args = &.{.code} },
    .{ .name = "code_replace", .args = &.{
        .code,          .str_or_none,   .str_or_none,   .str_or_none,   .small_or_none,
        .small_or_none, .tuple_or_none, .tuple_or_none, .tuple_or_none,
    } },
    .{ .name = "csv_join", .args = &.{ .list, .any, .list_or_none } },
    .{ .name = "dict_delete_hashed", .args = &.{ .dict, .any, .word } },
    .{ .name = "dict_get_hashed", .args = &.{ .dict, .any, .word, .any } },
    .{ .name = "dict_set_hashed", .args = &.{ .dict, .any, .any, .word } },
    .{ .name = "enumerate_make", .args = &.{ .class, .any, .int } },
    .{ .name = "enumerate_take", .args = &.{ .enumerate, .any } },
    .{ .name = "exc_attrs", .args = &.{.any} },
    .{ .name = "float_bits", .args = &.{ .any, .small } },
    .{ .name = "float_from_str", .args = &.{.text} },
    .{ .name = "fn_cache_annotations", .args = &.{ .function, .dict } },
    .{ .name = "forget_module", .args = &.{.str} },
    .{ .name = "gc_finalize_done", .args = &.{} },
    .{ .name = "gen_close", .args = &.{.generator} },
    .{ .name = "gen_state", .args = &.{.generator} },
    .{ .name = "import_step", .args = &.{ .any, .any, .any, .any } },
    .{ .name = "int_from_str", .args = &.{ .any, .any } },
    .{ .name = "is_library", .args = &.{.any} },
    .{ .name = "library_code", .args = &.{.any} },
    .{ .name = "library_names", .args = &.{} },
    .{ .name = "list_set_items", .args = &.{ .list, .sequence } },
    .{ .name = "lookup", .args = &.{ .any, .str, .any } },
    .{ .name = "range_raw", .args = &.{ .int, .int, .int, .int } },
    .{ .name = "run_python", .args = &.{ .any, .any, .any, .bytes, .any, .any } },
    .{ .name = "set_abstract", .args = &.{ .class, .any } },
    .{ .name = "set_add_hashed", .args = &.{ .set, .any, .word } },
    .{ .name = "set_discard_hashed", .args = &.{ .set, .any, .word } },
    .{ .name = "sort", .args = &.{ .list, .list_or_none, .any } },
    .{ .name = "spawn_env", .args = &.{} },
    .{ .name = "stdlib_code", .args = &.{.any} },
    .{ .name = "stdlib_kind", .args = &.{.any} },
    .{ .name = "sum_items", .args = &.{ .any, .any } },
    .{ .name = "tp_name", .args = &.{.any} },
    .{ .name = "traceback_entries", .args = &.{.traceback_or_none} },
    .{ .name = "unbox", .args = &.{.any} },
    .{ .name = "urandom", .args = &.{.any} },
    .{ .name = "weak_get", .args = &.{.any} },
    .{ .name = "weak_new", .args = &.{.any} },
    .{ .name = "weakrefable", .args = &.{.any} },
    .{ .name = "write", .args = &.{ .small, .text } },
};

/// The functions that check their arguments themselves, or read none.
const self_checked = [_][]const u8{
    "agen_hooked",
    "array_append",
    "array_count",
    "array_diff",
    "array_drop",
    "array_find",
    "array_get",
    "array_insert",
    "array_list",
    "array_pack",
    "array_put",
    "array_reverse",
    "array_set",
    "array_swap",
    "array_take",
    "ast_compile",
    "ast_parse",
    "ast_wire",
    "bidirectional",
    "bin_a2b_base64",
    "bin_a2b_hex",
    "bin_a2b_qp",
    "bin_a2b_uu",
    "bin_b2a_base64",
    "bin_b2a_qp",
    "bin_b2a_uu",
    "bin_crc32",
    "bin_crc_hqx",
    "bisect_fast",
    "blake2_new",
    "bz2_decode",
    "bz2_encode",
    "category",
    "charmap_build",
    "charmap_decode",
    "charmap_encode",
    "cjk_data",
    "codec_decode",
    "codec_encode",
    "combining",
    "count_elements",
    "csv_parse_line",
    "csv_reader_next",
    "decimal",
    "decomposition",
    "digit",
    "doc_data",
    "east_asian_width",
    "escape_decode",
    "escape_encode",
    "exc_get",
    "file_chmod",
    "file_chown",
    "file_link",
    "file_list",
    "file_lstat",
    "file_mkdir",
    "file_read",
    "file_readlink",
    "file_remove",
    "file_rename",
    "file_stat",
    "file_symlink",
    "file_utime",
    "file_write",
    "file_write_at",
    "frame_jump",
    "freeze_class",
    "fsum_fast",
    "fuel",
    "fuel_alarm",
    "gc_collect",
    "gc_finalizable",
    "getcwd",
    "getset_new",
    "hash_call",
    "hash_digest",
    "hash_int",
    "hash_new",
    "hash_update",
    "heap_fast",
    "instance_dict",
    "instance_dict_del",
    "instance_dict_set",
    "instance_weakref",
    "io_bytes_read",
    "io_bytes_write",
    "io_text_next",
    "io_text_read",
    "io_text_readline",
    "io_utf8_check",
    "is_normalized",
    "isxidcontinue",
    "isxidstart",
    "iter_set_index",
    "iter_state",
    "lzma_decode",
    "lzma_encode",
    "math1",
    "math2",
    "math_fma",
    "math_norm",
    "minmax_fast",
    "mirrored",
    "mt_getrandbits",
    "mt_getstate",
    "mt_random",
    "mt_seed",
    "mt_setstate",
    "name",
    "native_owner",
    "normalize",
    "normalize_encoding",
    "numeric",
    "read_stdin",
    "recursion_limit",
    "scrypt_romix",
    "sre_all",
    "sre_exec",
    "sre_iscased",
    "sre_pack",
    "sre_tolower",
    "str_ascii",
    "str_intern",
    "struct_compile",
    "struct_kinds",
    "struct_pack",
    "struct_unpack",
    "thread_frame",
    "thread_preempt",
    "thread_switch",
    "tool",
    "trace_opcodes",
    "trace_pause",
    "trace_rethrow",
    "trace_set",
    "ucd_3_2_0.bidirectional",
    "ucd_3_2_0.category",
    "ucd_3_2_0.combining",
    "ucd_3_2_0.decimal",
    "ucd_3_2_0.decomposition",
    "ucd_3_2_0.digit",
    "ucd_3_2_0.east_asian_width",
    "ucd_3_2_0.is_normalized",
    "ucd_3_2_0.isxidcontinue",
    "ucd_3_2_0.isxidstart",
    "ucd_3_2_0.mirrored",
    "ucd_3_2_0.name",
    "ucd_3_2_0.normalize",
    "ucd_3_2_0.numeric",
    "ucd_lookup",
    "unbound",
    "zlib_adler32",
    "zlib_deflate",
    "zlib_inflate",
};

/// The row of each native, or null for one that needs no check here.
const row_of = blk: {
    @setEvalBranchQuota(4_000_000);
    var out: [natives.all.len]?Row = @splat(null);
    var used: usize = 0;
    for (natives.all, 0..) |e, i| {
        if (e.owner != .native) continue;
        for (rows) |r| if (std.mem.eql(u8, r.name, e.name)) {
            out[i] = r;
            used += 1;
        };
        if (out[i] != null) continue;
        for (self_checked) |n| {
            if (std.mem.eql(u8, n, e.name)) break;
        } else @compileError("nat_args.zig names no arguments for _native." ++ e.name);
    }
    if (used != rows.len) @compileError("a row of nat_args.zig names no native");
    break :blk out;
};

/// Raises TypeError unless `a` fits the row of the native at `index`.
pub fn check(vm: *Vm, index: u32, a: natives.Args) Err!void {
    assert(index < row_of.len);
    const row = row_of[index] orelse return;
    if (a.names.len != 0) return vm.typeError("{s}() takes no keyword arguments", .{row.name});
    if (a.count() != row.args.len) {
        const fmt = "{s}() takes {d} arguments ({d} given)";
        return vm.typeError(fmt, .{ row.name, row.args.len, a.count() });
    }
    for (row.args, 0..) |kind, i| {
        if (kind.holds(vm, a.at(i))) continue;
        const shown = object.typeName(vm, a.at(i));
        return vm.typeError("{s}() argument {d} must not be {s}", .{ row.name, i + 1, shown });
    }
}
