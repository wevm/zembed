//! A Code Mode cell: JavaScript the model writes, run on vendored quickjs-ng
//! (`vendor/quickjs-ng`, pinned in `oracle.lock`). A cell's nested tool calls suspend it: the
//! host reads them from the report after `start` or `resolve`, runs each, and settles it with
//! `resolve`, so the same code runs in `qjs-cell` and in a wasm build, with no thread
//! and no callback into the host.
//!
//! Semantics: nested tools on the global `tools` object, `text(value)` appends a text item with
//! non-strings stringified by `JSON.stringify`, and `exit()` ends the cell successfully without
//! running an enclosing `catch` or `finally`. Error and stack texts are quickjs-ng's. `store`,
//! `load`, `image`, and `yield_control` follow Codex CLI's runtime at openai/codex `c376cf73`
//! (`codex-rs/code-mode-runtime/src/runtime/callbacks.rs` and `value.rs`), with Codex's error
//! texts: a store is a JSON copy, `load` returns a fresh one, and `image` takes a data URL, an
//! `{ image_url, detail }` object, or an MCP image block, with detail `high` by default. A failed
//! cell's report keeps its output and writes. A `setTimeout` timer travels as a call marked
//! `timer` whose input is its delay, so the host waits and settles it, and the settle runs the
//! callback. `clearTimeout` reports the call as `cleared`, and its settle runs nothing.
//! `ALL_TOOLS` holds the entries the context names, which the engine fills with the MCP tools it
//! defers from `exec`'s description. `notify` is not served yet.
//!
//! Limits: a cell's heap is capped at `Limits.memory_bytes`, and its run at
//! `Limits.max_checks` calls of quickjs's interrupt handler, after which it fails with
//! `the cell ran past its step budget`.

const std = @import("std");

const ZcCell = opaque {};
extern fn zc_cell_new(memory_limit: usize, max_checks: u64) ?*ZcCell;
extern fn zc_cell_free(cell: *ZcCell) void;
extern fn zc_cell_start(
    cell: *ZcCell,
    prelude: [*]const u8,
    prelude_len: usize,
    context: [*]const u8,
    context_len: usize,
    source: [*]const u8,
    source_len: usize,
) c_int;
extern fn zc_cell_resolve(
    cell: *ZcCell,
    id: u32,
    json: [*]const u8,
    json_len: usize,
    failed: c_int,
) c_int;
extern fn zc_cell_report(cell: *const ZcCell, len: *usize) ?[*]const u8;

const prelude = @embedFile("prelude.js");

pub const Limits = struct {
    /// The cell's heap, in bytes, 64 MiB by default, as TypeScript's `codeMode({ memoryBytes })`.
    memory_bytes: u64 = 64 << 20,
    /// Interrupt handler calls before the cell fails, 1,000,000 by default, or 0 for no budget.
    /// quickjs-ng calls the handler about every 10,000 bytecode operations, so the default
    /// stops a cell that never yields after 20 s (`for (;;) {}`) to 85 s (`while (true) i++`)
    /// on a ReleaseSafe `qjs-cell` on one x86_64 core. A nested call's wait costs no checks. Codex
    /// CLI runs a cell on its own
    /// thread and stops one only on `wait`'s `terminate`, and a cell here holds its host's
    /// thread, so the budget bounds it instead.
    max_checks: u64 = 1_000_000,
};

pub const State = enum(c_int) {
    /// The cell waits on the nested calls in its reports.
    waiting = 0,
    /// The module finished, or `exit()` ran.
    done = 1,
    /// The cell threw or ran out of memory or steps.
    failed = 2,
};

pub const Error = error{ OutOfMemory, UnknownCall };

/// A context with no stored values and room for 1 MiB of them.
pub const empty_context = "{\"stored\":[],\"room\":1048576}";

pub const Cell = struct {
    handle: *ZcCell,
    limits: Limits,

    pub fn open(limits: Limits) Error!Cell {
        // Every value fits the C `size_t`: `zc-cell` runs on 64-bit targets, and `zcc_open`
        // takes a wasm32 `u32`.
        const handle = zc_cell_new(
            @intCast(limits.memory_bytes),
            limits.max_checks,
        ) orelse return error.OutOfMemory;
        return .{ .handle = handle, .limits = limits };
    }

    /// Makes the cell a fresh one with the same limits. quickjs-ng builds each runtime anew,
    /// so this opens another and frees the old one. On failure the cell stays as it was.
    pub fn recycle(cell: *Cell) Error!void {
        const next = try open(cell.limits);
        zc_cell_free(cell.handle);
        cell.* = next;
    }

    pub fn close(cell: *Cell) void {
        zc_cell_free(cell.handle);
        cell.* = undefined;
    }

    /// Runs `source` as an async module until it finishes or waits on nested calls. `context` is
    /// the engine's JSON for the cell (`empty_context` for none): `stored`, the session's stored
    /// values as `{"key","value"}` with each value as JSON text, and `room`, how many more
    /// UTF-16 code units of keys and values `store` may add.
    pub fn start(cell: *Cell, context: []const u8, source: []const u8) State {
        return @fromBackingInt(
            @intCast(
                zc_cell_start(
                    cell.handle,
                    prelude.ptr,
                    prelude.len,
                    context.ptr,
                    context.len,
                    source.ptr,
                    source.len,
                ),
            ),
        );
    }

    /// Settles nested call `id` with the JSON value `json`, as a rejection whose message is the
    /// value's text when `failed`, and runs the cell until it finishes or waits again.
    pub fn resolve(cell: *Cell, id: u32, json: []const u8, failed: bool) Error!State {
        const state = zc_cell_resolve(cell.handle, id, json.ptr, json.len, @intFromBool(failed));
        if (state < 0) return error.UnknownCall;
        return @fromBackingInt(@intCast(state));
    }

    /// JSON of the last `start` or `resolve`: `{"calls":[{"id","input","tool"}],"output":[...]}`,
    /// each call's input as JSON text,
    /// with the calls and output since the previous report, or `{"error":"..."}` for a failed cell.
    /// Owned by the cell and valid until its next call. Empty when quickjs could not allocate it.
    pub fn report(cell: *const Cell) []const u8 {
        var len: usize = 0;
        const ptr = zc_cell_report(cell.handle, &len) orelse return "";
        // The C side, `cell.c`, writes each report as one JSON object.
        std.debug.assert(len >= 2);
        std.debug.assert(ptr[0] == '{');
        std.debug.assert(ptr[len - 1] == '}');
        return ptr[0..len];
    }
};
