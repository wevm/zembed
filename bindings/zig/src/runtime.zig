//! A runtime: its tools, files and grants. `create` writes the options the library reads, and
//! every handle below names one view of the runtime.
const std = @import("std");
const core = @import("core.zig");
const json = @import("json.zig");
const host = @import("host.zig");
const run = @import("run.zig");
const cells = @import("cell.zig");
const sessions = @import("session.zig");
const shell = @import("shell.zig");
const zembed = @import("root.zig");
const c = core.c;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Io = std.Io;
const Cell = zembed.Cell;
const ExecError = zembed.ExecError;

/// A runtime owns its tools. Only the owner can create sessions and restore snapshots. Close
/// requests cancellation. Await active calls before deinit, which invalidates all borrows.
pub const Runtime = struct {
    owner: *host.Shared,
    id: ?[]const u8,
    js: *const JavaScript,
    fs: Files,
    sh: Shell,
    py: Python,
    /// The network receipts of named runs on a stored runtime (specs/core/007-takeover).
    net: Net,
    capabilities: Capabilities,

    const Names = []const []const u8;
    pub const Admission = zembed.Error || zembed.stores.Error;
    pub const Store = zembed.stores.Store;
    pub const Files = @import("files.zig").Files;

    /// Only the owner holds receipts. A scoped view or a guest can neither list nor settle one.
    pub const Net = struct {
        owner: *host.Shared,

        /// A provider's reply, as `reconcile` takes it.
        pub const Reply = struct { status: u16, location: ?[]const u8 = null, body: []const u8 = "" };
        /// A hop whose reply an earlier owner lost.
        pub const Uncertain = struct {
            /// The stable effect ID, 64 lowercase hex digits.
            id: []const u8,
            /// The run name, fetch call and hop, absent from receipts older than the unified head.
            run: ?[]const u8 = null,
            sequence: ?u32 = null,
            hop: ?u8 = null,
            url: ?[]const u8 = null,
            /// The generation of the owner that claimed it.
            generation: u32,
        };

        /// Lists the hops whose reply an owner lost before a takeover fenced it. The slices
        /// live in `arena`. Fails with `Unsupported` without a store and a network tool.
        pub fn uncertain(self: Net, arena: Allocator) Admission![]const Uncertain {
            var out: core.Buffer = .{};
            const status = c.zembed_runtime_net(self.owner.raw, core.str("uncertain"), core.str(""), &out.raw);
            try core.check(Admission, error.Unsupported, status);
            return json.parse([]const Uncertain, arena, try out.take(arena));
        }

        /// Settles the uncertain hop `id` from evidence outside the runtime: the provider's
        /// reply, or null when the request never reached it, so the next run may send it.
        /// Never settles a hop this owner claimed, since it may still finish (`Denied`).
        pub fn reconcile(self: Net, id: []const u8, reply: ?Reply) Admission!void {
            var text: Io.Writer.Allocating = .init(self.owner.gpa);
            defer text.deinit();
            writeReceipt(&text.writer, id, reply) catch return error.OutOfMemory;
            var out: core.Buffer = .{};
            defer out.free();
            const status = c.zembed_runtime_net(self.owner.raw, core.str("reconcile"), core.str(text.written()), &out.raw);
            return core.check(Admission, error.Unsupported, status);
        }

        fn writeReceipt(out: *Io.Writer, id: []const u8, reply: ?Reply) Io.Writer.Error!void {
            var object = try json.Object.begin(out);
            try object.field("id", id);
            try object.name("reply");
            if (reply) |r| {
                var fields = try json.Object.begin(out);
                try fields.field("status", r.status);
                try fields.field("location", r.location);
                try fields.name("body");
                try json.base64(out, r.body);
                try fields.end();
            } else try out.writeAll("null");
            try object.end();
        }
    };

    pub const Tool = union(enum) {
        js: JavaScriptOptions,
        fs: Filesystem,
        sh,
        py,
        net: Network,
        search,
        custom: Custom,
    };

    /// One transport that sends a checked hop and never follows a redirect itself.
    pub const Network = struct {
        context: ?*anyopaque = null,
        /// Can run concurrently with other hops and must honor cancellation through `Io`.
        send: *const fn (?*anyopaque, Io, Hop) Io.Cancelable!Reply,

        pub const Hop = struct {
            /// An absolute `https` URL on a granted host.
            url: []const u8,
            /// Allocates `Response.location` and `Response.body`. The runtime frees both.
            allocator: Allocator,
            /// A longer body rejects the request with `Limit`, so stop reading past it.
            max_body: u32 = c.ZEMBED_MAX_BODY_BYTES,
        };
        /// A message rejects the request with that text, so it must hold no private detail.
        pub const Reply = union(enum) { response: Response, message: []const u8 };
        pub const Response = struct {
            status: u16,
            /// Followed only after a 301, 302, 303, 307 or 308.
            location: []const u8 = "",
            body: []const u8 = "",
        };
    };

    pub const Filesystem = struct {
        /// Host storage for /work. Files, guest calls and Node read it directly, so a
        /// backend excludes `store`. Versions come from a checksum of each file's bytes.
        backend: ?Backend = null,
        /// Absolute guest path where the backend appears. Only a backend can move it.
        root: []const u8 = "/work",
        /// Backends at their own absolute guest paths beside the private /work tree. A path
        /// reaches its longest whole-segment match. Excludes `backend`. A store keeps only a
        /// read-only mount's edits.
        mounts: []const Mount = &.{},

        /// One mount: a backend, or a live mount whose worker only `Files.claim` reaches.
        pub const Mount = struct {
            path: []const u8,
            backend: ?Backend = null,
            live: ?zembed.live.Live = null,
        };

        /// Synchronous storage that replaces the in-memory tree. Paths are absolute below the
        /// volume root, so `/work/src/a.ts` reaches the backend as `/src/a.ts` and the root as
        /// `/`. `write` creates or replaces a file whose parent exists. `remove` deletes a file
        /// or an empty directory. `rename` replaces an existing file or empty directory at the
        /// target. A call that fails with `Pending` runs again once the host can answer it.
        pub const Backend = struct {
            context: ?*anyopaque = null,
            read: *const fn (?*anyopaque, []const u8, *Io.Writer) Failure!void,
            list: *const fn (?*anyopaque, []const u8, *Entries) Failure!void,
            stat: *const fn (?*anyopaque, []const u8) Failure!Stat,
            /// A backend without `write` is read-only, and the runtime keeps its edits in an
            /// overlay. A writable backend has all four change calls.
            write: ?*const fn (?*anyopaque, []const u8, []const u8) Failure!void = null,
            mkdir: ?*const fn (?*anyopaque, []const u8) Failure!void = null,
            remove: ?*const fn (?*anyopaque, []const u8) Failure!void = null,
            rename: ?*const fn (?*anyopaque, []const u8, []const u8) Failure!void = null,
            /// Receives the change's operation ID before each change call, empty outside a
            /// journaled call. A replay, a restore and a takeover repeat a change under the
            /// same ID, and one call changes each path at most once, so a backend that keeps a
            /// receipt per ID and path applies each change once.
            operation: ?*const fn (?*anyopaque, []const u8) void = null,
            /// Writes the revision the backend serves, such as a commit, or fails with
            /// `NotFound` when it names none. A read-only mount's `changes` reports it.
            version: ?*const fn (?*anyopaque, *Io.Writer) Failure!void = null,
        };

        /// Collects one directory's entries.
        pub const Entries = struct {
            gpa: Allocator,
            items: std.ArrayList(struct { name: []u8, kind: Kind }) = .empty,

            /// Refuses a name the reply cannot carry. The library checks every other rule.
            pub fn add(self: *Entries, name: []const u8, kind: Kind) Failure!void {
                if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) return error.Storage;
                const copy = self.gpa.dupe(u8, name) catch return error.Storage;
                errdefer self.gpa.free(copy);
                self.items.append(self.gpa, .{ .name = copy, .kind = kind }) catch return error.Storage;
            }

            pub fn deinit(self: *Entries) void {
                for (self.items.items) |item| self.gpa.free(item.name);
                self.items.deinit(self.gpa);
            }
        };

        /// `Storage` reports any failure without its own name. `InvalidPath` reports a name the
        /// backend's host cannot store, such as a backslash.
        pub const Failure = error{
            NotFound,
            Exists,
            NotDirectory,
            IsDirectory,
            NotEmpty,
            Denied,
            Storage,
            CrossDevice,
            Busy,
            Pending,
            InvalidPath,
        };
        /// One entry kind in an external backend. A `link` reads as its target's path.
        pub const Kind = enum(u8) { file, directory, link };
        /// What a backend knows of one entry. A null field reads as the library's default.
        pub const Stat = struct {
            kind: Kind,
            size: u64 = 0,
            /// The permission bits, at most 0o7777.
            mode: ?u32 = null,
            /// Nanoseconds since the Unix epoch.
            mtime: ?i64 = null,
        };
    };

    pub const Custom = struct {
        name: []const u8,
        actions: []const Action,
        /// Guests call each action without `await` and read its value at once. The action
        /// runs during the guest's step. Guests need a web or Node image.
        sync: bool = false,
    };
    pub const Action = struct {
        name: []const u8,
        /// The doc comment `declarations` writes above the action.
        description: []const u8 = "",
        /// The input's JSON Schema as JSON text, which `declarations` renders as the input's
        /// type. Creation returns `error.Unsupported` for text that is not JSON.
        schema: ?[]const u8 = null,
        context: ?*anyopaque = null,
        /// Actions can run concurrently and must honor cancellation through the supplied I/O.
        run: *const fn (?*anyopaque, Io, zembed.Invocation) Io.Cancelable!zembed.Answer,
    };
    pub const Invoke = struct {
        /// The qualified tool.action name.
        name: []const u8,
        /// JSON text. Null passes no argument.
        input: ?[]const u8 = null,
    };
    /// Naming `read` or `write` replaces both file lists. Null `env` and `net` inherit.
    pub const Permissions = struct {
        read: ?Names = null,
        write: ?Names = null,
        /// Keep only these variable names.
        env: ?Names = null,
        /// Exact hostnames that guest `fetch` may reach through `network`.
        net: ?Names = null,
    };
    /// One variable that Node runs read from `process.env`.
    pub const Variable = struct { name: []const u8, value: []const u8 };
    pub const Seed = struct { path: []const u8, data: []const u8 };
    /// One locale file (`src/intl/data/<tag>.zint`) under the tag its header names.
    pub const Locale = struct { tag: []const u8, bytes: []const u8 };
    /// A tsconfig `lib` name. `esnext.intl` and `esnext.temporal` select one image.
    pub const Library = enum { esnext, @"esnext.intl", @"esnext.temporal", node, web };

    pub const JavaScriptOptions = struct {
        /// Every run, cell and turn accepts erasable types unless its own `typescript` is false.
        typescript: bool = true,
        /// Libraries the guest needs. The linked library holds one image, and create returns
        /// `error.Unsupported` for a library it lacks. Node includes Web.
        lib: []const Library = &.{},
        /// A setup image from `images.build`, which every cell restores. Create copies it and
        /// returns `error.InvalidImage` when `images.validate` would refuse it.
        image: ?[]const u8 = null,
        /// Locale files for the Intl formatter beyond English, one per tag. Create copies them
        /// and returns `error.InvalidLocale` for a damaged file, a file whose header names
        /// another tag, or a tag given twice. Snapshots bind each tag and SHA-256, so a restore
        /// with other files refuses. A library without Intl binds them but formats nothing.
        /// `locales.builtin` names every embedded locale.
        locales: []const Locale = &.{},
        context: ?*anyopaque = null,
        limits: zembed.Limits = .{},
        storage_bytes: ?u32 = null,
        /// The heap a restore takes unless it names its own.
        restore_memory_bytes: ?u64 = null,
        on_event: ?*const fn (?*anyopaque, zembed.Event) Io.Cancelable!void = null,
    };

    /// Effective private roots.
    pub const Roots = struct { read: Names, write: Names };
    pub const Capabilities = struct {
        /// File grants borrow the owner's storage. Both fields are null without fs.
        cwd: ?[]const u8 = null,
        permissions: ?Roots = null,
        limits: struct { fuel: u64 = 0, memory_bytes: u32 = 0 } = .{},
        /// Variable names that Node runs read from `process.env`.
        env: Names = &.{},
        /// Hostnames that guest `fetch` may reach.
        net: Names = &.{},
        languages: Names = &.{},
        /// Custom tool names in registration order.
        tools: Names = &.{},

        /// Writes the grants as the library reports them.
        pub fn write(caps: Capabilities, out: *Io.Writer) Io.Writer.Error!void {
            try std.json.Stringify.value(.{
                .cwd = caps.cwd,
                .env = caps.env,
                .languages = caps.languages,
                .limits = .{ .fuel = caps.limits.fuel, .memoryBytes = caps.limits.memory_bytes },
                .net = caps.net,
                .permissions = caps.permissions,
                .tools = caps.tools,
            }, .{}, out);
        }
    };

    /// Each omitted list inherits its parent. An empty list disables that category.
    pub const Scope = struct {
        cwd: ?[]const u8 = null,
        permissions: ?Permissions = null,
        tools: ?Names = null,
        limits: struct { fuel: ?u64 = null, memory_bytes: ?u32 = null } = .{},
    };
    pub const Create = struct {
        /// The host owns the store. Only private files and edit receipts survive restore.
        store: ?*Store = null,
        id: ?[]const u8 = null,
        tools: []const Tool = &.{},
        files: []const Seed = &.{},
        cwd: ?[]const u8 = null,
        permissions: ?Permissions = null,
        limits: @FieldType(Scope, "limits") = .{},
        /// Variables that Node runs read from `process.env`. The host's environment never leaks in.
        env: []const Variable = &.{},
        /// Every run reads this clock instead of the host's.
        clock: ?zembed.Clock = null,
        /// Every run draws these numbers and bytes instead of the host's entropy.
        random: ?zembed.Random = null,
    };
    pub const Exec = struct {
        /// Names this run and starts each operation ID of its calls. On a runtime with a
        /// store, each `fetch` hop is saved under the name, the order of the run's `fetch`
        /// calls and the hop. A rerun with the same name returns saved replies. A hop sent
        /// without a saved reply refuses as `Uncertain` and never goes out again. Null takes
        /// 16 random hex digits, or extends the operation ID of the action that starts it.
        id: ?[]const u8 = null,
        /// Immutable JSON text for this run alone, as for `Options.context`.
        context: ?[]const u8 = null,
        /// Single-use binary inputs for this run, as for `Options.bytes`.
        bytes: []const zembed.Bytes = &.{},
        /// Receives each event once in emission order, including `cell.emit` messages.
        on_event: ?*const fn (?*anyopaque, zembed.Event) Io.Cancelable!void = null,
        /// Passed to `on_event`.
        event_context: ?*anyopaque = null,
        tools: ?Names = null,
        limits: @FieldType(Scope, "limits") = .{},
        /// Filled when the run returns `Failed`, `Denied` or `Limited`.
        diagnostics: ?*zembed.Diagnostics = null,
    };

    /// The allocator and I/O implementation must outlive this owner and all active runs.
    pub fn create(gpa: Allocator, io: Io, options: Create) Admission!Runtime {
        return open(gpa, io, options, .{});
    }

    /// Claim a stored private volume. JavaScript starts fresh, without replaying any work.
    pub fn restore(gpa: Allocator, io: Io, options: Create) Admission!Runtime {
        return open(gpa, io, options, .{ .restore = true });
    }

    /// Install only explicit tools. An empty list grants neither files nor JavaScript.
    pub fn createLite(gpa: Allocator, io: Io, options: Create) Admission!Runtime {
        return open(gpa, io, options, .{ .lite = true });
    }

    pub fn restoreLite(gpa: Allocator, io: Io, options: Create) Admission!Runtime {
        return open(gpa, io, options, .{ .lite = true, .restore = true });
    }

    pub const Mode = struct { lite: bool = false, restore: bool = false };

    fn open(gpa: Allocator, io: Io, options: Create, mode: Mode) Admission!Runtime {
        const shared = try gpa.create(host.Shared);
        shared.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .clock = options.clock, .random = options.random };
        errdefer shared.destroy();
        const arena = shared.arena.allocator();
        const sync = try install(shared, options.tools);
        {
            var text: Io.Writer.Allocating = .init(gpa);
            defer text.deinit();
            writeOptions(&text.writer, options, mode) catch return error.OutOfMemory;
            const files = try gpa.alloc(c.zembed_str, options.files.len);
            defer gpa.free(files);
            for (options.files, files) |seed, *slot| slot.* = core.str(seed.data);
            const calls = host.callbacks(shared, sync, files);
            const store = if (options.store) |store| store.raw else null;
            const status = c.zembed_runtime_open(core.str(text.written()), &calls, store, &shared.raw);
            try core.checkCell(Admission, status);
        }
        const link: host.Link = .{ .shared = shared, .index = 0 };
        const view: View = .of(link, try capabilitiesOf(shared.raw.?, arena));
        const js = try arena.create(JavaScript);
        js.* = .{ .scoped = view.js, .session = .{ .shared = shared } };
        return .{
            .owner = shared,
            .id = try idOf(shared.raw.?, arena),
            .js = js,
            .fs = view.fs,
            .sh = view.sh,
            .py = view.py,
            .net = .{ .owner = shared },
            .capabilities = view.capabilities,
        };
    }

    // Keeps what the callbacks read of each tool. Returns whether a tool answers in place.
    fn install(shared: *host.Shared, tools: []const Tool) Admission!bool {
        const arena = shared.arena.allocator();
        var sync = false;
        for (tools) |entry| switch (entry) {
            .js => |options| {
                shared.hook.context = options.context;
                shared.hook.on_event = options.on_event;
                shared.restore_memory_bytes = options.restore_memory_bytes;
            },
            .fs => |options| shared.places = try placesOf(arena, options),
            .net => |network| shared.network = network,
            .custom => |custom| {
                sync = sync or custom.sync;
                for (custom.actions) |item| {
                    const name = try arena.print("{s}.{s}", .{ custom.name, item.name });
                    try shared.actions.put(arena, name, item);
                }
            },
            .sh, .py, .search => {},
        };
        return sync;
    }

    // One place for `backend`, or one for each mount in order.
    fn placesOf(arena: Allocator, options: Filesystem) Admission![]const host.Place {
        if (options.backend) |backend| {
            const places = try arena.alloc(host.Place, 1);
            places[0] = try placeOf(backend);
            return places;
        }
        const places = try arena.alloc(host.Place, options.mounts.len);
        for (options.mounts, places) |mount, *place| {
            if ((mount.backend == null) == (mount.live == null)) return error.Unsupported;
            place.* = if (mount.live) |live| .{ .worker = live.worker } else try placeOf(mount.backend.?);
        }
        return places;
    }

    fn placeOf(backend: Filesystem.Backend) error{Unsupported}!host.Place {
        if (zembed.github.GitHub.of(backend)) |repo| return .{ .github = repo };
        const writable = backend.write != null;
        for ([_]bool{ backend.mkdir != null, backend.remove != null, backend.rename != null }) |set| {
            if (writable and !set) return error.Unsupported;
        }
        return .{ .backend = backend };
    }

    /// Writes the options of `zembed_runtime_open`, whose files the caller passes beside them.
    pub fn writeOptions(out: *Io.Writer, options: Create, mode: Mode) Io.Writer.Error!void {
        var object = try json.Object.begin(out);
        try object.name("tools");
        try out.writeByte('[');
        for (options.tools, 0..) |entry, i| {
            if (i != 0) try out.writeByte(',');
            try writeTool(out, entry);
        }
        try out.writeByte(']');
        try object.name("files");
        try out.writeByte('[');
        for (options.files, 0..) |seed, slot| {
            if (slot != 0) try out.writeByte(',');
            try std.json.Stringify.value(.{ .path = seed.path, .slot = slot }, .{}, out);
        }
        try out.writeByte(']');
        try object.field("cwd", options.cwd);
        try writePermissions(&object, options.permissions);
        try json.scopeLimits(&object, options.limits);
        try object.field("env", options.env);
        try object.field("id", options.id);
        try object.field("lite", mode.lite);
        try object.field("restore", mode.restore);
        try object.end();
    }

    fn writePermissions(object: *json.Object, permissions: ?Permissions) Io.Writer.Error!void {
        const granted = permissions orelse return;
        try object.name("permissions");
        try std.json.Stringify.value(granted, .{ .emit_null_optional_fields = false }, object.out);
    }

    fn writeTool(out: *Io.Writer, entry: Tool) Io.Writer.Error!void {
        var object = try json.Object.begin(out);
        switch (entry) {
            .js => |options| try writeJavaScript(&object, options),
            .fs => |options| try writeFilesystem(&object, options),
            .sh, .py, .search => try object.field("type", @tagName(entry)),
            .net => try object.field("type", "network"),
            .custom => |custom| {
                try object.field("type", "tool");
                try object.field("name", custom.name);
                try object.name("actions");
                try out.writeByte('[');
                for (custom.actions, 0..) |item, i| {
                    if (i != 0) try out.writeByte(',');
                    var fields = try json.Object.begin(out);
                    try fields.field("name", item.name);
                    try fields.field("description", item.description);
                    // As JSON text, which keeps its key order.
                    try fields.field("schema", item.schema);
                    try fields.field("sync", custom.sync);
                    try fields.end();
                }
                try out.writeByte(']');
            },
        }
        try object.end();
    }

    fn writeJavaScript(object: *json.Object, options: JavaScriptOptions) Io.Writer.Error!void {
        const out = object.out;
        try object.field("type", "javascript");
        try object.field("typescript", options.typescript);
        try object.field("lib", options.lib);
        if (options.image) |image| {
            try object.name("image");
            try json.base64(out, image);
        }
        try object.name("locales");
        try out.writeByte('[');
        for (options.locales, 0..) |locale, i| {
            if (i != 0) try out.writeByte(',');
            var fields = try json.Object.begin(out);
            try fields.field("tag", locale.tag);
            try fields.name("data");
            try json.base64(out, locale.bytes);
            try fields.end();
        }
        try out.writeByte(']');
        try json.cellLimits(object, options.limits);
        try object.field("storageBytes", options.storage_bytes);
    }

    fn writeFilesystem(object: *json.Object, options: Filesystem) Io.Writer.Error!void {
        const out = object.out;
        try object.field("type", "fs");
        try object.field("root", options.root);
        try object.field("backend", options.backend != null);
        try object.name("mounts");
        try out.writeByte('[');
        for (options.mounts, 0..) |mount, i| {
            if (i != 0) try out.writeByte(',');
            try std.json.Stringify.value(mount.path, .{}, out);
        }
        try out.writeByte(']');
        inline for (.{ "readOnly", "github", "live", "liveBindings", "liveBytes" }) |list| {
            try object.name(list);
            try out.writeByte('[');
            var first = true;
            if (options.backend) |backend| {
                try writePlace(out, list, &first, 0, .{ .path = options.root, .backend = backend });
            } else for (options.mounts, 0..) |mount, place| try writePlace(out, list, &first, place, mount);
            try out.writeByte(']');
        }
    }

    // Writes what one place adds to `list`.
    fn writePlace(out: *Io.Writer, comptime list: []const u8, first: *bool, place: usize, mount: Filesystem.Mount) Io.Writer.Error!void {
        const eql = comptime std.mem.eql;
        const repo = if (mount.backend) |backend| zembed.github.GitHub.of(backend) else null;
        if (comptime eql(u8, list, "readOnly")) {
            const backend = mount.backend orelse return;
            if (repo == null and backend.write == null) try append(out, first, place);
        } else if (comptime eql(u8, list, "github")) {
            const served = (repo orelse return).options;
            try append(out, first, .{
                .place = place,
                .owner = served.owner,
                .repo = served.repo,
                .ref = served.ref,
                .token = served.token,
                .preload = served.preload,
                .history = served.history,
            });
        } else {
            const live = mount.live orelse return;
            if (comptime eql(u8, list, "live")) return append(out, first, place);
            if (comptime eql(u8, list, "liveBytes")) return append(out, first, live.max_bytes);
            // Four empty parts name a mount without a binding.
            const parts: [4][]const u8 = if (live.binding) |binding| binding.parts() else @splat("");
            for (parts) |part| try append(out, first, part);
        }
    }

    fn append(out: *Io.Writer, first: *bool, value: anytype) Io.Writer.Error!void {
        if (!first.*) try out.writeByte(',');
        first.* = false;
        try std.json.Stringify.value(value, .{}, out);
    }

    fn idOf(raw: *c.zembed_runtime, arena: Allocator) Admission!?[]const u8 {
        var out: core.Buffer = .{};
        try core.check(Admission, error.Unsupported, c.zembed_runtime_id(raw, &out.raw));
        return json.parse(?[]const u8, arena, try out.take(arena));
    }

    /// The effective grants of a view, whose slices live in `arena`.
    pub fn capabilitiesOf(raw: *c.zembed_runtime, arena: Allocator) Admission!Capabilities {
        const Wire = struct {
            cwd: ?[]const u8,
            permissions: ?Roots,
            limits: struct { fuel: u64, memoryBytes: u32 },
            env: Names,
            net: Names,
            languages: Names,
            tools: Names,
        };
        var out: core.Buffer = .{};
        try core.check(Admission, error.Unsupported, c.zembed_runtime_capabilities(raw, &out.raw));
        const wire = try json.parse(Wire, arena, try out.take(arena));
        return .{
            .cwd = wire.cwd,
            .permissions = wire.permissions,
            .limits = .{ .fuel = wire.limits.fuel, .memory_bytes = wire.limits.memoryBytes },
            .env = wire.env,
            .net = wire.net,
            .languages = wire.languages,
            .tools = wire.tools,
        };
    }

    /// Whether the linked library's image holds `name`, so a JavaScript tool can select it.
    pub fn linked(name: Library) bool {
        var out: core.Buffer = .{};
        defer out.free();
        if (c.zembed_libraries(&out.raw) != c.ZEMBED_STATUS_OK) return false;
        // The list holds quoted names, none of which needs an escape.
        var names = std.mem.tokenizeAny(u8, out.bytes(), "[]\",");
        while (names.next()) |found| if (std.mem.eql(u8, found, @tagName(name))) return true;
        return false;
    }

    /// Why the last restore on this runtime refused its snapshot's locales: `locale TAG
    /// differs`, `locale TAG missing` or `locale TAG extra`, or empty. A restore that returns
    /// `error.StaleSnapshot` for another reason leaves it empty.
    pub fn localeRefusal(self: *const Runtime) []const u8 {
        var out: core.Buffer = .{};
        defer out.free();
        if (c.zembed_runtime_refusal(self.owner.raw, &out.raw) != c.ZEMBED_STATUS_OK) return "";
        return self.owner.path(out.bytes()) catch "";
    }

    /// The owner retains each view's grants until deinit. A view can revoke its own subtree.
    pub fn scope(self: Runtime, options: Scope) Admission!View {
        return self.root().scope(options);
    }

    /// The TypeScript declaration of the tools this runtime grants, owned by the caller.
    pub fn declarations(self: Runtime, gpa: Allocator) Allocator.Error![]u8 {
        return self.root().declarations(gpa);
    }

    /// Invoke a custom action. Its reply borrows the input or the provider's bytes. A
    /// synchronous action's reply lives until the next synchronous call.
    pub fn invoke(self: Runtime, options: Invoke) (Admission || Io.Cancelable)!zembed.Answer {
        return self.root().invoke(options);
    }

    fn root(self: Runtime) View {
        return .of(self.fs.view, self.capabilities);
    }

    pub fn close(self: Runtime) void {
        self.owner.closed.store(true, .release);
        c.zembed_runtime_close(self.owner.raw);
        self.owner.wake();
    }

    pub fn deinit(self: *Runtime) void {
        self.owner.destroy();
        self.* = undefined;
    }

    pub const View = struct {
        fs: Files,
        js: Scoped,
        sh: Shell,
        py: Python,
        capabilities: Capabilities,

        pub fn of(link: host.Link, capabilities: Capabilities) View {
            return .{
                .fs = .{ .view = link },
                .js = .{ .link = link },
                .sh = .{ .link = link },
                .py = .{ .link = link },
                .capabilities = capabilities,
            };
        }

        /// A view that refuses every call.
        pub fn closed(shared: *host.Shared) View {
            return .of(.none(shared), .{});
        }

        pub fn scope(self: View, options: Scope) Admission!View {
            const link = self.fs.view;
            const shared = link.shared;
            var text: Io.Writer.Allocating = .init(shared.gpa);
            defer text.deinit();
            writeScope(&text.writer, options) catch return error.OutOfMemory;
            const raw = try link.acquire();
            defer link.release();
            var out: ?*c.zembed_runtime = null;
            try core.check(Admission, error.Unsupported, c.zembed_runtime_scope(raw, core.str(text.written()), &out));
            const child = try shared.adopt(out.?, link.index);
            // The owner keeps each scope's grants, as the library does.
            shared.state.lockUncancelable(shared.io);
            defer shared.state.unlock(shared.io);
            return .of(child, try capabilitiesOf(out.?, shared.arena.allocator()));
        }

        fn writeScope(out: *Io.Writer, options: Scope) Io.Writer.Error!void {
            var object = try json.Object.begin(out);
            try object.field("cwd", options.cwd);
            try writePermissions(&object, options.permissions);
            try object.field("tools", options.tools);
            try json.scopeLimits(&object, options.limits);
            try object.end();
        }

        /// The TypeScript declaration of the tools this view grants, owned by the caller.
        pub fn declarations(self: View, gpa: Allocator) Allocator.Error![]u8 {
            const link = self.fs.view;
            const raw = link.acquire() catch return gpa.dupe(u8, "");
            defer link.release();
            var out: core.Buffer = .{};
            if (c.zembed_runtime_declarations(raw, &out.raw) != c.ZEMBED_STATUS_OK) return error.OutOfMemory;
            return out.take(gpa);
        }

        /// Close this view and its descendants, leaving siblings and the owner live.
        pub fn revoke(self: View) void {
            const link = self.fs.view;
            const raw = link.acquire() catch return;
            c.zembed_runtime_revoke(raw);
            link.release();
            link.shared.wake();
        }

        /// Invoke a custom action under this view's grants and any enclosing call's budget.
        pub fn invoke(self: View, options: Invoke) (Admission || Io.Cancelable)!zembed.Answer {
            return run.invoke(self.fs.view, options);
        }
    };

    /// Scripts run on the view's private files, with its file grants, fuel and memory.
    pub const Shell = struct {
        link: host.Link,

        pub const ScriptError = Admission || error{Syntax};
        pub const Result = run.Execution;
        pub const Inspection = shell.Inspection;
        /// Which entry point runs the script.
        pub const Inspect = struct {
            /// Whether `exec` runs the script, where an `unknown` command fails with status
            /// 127. The verdicts are the same either way.
            exec: bool = false,
            /// The commands `ScriptOptions.host_commands` lists for the run, which report as
            /// `unknown`. `exec` takes none, and refuses them with `error.Unsupported`.
            host_commands: []const []const u8 = &.{},
        };

        /// Unknown commands wait for the host. The caller owns the cell.
        pub fn spawn(self: Shell, source: []const u8, options: zembed.ScriptOptions) zembed.Error!Cell {
            return cells.spawnScript(self.link, .sh, source, options);
        }

        /// Recover a shell wait without running the script or any command.
        pub fn restoreCheckpoint(self: Shell, bytes: []const u8, replies: []const Cell.Delivery) zembed.Error!Cell {
            return cells.restoreCheckpoint(self.link, .sh, bytes, replies);
        }

        /// Run `source` to its end as `sh -c` runs it. A failed command, an unknown one and
        /// a denied path end with bash's message and status, as bash 5.3 reports them.
        /// A read of an unloaded file of a lazy mount waits until its answers land. `close`
        /// ends a long run with `error.Closed`.
        pub fn exec(self: Shell, source: []const u8) ScriptError!Result {
            const shared = self.link.shared;
            var job: ?*c.zembed_job = null;
            {
                const raw = try self.link.acquire();
                defer self.link.release();
                const entered = shared.enter();
                defer shared.leave(entered);
                try core.check(ScriptError, error.Unsupported, c.zembed_runtime_sh(raw, core.str(source), &job));
            }
            return run.script(shared, job.?);
        }

        /// Reports each command `source` can run on this view, without running any. Each
        /// entry names what runs it: a builtin, a function, a utility, a registered tool, the
        /// host (`unknown`) or only a run (`dynamic`, with its reason). It also reports
        /// whether the utility takes its options and whether the grants allow each path and
        /// URL. The caller owns the inspection.
        pub fn inspect(self: Shell, source: []const u8, options: Inspect) Admission!Inspection {
            var arena: Arena = .init(self.link.shared.gpa);
            errdefer arena.deinit();
            const text = try arena.allocator().print("{f}", .{std.json.fmt(.{
                .exec = options.exec,
                .hostCommands = options.host_commands,
            }, .{})});
            const raw = try self.link.acquire();
            defer self.link.release();
            var out: core.Buffer = .{};
            const status = c.zembed_runtime_sh_inspect(raw, core.str(source), core.str(text), &out.raw);
            try core.check(Admission, error.Unsupported, status);
            const report = try shell.read(arena.allocator(), try out.take(arena.allocator()));
            return .{ .report = report, .arena = arena };
        }
    };

    /// Sources run on the view's private files, with its file grants, fuel and memory.
    pub const Python = struct {
        link: host.Link,

        pub const Input = struct {
            /// The bytes `sys.stdin` reads.
            stdin: []const u8 = "",
            /// `sys.argv` after `-c`, at most 15 entries. More refuse with `error.Unsupported`.
            argv: []const []const u8 = &.{},
        };
        pub const Result = run.Execution;

        /// Python calls tools by name and exchanges text. Before any guest code runs, a source
        /// whose imports name a module the library lacks, such as `numpy`, yields the whole
        /// script as `py.command` with `source`, `argv`, `stdin`, `cwd` and `modules`. The
        /// reply `{status, stdout, stderr}` becomes the result. A rejection runs the source in
        /// the cell, which then raises ModuleNotFoundError. The caller owns the cell.
        pub fn spawn(self: Python, source: []const u8, options: zembed.ScriptOptions) zembed.Error!Cell {
            return cells.spawnScript(self.link, .py, source, options);
        }

        /// Recover a Python wait without running the script or any tool.
        pub fn restoreCheckpoint(self: Python, bytes: []const u8, replies: []const Cell.Delivery) zembed.Error!Cell {
            return cells.restoreCheckpoint(self.link, .py, bytes, replies);
        }

        /// Run `source` to its end as `python -c` runs it. An uncaught exception prints its
        /// traceback to stderr and ends with status 1. A read of an unloaded file of a lazy
        /// mount waits, and `close` ends a long run, as `Shell.exec` describes.
        pub fn exec(self: Python, source: []const u8, options: Input) Admission!Result {
            const shared = self.link.shared;
            const text = try shared.gpa.print("{f}", .{std.json.fmt(options, .{})});
            defer shared.gpa.free(text);
            var job: ?*c.zembed_job = null;
            {
                const raw = try self.link.acquire();
                defer self.link.release();
                const entered = shared.enter();
                defer shared.leave(entered);
                const status = c.zembed_runtime_py(raw, core.str(source), core.str(text), &job);
                try core.check(Admission, error.Unsupported, status);
            }
            return run.script(shared, job.?);
        }
    };

    pub const JavaScript = struct {
        scoped: Scoped,
        session: sessions.Sessions,

        /// Run a fresh module without the session's providers or mutable globals.
        /// The caller owns the run. A stop fills `options.diagnostics`.
        pub fn exec(self: *const JavaScript, source: []const u8, options: Exec) ExecError!zembed.Run {
            return self.scoped.exec(source, options);
        }

        /// The caller owns the manual cell. The runtime and grants must outlive it.
        pub fn spawn(self: *const JavaScript, source: []const u8, options: zembed.Options) zembed.Error!Cell {
            return cells.spawn(self.scoped.link, source, options);
        }

        /// Restore outstanding calls without dispatching them or retaining the bytes.
        /// Raw snapshots omit host policy and the run name. This view's grants apply to the
        /// restored cell, and its calls carry no operation ID. A checkpoint keeps both.
        /// The first wait reports the values the cell stored before the snapshot as store
        /// events, and the cell keeps waiting when nothing is pending, as under manual timers.
        pub fn restore(self: *const JavaScript, snapshot: []const u8) zembed.Error!Cell {
            return self.restoreWith(snapshot, .{});
        }

        /// Restore with a heap size and tighter budgets within the runtime's ceilings.
        pub fn restoreWith(self: *const JavaScript, snapshot: []const u8, limits: zembed.Limits) zembed.Error!Cell {
            return cells.restore(self.scoped.link, snapshot, limits);
        }

        /// The first `next` delivers journaled replies in order, or returns the saved wait
        /// without repeating its events. Changes to the workspace or grants refuse it.
        pub fn restoreCheckpoint(self: *const JavaScript, bytes: []const u8, replies: []const Cell.Delivery) zembed.Error!Cell {
            return cells.restoreCheckpoint(self.scoped.link, .js, bytes, replies);
        }
    };

    /// A view cannot edit the grant or retrieve the owner's dispatch function.
    pub const Scoped = struct {
        link: host.Link,

        /// The caller owns the run. Caller cancellation, revocation and close return
        /// `error.Canceled`. A stop fills `options.diagnostics`.
        pub fn exec(self: Scoped, source: []const u8, options: Exec) ExecError!zembed.Run {
            return run.exec(self.link, source, options);
        }
    };
};
