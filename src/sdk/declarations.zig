//! TypeScript declarations of a runtime's tools, from each action's JSON Schema. Every SDK shares
//! this renderer: Zig calls `write`, and the others call `writeJson` through the core's
//! `zembed_runtime_declarations`.
//!
//! `write` declares the granted tools as one `declare const tools` in registration order: `js`,
//! `fs`, then each custom tool. An action's description becomes its doc comment. Its input is
//! its schema as `typeOf` renders it, or an optional `unknown` without a schema. An action
//! returns `Promise<unknown>`, or `unknown` in a synchronous tool, since no tool declares an
//! output schema. A `net` grant declares the guest's `fetch` after `tools`, with its hosts. A
//! `search` grant declares `search` last in `tools`, and again as a global function.
//! The declarations describe the tools to a model and to a type checker the host runs. Cells
//! erase types and never check them.
//!
//! `typeOf` renders a schema as Codex CLI renders a nested tool's arguments
//! (`render_json_schema_to_typescript` in `codex-rs/code-mode-protocol/src/json_schema_types.rs`
//! at openai/codex `rust-v0.174.0`):
//! - It renders `const`, `enum`, `anyOf`, `oneOf`, `allOf`, `type`, objects with their
//!   properties in name order, arrays, and local `$ref`s, with each property's description as
//!   `//` lines when any property has one.
//! - A local `$ref` expands at most twice on one path and 32 times in all, and one under a
//!   nested `$id` stays `unknown`.
//! - A type longer than 16,000 bytes, or one whose rendering passes four times that, is
//!   `unknown`.
//!
//! Differences from Codex: numbers in `const` and `enum` print as the schema wrote them, where
//! serde prints its parsed value. Description lines trim ASCII whitespace, where Rust trims
//! Unicode whitespace. A schema with more than 127 nested arrays and objects is refused, as
//! serde_json's default recursion limit refuses it. The renderer's functions call each other
//! once per nesting level, so that limit and the `$ref` budgets bound their depth.
//!
//! Pure: every function allocates from the caller's arena and returns slices into it.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The most bytes a rendered type keeps (`DEFAULT_INPUT_SCHEMA_MAX_BYTES`).
const max_bytes = 16_000;
/// Expansions of one local `$ref` on one path, and of all local `$ref`s in one rendering.
const max_ref_path = 2;
const max_ref_total = 32;
/// serde_json's `RECURSION_LIMIT`, which allows 127 nested arrays and objects.
const max_depth = 128;

pub const Error = error{ OutOfMemory, InvalidSchema };

/// One action of a custom tool.
pub const Action = struct {
    name: []const u8,
    /// The doc comment above the action. Empty text writes none.
    description: []const u8 = "",
    /// The input's JSON Schema as JSON text. Null declares an optional `unknown` input.
    schema: ?[]const u8 = null,
};

/// A custom tool and its actions in registration order.
pub const Tool = struct {
    name: []const u8,
    /// Its actions return their values at once instead of promises.
    sync: bool = false,
    actions: []const Action,
};

/// What a runtime or a view grants. `writeJson` reads a JSON document with these fields.
pub const Grants = struct {
    js: bool = false,
    py: bool = false,
    sh: bool = false,
    fs: bool = false,
    /// The hosts guest `fetch` reaches, or null without `net`.
    net: ?[]const []const u8 = null,
    /// Guests call `search` (`search.zig`).
    search: bool = false,
    tools: []const Tool = &.{},
};

/// The declaration of `grants`. `error.InvalidSchema` reports a schema that is not JSON.
pub fn write(arena: Allocator, grants: Grants) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "declare const tools: {");
    if (grants.js or grants.py or grants.sh or grants.fs or grants.search or grants.tools.len > 0)
        try out.append(arena, '\n');
    if (grants.js) try out.appendSlice(arena, js_declaration);
    if (grants.py) try out.appendSlice(arena, py_declaration);
    if (grants.sh) try out.appendSlice(arena, sh_declaration);
    if (grants.fs) try out.appendSlice(arena, fs_declaration);
    for (grants.tools) |tool| try appendTool(arena, &out, tool);
    if (grants.search) try out.appendSlice(arena, search_member);
    try out.appendSlice(arena, "};\n");
    if (grants.search) try out.appendSlice(arena, search_global);
    if (grants.net) |hosts| {
        try out.appendSlice(arena, "/** Reaches ");
        if (hosts.len == 0) try out.appendSlice(arena, "no host");
        for (hosts, 0..) |host, i| {
            assert(host.len > 0);
            try out.appendSlice(arena, if (i == 0) "only " else ", ");
            try out.appendSlice(arena, host);
        }
        try out.appendSlice(arena, " over HTTPS. */\n" ++ fetch_declaration);
    }
    assert(std.mem.endsWith(u8, out.items, ";\n"));
    return out.items;
}

/// The declaration of the JSON document `document`, whose fields are those of `Grants`, with
/// each schema as a JSON string. `error.InvalidSchema` reports any other document.
pub fn writeJson(arena: Allocator, document: []const u8) Error![]const u8 {
    const root = try parse(arena, document);
    if (root != .object) return error.InvalidSchema;
    const listed = try arrayOf(root, "tools");
    const tools = try arena.alloc(Tool, listed.len);
    for (listed, tools) |item, *tool| {
        const entries = try arrayOf(item, "actions");
        const actions = try arena.alloc(Action, entries.len);
        for (entries, actions) |entry, *action| action.* = .{
            .name = try nameOf(entry),
            .description = try stringOf(entry, "description") orelse "",
            .schema = try stringOf(entry, "schema"),
        };
        tool.* = .{ .name = try nameOf(item), .sync = try boolOf(item, "sync"), .actions = actions };
        if (actions.len == 0) return error.InvalidSchema;
    }
    const net: ?[]const []const u8 = if (root.get("net")) |hosts| hosts: {
        if (hosts == .null) break :hosts null;
        if (hosts != .array) return error.InvalidSchema;
        const names = try arena.alloc([]const u8, hosts.array.len);
        for (hosts.array, names) |host, *name| {
            if (host != .string or host.string.len == 0) return error.InvalidSchema;
            name.* = host.string;
        }
        break :hosts names;
    } else null;
    return write(arena, .{
        .js = try boolOf(root, "js"),
        .py = try boolOf(root, "py"),
        .sh = try boolOf(root, "sh"),
        .fs = try boolOf(root, "fs"),
        .net = net,
        .search = try boolOf(root, "search"),
        .tools = tools,
    });
}

fn boolOf(object: Node, key: []const u8) Error!bool {
    const value = object.get(key) orelse return false;
    return if (value == .bool) value.bool else error.InvalidSchema;
}

/// The string at `key`, null when it is absent or null.
fn stringOf(object: Node, key: []const u8) Error!?[]const u8 {
    if (object != .object) return error.InvalidSchema;
    const value = object.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .string => |text| text,
        else => error.InvalidSchema,
    };
}

fn nameOf(object: Node) Error![]const u8 {
    const name = try stringOf(object, "name") orelse return error.InvalidSchema;
    return if (name.len == 0) error.InvalidSchema else name;
}

fn arrayOf(object: Node, key: []const u8) Error![]const Node {
    if (object != .object) return error.InvalidSchema;
    const value = object.get(key) orelse return &.{};
    return if (value == .array) value.array else error.InvalidSchema;
}

/// The input schema `schema` as a TypeScript type, as Codex renders a tool's arguments.
pub fn typeOf(arena: Allocator, schema: []const u8) Error![]const u8 {
    const root = try parse(arena, schema);
    var renderer: Renderer = .{ .arena = arena, .root = root };
    const rendered = try renderer.render(root);
    assert(rendered.len > 0);
    return if (rendered.len > max_bytes) Renderer.unknown else rendered;
}

/// Refuses JSON text that `typeOf` refuses, without rendering it.
pub fn validate(arena: Allocator, schema: []const u8) Error!void {
    _ = try parse(arena, schema);
}

fn appendTool(arena: Allocator, out: *std.ArrayList(u8), tool: Tool) Error!void {
    assert(tool.name.len > 0);
    assert(tool.actions.len > 0);
    try out.appendSlice(arena, try cat(arena, &.{ "  ", tool.name, ": {\n" }));
    for (tool.actions) |action| {
        assert(action.name.len > 0);
        try appendComment(arena, out, action.description);
        try out.appendSlice(arena, try cat(arena, &.{ "    ", action.name, "(" }));
        if (action.schema) |schema| {
            // A multi-line type nests under the action, as its own lines nest under `{`.
            const rendered = try typeOf(arena, schema);
            try out.appendSlice(arena, "input: ");
            var lines = std.mem.splitScalar(u8, rendered, '\n');
            try out.appendSlice(arena, lines.first());
            while (lines.next()) |line| try out.appendSlice(arena, try cat(arena, &.{ "\n    ", line }));
        } else try out.appendSlice(arena, "input?: unknown");
        try out.appendSlice(arena, if (tool.sync) "): unknown;\n" else "): Promise<unknown>;\n");
    }
    try out.appendSlice(arena, "  };\n");
}

/// A doc comment of `text` at an action's indent, with `*/` broken so the comment stays open.
fn appendComment(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (trimmed.len == 0) return;
    const escaped = try std.mem.replaceOwned(u8, arena, trimmed, "*/", "*\\/");
    assert(escaped.len >= trimmed.len);
    if (std.mem.findScalar(u8, escaped, '\n') == null)
        return out.appendSlice(arena, try cat(arena, &.{ "    /** ", escaped, " */\n" }));
    try out.appendSlice(arena, "    /**\n");
    var lines = std.mem.splitScalar(u8, escaped, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, &std.ascii.whitespace);
        try out.appendSlice(arena, if (line.len == 0) "     *\n" else try cat(
            arena,
            &.{ "     * ", line, "\n" },
        ));
    }
    try out.appendSlice(arena, "     */\n");
}

/// `tools.js` as `js.exec` accepts its request and replies (`Outcome.write` in root.zig).
const js_declaration =
    \\  js: {
    \\    /** Runs `source` in a child with fresh globals and the caller's tools. */
    \\    exec(source: string, options?: {
    \\      bytes?: { [name: string]: Uint8Array };
    \\      context?: unknown;
    \\      limits?: { fuel?: number; memoryBytes?: number };
    \\      /** A subset of the caller's tools. It needs "js" to run. */
    \\      tools?: string[];
    \\    }): Promise<{
    \\      logs: { level: "debug" | "error" | "info" | "log" | "warn"; text: string }[];
    \\      output: (
    \\        | { dataUrl: string; type: "audio" }
    \\        | { dataUrl: string; detail: string; type: "image" }
    \\        | { text: string; type: "text" }
    \\      )[];
    \\      stored: { [key: string]: unknown };
    \\    } & (
    \\      | { status: "cancelled" }
    \\      | { status: "ok"; value?: unknown }
    \\      | { error: { message: string; stack?: string }; status: "failed" }
    \\      | { status: "denied"; tool: string }
    \\      | { limit: "fuel" | "memoryBytes" | "operations" | "outputBytes"; status: "limited" }
    \\    )>;
    \\  };
    \\
;

const sh_declaration =
    \\  sh: {
    \\    /**
    \\     * Runs `source` as `sh -c` runs it. A command named as a tool, such as `market.price ACME`,
    \\     * calls it with JSON or text. A manual cell yields unknown commands to next().
    \\     */
    \\    exec(source: string): Promise<{
    \\      exitCode: number;
    \\      stderr: string;
    \\      stdout: string;
    \\    }>;
    \\  };
    \\
;

/// `tools.py` as `py.exec` accepts its request and replies (`Job.python` in root.zig).
const py_declaration =
    \\  py: {
    \\    /**
    \\     * Runs `source` as `python -c` runs it, on the caller's files. It calls the same `tools`,
    \\     * as `tools.market.price("ACME")`.
    \\     */
    \\    exec(source: string, options?: { argv?: string[]; stdin?: string }): Promise<{
    \\      exitCode: number;
    \\      stderr: string;
    \\      stdout: string;
    \\    }>;
    \\  };
    \\
;

/// `tools.fs` with the positional forms prelude.js translates, and the actions every host
/// answers. The TypeScript host has no `rmdir`, so `rm` stands for it.
const fs_declaration =
    \\  fs: {
    \\    /** Resolves when `path` exists and the read roots grant it. */
    \\    access(path: string): Promise<void>;
    \\    appendFile(path: string, data: string | Uint8Array): Promise<void>;
    \\    /** Replaces the permission bits, such as `0o755`. */
    \\    chmod(path: string, mode: number): Promise<void>;
    \\    chown(path: string, uid: number, gid: number): Promise<void>;
    \\    copyFile(path: string, dest: string, options?: { exclusive?: boolean }): Promise<void>;
    \\    cp(path: string, dest: string, options?: { force?: boolean; recursive?: boolean }): Promise<void>;
    \\    /** Replaces `oldText` in the version of the file that `readText` returned. */
    \\    edit(file: { endByte: number; path: string; startByte: number; version: string; whole: boolean }, change: {
    \\      newText: string;
    \\      oldText: string;
    \\      replaceAll?: boolean;
    \\    }): Promise<{ status: "ambiguous" | "committed" | "conflict" | "no-match" }>;
    \\    /** Lists the paths that match `pattern`. */
    \\    glob(pattern: string): Promise<string[]>;
    \\    /** Adds the name `dest` for the file at `path`. */
    \\    link(path: string, dest: string): Promise<void>;
    \\    /** Describes a final symbolic link itself. */
    \\    lstat(path: string): Promise<{
    \\      atimeMs: number;
    \\      birthtimeMs: number;
    \\      ctimeMs: number;
    \\      gid: number;
    \\      mode: number;
    \\      mtimeMs: number;
    \\      nlink: number;
    \\      size: number;
    \\      type: "directory" | "file" | "symlink";
    \\      uid: number;
    \\    }>;
    \\    /** Sets the times of a symbolic link itself, in seconds since the Unix epoch. */
    \\    lutimes(path: string, atime: number, mtime: number): Promise<void>;
    \\    mkdir(path: string, options?: { recursive?: boolean }): Promise<void>;
    \\    mkdtemp(prefix: string): Promise<string>;
    \\    readdir(path: string): Promise<string[]>;
    \\    readdir(path: string, options: { withFileTypes: true }): Promise<{ name: string; type: "directory" | "file" | "symlink" }[]>;
    \\    readFile(path: string, encoding: "utf-8" | "utf8"): Promise<string>;
    \\    readFile(path: string, encoding?: "buffer"): Promise<Uint8Array>;
    \\    readlink(path: string): Promise<string>;
    \\    /** Reads lines from `startLine`, counting from 1, with the file's version for `edit`. */
    \\    readText(path: string, options?: { lineCount?: number; startLine?: number }): Promise<{
    \\      file: { endByte: number; path: string; startByte: number; version: string; whole: boolean };
    \\      lineCount: number;
    \\      startLine: number;
    \\      text: string;
    \\      truncated: boolean;
    \\    }>;
    \\    realpath(path: string): Promise<string>;
    \\    rename(path: string, dest: string): Promise<void>;
    \\    rm(path: string, options?: { force?: boolean; recursive?: boolean }): Promise<void>;
    \\    /** Follows every symbolic link. Times count milliseconds since the Unix epoch. */
    \\    stat(path: string): Promise<{
    \\      atimeMs: number;
    \\      birthtimeMs: number;
    \\      ctimeMs: number;
    \\      gid: number;
    \\      mode: number;
    \\      mtimeMs: number;
    \\      nlink: number;
    \\      size: number;
    \\      type: "directory" | "file" | "symlink";
    \\      uid: number;
    \\    }>;
    \\    /** Creates a symbolic link at `path` that points to `target`. */
    \\    symlink(target: string, path: string): Promise<void>;
    \\    truncate(path: string, length?: number): Promise<void>;
    \\    unlink(path: string): Promise<void>;
    \\    /** Sets the access and modification times in seconds since the Unix epoch. */
    \\    utimes(path: string, atime: number, mtime: number): Promise<void>;
    \\    writeFile(path: string, data: string | Uint8Array, options?: {
    \\      flag?: "a" | "a+" | "ax" | "ax+" | "w" | "w+" | "wx" | "wx+";
    \\      mode?: "create" | "replace" | "upsert";
    \\    }): Promise<void>;
    \\    /** Writes a path, or the version of a file that `readText` returned. */
    \\    writeText(target: string | { endByte: number; path: string; startByte: number; version: string; whole: boolean }, text: string): Promise<{
    \\      status: "ambiguous" | "committed" | "conflict" | "no-match";
    \\    }>;
    \\  };
    \\
;

/// `search` as a member of `tools`, and as a global function, with properties in name order
/// as `typeOf` writes them.
const search_member =
    \\  /** Finds tool actions by words, a `tools.<tool>.<action>` path, or a tool's `namespace`. */
    \\  search(query: string | {
    \\    limit?: number;
    \\    namespace?: string;
    \\    offset?: number;
    \\    query?: string;
    \\  }): Promise<{
    \\    items: { description: string; path: string; signature: string; }[];
    \\    next: { offset: number; } | null;
    \\    remaining: number;
    \\  }>;
    \\
;
const search_global =
    \\/** Finds tool actions by words, a `tools.<tool>.<action>` path, or a tool's `namespace`. */
    \\declare function search(query: string | {
    \\  limit?: number;
    \\  namespace?: string;
    \\  offset?: number;
    \\  query?: string;
    \\}): Promise<{
    \\  items: { description: string; path: string; signature: string; }[];
    \\  next: { offset: number; } | null;
    \\  remaining: number;
    \\}>;
    \\
;

const fetch_declaration =
    \\declare function fetch(input: string | URL | Request, init?: RequestInit): Promise<Response>;
    \\
;

/// A JSON value whose strings and numbers are slices of the schema or the arena.
pub const Node = union(enum) {
    null,
    bool: bool,
    number: []const u8,
    string: []const u8,
    array: []const Node,
    object: []const Member,

    const Member = struct { key: []const u8, value: Node };

    /// The value of `key`, the last one when the object repeats it, as serde keeps.
    pub fn get(n: Node, key: []const u8) ?Node {
        if (n != .object) return null;
        var i = n.object.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, n.object[i].key, key)) return n.object[i].value;
        }
        return null;
    }

    fn has(n: Node, key: []const u8) bool {
        return n.get(key) != null;
    }
};

/// An array or object still open in `parse`, with the key of an object's next value.
const Open = struct {
    items: std.ArrayList(Node) = .empty,
    members: std.ArrayList(Node.Member) = .empty,
    object: bool,
    key: ?[]const u8 = null,
};

/// The JSON text `bytes` as a tree, with an explicit stack of open containers.
pub fn parse(arena: Allocator, bytes: []const u8) Error!Node {
    var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
    var open: std.ArrayList(Open) = .empty;
    while (true) {
        const token = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidSchema,
        };
        const value: Node = switch (token) {
            .object_begin, .array_begin => {
                if (open.items.len + 1 >= max_depth) return error.InvalidSchema;
                try open.append(arena, .{ .object = token == .object_begin });
                continue;
            },
            .object_end => .{ .object = open.pop().?.members.items },
            .array_end => .{ .array = open.pop().?.items.items },
            .string, .allocated_string => |text| .{ .string = text },
            .number, .allocated_number => |text| .{ .number = text },
            .true => .{ .bool = true },
            .false => .{ .bool = false },
            .null => .null,
            else => return error.InvalidSchema,
        };
        // The scanner checks the grammar, so a string in key position is a key.
        const top = if (open.items.len > 0) &open.items[open.items.len - 1] else {
            const end = scanner.next() catch return error.InvalidSchema;
            if (end != .end_of_document) return error.InvalidSchema;
            return value;
        };
        if (!top.object) {
            try top.items.append(arena, value);
        } else if (top.key) |key| {
            try top.members.append(arena, .{ .key = key, .value = value });
            top.key = null;
        } else {
            assert(value == .string);
            top.key = value.string;
        }
    }
}

fn isIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, i| {
        const valid = c == '_' or c == '$' or
            (if (i == 0) std.ascii.isAlphabetic(c) else std.ascii.isAlphanumeric(c));
        if (!valid) return false;
    }
    return true;
}

/// `JsonSchemaTypeRenderer`. Every rendering returns `unknown` once the work budget is spent.
const Renderer = struct {
    arena: Allocator,
    root: Node,
    /// Nested `$id` resources on the current path, at most `max_depth`.
    nested_resources: u32 = 0,
    /// Local `$ref` pointers being expanded, with their depth on the current path, at most
    /// `max_ref_path`.
    active: std.ArrayList(Expansion) = .empty,
    refs_left: u32 = max_ref_total,
    work_left: u32 = max_bytes * 4,
    exhausted: bool = false,

    const Expansion = struct { pointer: []const u8, depth: u32 };
    const unknown = "unknown";

    fn render(r: *Renderer, schema: Node) Error![]const u8 {
        if (r.exhausted) return unknown;
        // A nested `$id` starts a schema resource, whose fragment refs are not the root's.
        // The root is the one object whose keys live where the root's do.
        const root = r.root == .object and schema == .object and
            schema.object.ptr == r.root.object.ptr;
        const enters = schema.has("$id") and !root;
        if (enters) r.nested_resources += 1;
        const rendered: []const u8 = switch (schema) {
            .bool => |b| if (b) unknown else "never",
            .object => try r.renderMap(schema),
            else => unknown,
        };
        if (enters) r.nested_resources -= 1;
        return if (r.consume(rendered.len)) rendered else unknown;
    }

    fn consume(r: *Renderer, bytes: u64) bool {
        if (bytes > r.work_left) {
            r.exhausted = true;
            return false;
        }
        const before = r.work_left;
        // The check above bounds `bytes` by `work_left`, a `u32`.
        r.work_left -= @intCast(bytes);
        assert(r.work_left <= before);
        assert(before - r.work_left == bytes);
        return true;
    }

    /// The items of the array `map` holds at `key`, or null when it holds no nonempty array.
    fn listed(map: Node, key: []const u8) ?[]const Node {
        const value = map.get(key) orelse return null;
        if (value != .array or value.array.len == 0) return null;
        return value.array;
    }

    fn renderMap(r: *Renderer, map: Node) Error![]const u8 {
        assert(map == .object);
        if (r.exhausted) return unknown;
        if (map.has("$ref")) return r.renderRef(map);
        if (map.get("const")) |value| return r.literal(value);
        if (listed(map, "enum")) |values| return r.join(map, values, .literal);
        if (listed(map, "anyOf")) |variants| return r.join(map, variants, .schema);
        if (listed(map, "oneOf")) |variants| return r.join(map, variants, .schema);
        if (listed(map, "allOf")) |variants| return r.join(map, variants, .intersection);
        if (map.get("type")) |schema_type| switch (schema_type) {
            .array => |types| {
                const text = try r.join(map, types, .type_name);
                if (text.len > 0) return text;
            },
            .string => |t| return r.renderType(map, t),
            else => {},
        };
        if (map.has("properties") or map.has("additionalProperties") or map.has("required"))
            return r.renderObject(map);
        if (map.has("items") or map.has("prefixItems")) return r.renderArray(map);
        return unknown;
    }

    const How = enum { literal, schema, intersection, type_name };

    /// Renders each item as `how` names and joins them: ` & ` for an intersection, whose
    /// unions are parenthesized, and ` | ` otherwise. Type names that are not strings are skipped.
    fn join(r: *Renderer, map: Node, items: []const Node, how: How) Error![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (r.exhausted) return unknown;
            const text = switch (how) {
                .literal => try r.literal(item),
                .schema, .intersection => try r.render(item),
                .type_name => if (item == .string) try r.renderType(map, item.string) else continue,
            };
            if (how == .literal and (r.exhausted or !r.consume(text.len))) return unknown;
            const grouped = how == .intersection and std.mem.find(u8, text, " | ") != null;
            try parts.append(r.arena, if (grouped) try cat(r.arena, &.{ "(", text, ")" }) else text);
        }
        assert(parts.items.len <= items.len);
        return std.mem.join(r.arena, if (how == .intersection) " & " else " | ", parts.items);
    }

    fn renderRef(r: *Renderer, map: Node) Error![]const u8 {
        const referenced = try r.expand(map.get("$ref").?);
        if (r.exhausted) return unknown;
        var siblings: std.ArrayList(Node.Member) = .empty;
        var renderable = false;
        for (map.object) |member| {
            if (oneOf(member.key, &.{ "$ref", "$defs", "definitions" })) continue;
            try siblings.append(r.arena, member);
            renderable = renderable or oneOf(member.key, &.{
                "const",      "enum",                 "anyOf",    "oneOf", "allOf",       "type",
                "properties", "additionalProperties", "required", "items", "prefixItems",
            });
        }
        if (!renderable) return referenced;
        const sibling = try r.renderMap(.{ .object = siblings.items });
        if (std.mem.eql(u8, referenced, unknown)) return sibling;
        if (std.mem.eql(u8, sibling, unknown)) return referenced;
        return cat(r.arena, &.{ "(", referenced, ") & (", sibling, ")" });
    }

    /// The target of the local `$ref` `reference`, or `unknown` past the budgets.
    fn expand(r: *Renderer, reference: Node) Error![]const u8 {
        if (r.nested_resources > 0) return unknown;
        if (reference != .string) return unknown;
        const pointer = try localPointer(r.arena, reference.string) orelse return unknown;
        // The innermost expansion of `pointer` holds its depth on this path.
        var depth: u32 = 0;
        var i = r.active.items.len;
        while (i > 0) {
            i -= 1;
            const a = r.active.items[i];
            if (std.mem.eql(u8, a.pointer, pointer)) {
                depth = a.depth;
                break;
            }
        }
        if (depth >= max_ref_path or r.refs_left == 0) return unknown;
        const target = resolve(r.root, pointer) orelse return unknown;
        r.refs_left -= 1;
        assert(depth + 1 <= max_ref_path);
        try r.active.append(r.arena, .{ .pointer = pointer, .depth = depth + 1 });
        const rendered = try r.render(target);
        _ = r.active.pop();
        return rendered;
    }

    fn renderType(r: *Renderer, map: Node, name: []const u8) Error![]const u8 {
        if (std.mem.eql(u8, name, "string")) return "string";
        if (std.mem.eql(u8, name, "number") or std.mem.eql(u8, name, "integer")) return "number";
        if (std.mem.eql(u8, name, "boolean")) return "boolean";
        if (std.mem.eql(u8, name, "null")) return "null";
        if (std.mem.eql(u8, name, "array")) return r.renderArray(map);
        if (std.mem.eql(u8, name, "object")) return r.renderObject(map);
        return unknown;
    }

    fn renderArray(r: *Renderer, map: Node) Error![]const u8 {
        if (map.get("items")) |items| {
            const item = try r.render(items);
            if (r.exhausted) return unknown;
            return cat(r.arena, &.{ "Array<", item, ">" });
        }
        const items = listed(map, "prefixItems") orelse return "unknown[]";
        var parts: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (r.exhausted) return unknown;
            try parts.append(r.arena, try r.render(item));
        }
        assert(parts.items.len == items.len);
        return cat(r.arena, &.{ "[", try std.mem.join(r.arena, ", ", parts.items), "]" });
    }

    /// The properties of `map` in name order, as Codex sorts its map's entries, each name once
    /// with its last value, as a map keeps it.
    fn properties(r: *Renderer, map: Node) Error![]Node.Member {
        const object = map.get("properties") orelse return &.{};
        if (object != .object) return &.{};
        var kept: std.ArrayList(Node.Member) = .empty;
        for (object.object) |member| {
            const seen = for (kept.items) |p| {
                if (std.mem.eql(u8, p.key, member.key)) break true;
            } else false;
            if (!seen) try kept.append(r.arena, .{
                .key = member.key,
                .value = object.get(member.key).?,
            });
        }
        std.sort.insertion(Node.Member, kept.items, {}, struct {
            fn less(_: void, a: Node.Member, b: Node.Member) bool {
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.less);
        assert(kept.items.len <= object.object.len);
        return kept.items;
    }

    fn renderObject(r: *Renderer, map: Node) Error![]const u8 {
        const required: []const Node = if (map.get("required")) |q|
            (if (q == .array) q.array else &.{})
        else
            &.{};
        const members = try r.properties(map);
        const described = for (members) |member| {
            const d = member.value.get("description") orelse continue;
            if (d == .string and d.string.len > 0) break true;
        } else false;
        var lines: std.ArrayList([]const u8) = .empty;
        const prefix = if (described) "  " else "";
        if (described and !try r.line(&lines, "{")) return unknown;
        for (members) |member| {
            if (!try r.property(&lines, member, required, described)) return unknown;
        }
        if (map.get("additionalProperties")) |additional| {
            const property_type: ?[]const u8 = switch (additional) {
                .bool => |b| if (b) unknown else null,
                else => try r.render(additional),
            };
            if (property_type) |t| {
                const text = try cat(r.arena, &.{ prefix, "[key: string]: ", t, ";" });
                if (!try r.line(&lines, text)) return unknown;
            }
        } else if (members.len == 0) {
            const text = try cat(r.arena, &.{ prefix, "[key: string]: unknown;" });
            if (!try r.line(&lines, text)) return unknown;
        }
        if (described) {
            if (!try r.line(&lines, "}")) return unknown;
            return std.mem.join(r.arena, "\n", lines.items);
        }
        if (lines.items.len == 0) return "{}";
        return cat(r.arena, &.{ "{ ", try std.mem.join(r.arena, " ", lines.items), " }" });
    }

    /// Appends `member`'s description lines and its line, or returns false once the work
    /// budget is spent.
    fn property(
        r: *Renderer,
        lines: *std.ArrayList([]const u8),
        member: Node.Member,
        required: []const Node,
        described: bool,
    ) Error!bool {
        const name = member.key;
        const value = member.value;
        if (described) if (value.get("description")) |d| if (d == .string) {
            var it = std.mem.splitScalar(u8, d.string, '\n');
            while (it.next()) |raw| {
                const text = std.mem.trim(u8, raw, &std.ascii.whitespace);
                if (text.len == 0) continue;
                if (text.len + 5 > r.work_left) return false;
                if (!try r.line(lines, try cat(r.arena, &.{ "  // ", text }))) return false;
            }
        };
        if (name.len > r.work_left) {
            r.exhausted = true;
            return false;
        }
        const optional = for (required) |q| {
            if (q == .string and std.mem.eql(u8, q.string, name)) break "";
        } else "?";
        const shown = if (isIdentifier(name)) name else try stringLiteral(r.arena, name);
        const property_type = try r.render(value);
        if (r.exhausted) return false;
        const prefix = if (described) "  " else "";
        return r.line(lines, try cat(r.arena, &.{ prefix, shown, optional, ": ", property_type, ";" }));
    }

    fn line(r: *Renderer, lines: *std.ArrayList([]const u8), text: []const u8) Error!bool {
        if (!r.consume(text.len)) return false;
        try lines.append(r.arena, text);
        return true;
    }

    /// A `const` or `enum` value as JSON, or `unknown` once its size passes the work budget.
    fn literal(r: *Renderer, value: Node) Error![]const u8 {
        if (literalBound(value) > r.work_left) {
            r.exhausted = true;
            return unknown;
        }
        var out: std.ArrayList(u8) = .empty;
        try appendLiteral(r.arena, &out, value);
        assert(out.items.len <= literalBound(value));
        return out.items;
    }
};

fn oneOf(key: []const u8, keys: []const []const u8) bool {
    for (keys) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

fn cat(arena: Allocator, parts: []const []const u8) error{OutOfMemory}![]u8 {
    return std.mem.concat(arena, u8, parts);
}

/// An array or object of a literal, with the items `literalBound` or `appendLiteral` has left.
const Pending = struct {
    items: []const Node = &.{},
    members: []const Node.Member = &.{},
    object: bool,
    started: bool = false,
};

/// `json_literal_serialization_upper_bound`.
fn literalBound(value: Node) u64 {
    var open: [max_depth]Pending = undefined;
    var depth: u32 = 0;
    var size: u64 = 0;
    var next: ?Node = value;
    while (true) {
        if (next) |node| {
            next = null;
            switch (node) {
                .null, .bool => size +|= 5,
                .number => |s| size +|= s.len,
                .string => |s| size +|= @as(u64, s.len) *| 6 +| 2,
                .array, .object => {
                    // `parse` refuses deeper JSON, so a literal never passes the bound.
                    assert(depth < max_depth);
                    size +|= 2;
                    open[depth] = if (node == .array)
                        .{ .items = node.array, .object = false }
                    else
                        .{ .members = node.object, .object = true };
                    depth += 1;
                },
            }
        }
        if (depth == 0) return size;
        const top = &open[depth - 1];
        if (!top.object and top.items.len > 0) {
            size +|= 1;
            next = top.items[0];
            top.items = top.items[1..];
        } else if (top.object and top.members.len > 0) {
            size +|= 4 +| @as(u64, top.members[0].key.len) *| 6;
            next = top.members[0].value;
            top.members = top.members[1..];
        } else depth -= 1;
    }
}

fn appendLiteral(arena: Allocator, out: *std.ArrayList(u8), value: Node) error{OutOfMemory}!void {
    var open: [max_depth]Pending = undefined;
    var depth: u32 = 0;
    var next: ?Node = value;
    while (true) {
        if (next) |node| {
            next = null;
            switch (node) {
                .null => try out.appendSlice(arena, "null"),
                .bool => |b| try out.appendSlice(arena, if (b) "true" else "false"),
                .number => |s| try out.appendSlice(arena, s),
                .string => |s| try appendString(arena, out, s),
                .array, .object => {
                    assert(depth < max_depth);
                    try out.append(arena, if (node == .array) '[' else '{');
                    open[depth] = if (node == .array)
                        .{ .items = node.array, .object = false }
                    else
                        .{ .members = node.object, .object = true };
                    depth += 1;
                },
            }
        }
        if (depth == 0) return;
        const top = &open[depth - 1];
        const left = if (top.object) top.members.len else top.items.len;
        if (left == 0) {
            try out.append(arena, if (top.object) '}' else ']');
            depth -= 1;
            continue;
        }
        if (top.started) try out.append(arena, ',');
        top.started = true;
        if (top.object) {
            try appendString(arena, out, top.members[0].key);
            try out.append(arena, ':');
            next = top.members[0].value;
            top.members = top.members[1..];
        } else {
            next = top.items[0];
            top.items = top.items[1..];
        }
    }
}

/// `text` as a JSON string, escaped as serde escapes it.
fn stringLiteral(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len + 2);
    try appendString(arena, &out, text);
    return out.items;
}

fn appendString(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    const before = out.items.len;
    try out.append(arena, '"');
    for (text) |c| {
        const short: ?u8 = switch (c) {
            '"' => '"',
            '\\' => '\\',
            '\n' => 'n',
            '\r' => 'r',
            '\t' => 't',
            0x08 => 'b',
            0x0c => 'f',
            else => null,
        };
        if (short) |s| {
            try out.appendSlice(arena, &.{ '\\', s });
        } else if (c < 0x20) {
            const hex = "0123456789abcdef";
            try out.appendSlice(arena, &.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xf] });
        } else try out.append(arena, c);
    }
    try out.append(arena, '"');
    assert(out.items.len >= before + text.len + 2);
}

/// The JSON pointer of a local `$ref` (`#` then a percent-encoded pointer), or null.
fn localPointer(arena: Allocator, reference: []const u8) error{OutOfMemory}!?[]const u8 {
    if (reference.len == 0 or reference[0] != '#') return null;
    const fragment = reference[1..];
    var decoded: std.ArrayList(u8) = .empty;
    // The bytes not yet decoded. Each round takes one byte or one `%XX` escape.
    var rest = fragment;
    while (rest.len > 0) {
        if (rest[0] == '%') {
            if (rest.len < 3) return null;
            const high = std.fmt.charToDigit(rest[1], 16) catch return null;
            const low = std.fmt.charToDigit(rest[2], 16) catch return null;
            try decoded.append(arena, high << 4 | low);
            rest = rest[3..];
        } else {
            try decoded.append(arena, rest[0]);
            rest = rest[1..];
        }
    }
    assert(decoded.items.len <= fragment.len);
    if (!std.unicode.utf8ValidateSlice(decoded.items)) return null;
    if (decoded.items.len > 0 and decoded.items[0] != '/') return null;
    return decoded.items;
}

/// The value at JSON pointer `pointer` in `root` (RFC 6901, as serde's `pointer`), or null.
fn resolve(root: Node, pointer: []const u8) ?Node {
    if (pointer.len == 0) return root;
    var value = root;
    var tokens = std.mem.splitScalar(u8, pointer[1..], '/');
    var buffer: [256]u8 = undefined;
    while (tokens.next()) |raw| {
        // `~1` is `/` and `~0` is `~`, decoded in that order.
        if (raw.len > buffer.len) return null;
        // Both stay within `buffer.len`, which the check above bounds `raw.len` by.
        var len: u32 = 0;
        var i: u32 = 0;
        while (i < raw.len) : (len += 1) {
            assert(len <= i);
            if (raw[i] == '~' and i + 1 < raw.len and (raw[i + 1] == '0' or raw[i + 1] == '1')) {
                buffer[len] = if (raw[i + 1] == '0') '~' else '/';
                i += 2;
            } else {
                buffer[len] = raw[i];
                i += 1;
            }
        }
        assert(len <= raw.len);
        const token = buffer[0..len];
        value = switch (value) {
            .object => value.get(token) orelse return null,
            .array => |a| blk: {
                if (token.len == 0 or (token.len > 1 and token[0] == '0')) return null;
                // An index past `u32` names no item, as one past the end does.
                const index = std.fmt.parseInt(u32, token, 10) catch return null;
                if (index >= a.len) return null;
                break :blk a[index];
            },
            else => return null,
        };
    }
    return value;
}
