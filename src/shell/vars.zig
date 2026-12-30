//! Shell variables: scalars, indexed and associative arrays, their attributes, and the
//! dynamic scopes of `local`. bash 5.3 Reference Manual, sections 3.4 and 6.7.
//!
//! A function's `local` saves the binding it shadows and its return restores it, so a
//! callee sees its caller's locals, as bash's dynamic scoping does. Values belong to the
//! store's allocator and are freed when replaced.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
/// The deepest scope whose kind the store records, past which a scope reads as a call.
const max_temp_depth = 1024;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Error = error{OutOfMemory};

pub const Attrs = packed struct(u16) {
    exported: bool = false,
    readonly: bool = false,
    integer: bool = false,
    lower: bool = false,
    upper: bool = false,
    nameref: bool = false,
    indexed: bool = false,
    assoc: bool = false,
    /// Declared without a value, as `local x` or `declare -a x` leave it.
    unset: bool = false,
    capitalize: bool = false,
    trace: bool = false,
    _: u5 = 0,
};

pub const Element = struct { key: i64, value: []u8 };
pub const Pair = struct { key: []u8, value: []u8 };

/// The index after the last element, which a negative subscript counts from. It wraps past the
/// largest index, as bash's intmax_t does.
pub fn after(items: []const Element) i64 {
    assert(items.len <= max_len);
    return if (items.len == 0) 0 else items[items.len - 1].key +% 1;
}

/// Where `key` is or would go in elements sorted by key: a binary search, with the end
/// checked first since scripts mostly append.
pub const Slot = struct { at: u32, found: bool };

pub fn elementSlot(items: []const Element, key: i64) Slot {
    assert(items.len <= max_len);
    const n: u32 = @intCast(items.len);
    if (n == 0 or items[n - 1].key < key) return .{ .at = n, .found = false };
    var lo: u32 = 0;
    var hi: u32 = n;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].key < key) lo = mid + 1 else hi = mid;
    }
    assert(lo <= n);
    return .{ .at = lo, .found = lo < n and items[lo].key == key };
}

/// The index of `key` among pairs sorted by `bucket`: a binary search for the bucket, then
/// a scan of the keys that share it.
pub fn pairIndex(items: []const Pair, key: Bytes) ?u32 {
    assert(items.len <= max_len);
    assert(key.len <= max_len);
    const b = bucket(key);
    var i = bucketStart(items, b);
    while (i < items.len and bucket(items[i].key) == b) : (i += 1) {
        if (std.mem.eql(u8, items[i].key, key)) return i;
    }
    return null;
}

/// The bucket of bash 5.3's hash table that holds `key` in an associative array: FNV-1
/// over its bytes as signed chars (hashlib.c, hash_string), masked to 1024 buckets. Bash
/// grows the table past 2048 keys, which reorders them, and this order does not.
fn bucket(key: Bytes) u32 {
    assert(key.len <= max_len);
    var h: u32 = 2166136261;
    for (key) |c| {
        h *%= 16777619;
        h ^= @bitCast(@as(i32, @as(i8, @bitCast(c))));
    }
    assert(h & 1023 < 1024);
    return h & 1023;
}

/// The first index whose key's bucket is at least `b`.
fn bucketStart(items: []const Pair, b: u32) u32 {
    assert(items.len <= max_len);
    assert(b < 1024);
    var lo: u32 = 0;
    var hi: u32 = @intCast(items.len);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (bucket(items[mid].key) < b) lo = mid + 1 else hi = mid;
    }
    assert(lo <= items.len);
    return lo;
}

pub const Value = union(enum) {
    scalar: []u8,
    indexed: std.ArrayList(Element),
    assoc: std.ArrayList(Pair),
};

pub const Var = struct {
    value: Value,
    attrs: Attrs = .{},
};

/// A binding that a local shadowed. `temp` marks an assignment before a command, and
/// `merged` one before a function call, which bash keeps in the function's scope.
const Saved = struct {
    name: []u8,
    previous: ?Var,
    depth: u32,
    temp: bool = false,
    merged: bool = false,
};

pub const Store = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged(Var) = .empty,
    /// Bindings that `local` shadowed, innermost last.
    saved: std.ArrayList(Saved) = .empty,
    /// The number of function calls in progress.
    depth: u32 = 0,
    /// The depths that hold assignments before a command rather than a function's locals.
    temps: std.StaticBitSet(max_temp_depth) = .empty,
    /// The entries of the variables the shell sets on every command. Any insert, removal or
    /// `getOrPut` can move entries, so each clears them.
    hot: [hot_names.len]?*Var = @splat(null),

    /// The variables that `hot` caches: `$_` and BASH_COMMAND.
    pub const Hot = enum(u1) { last, command };
    const hot_names = [_]Bytes{ "_", "BASH_COMMAND" };

    pub fn get(self: *const Store, name: Bytes) ?*Var {
        assert(self.saved.items.len <= max_len);
        assert(name.len <= max_len);
        return self.map.getPtr(name);
    }

    /// Returns the variable `which` names, as `get` does, from the cache when it holds it.
    pub fn getHot(self: *Store, which: Hot) ?*Var {
        const k = @backingInt(which);
        assert(k < hot_names.len);
        if (self.hot[k]) |v| return v;
        const v = self.map.getPtr(hot_names[k]) orelse return null;
        self.hot[k] = v;
        assert(self.hot[k] != null);
        return v;
    }

    fn freeValue(self: *Store, value: *Value) void {
        assert(self.saved.items.len <= max_len);
        assert(self.map.count() <= max_len);
        switch (value.*) {
            .scalar => |s| self.gpa.free(s),
            .indexed => |*list| {
                for (list.items) |e| self.gpa.free(e.value);
                list.deinit(self.gpa);
            },
            .assoc => |*list| {
                for (list.items) |p| {
                    self.gpa.free(p.key);
                    self.gpa.free(p.value);
                }
                list.deinit(self.gpa);
            },
        }
    }

    /// Returns the variable `name`, created empty and unset when it does not exist.
    pub fn ensure(self: *Store, name: Bytes) Error!*Var {
        assert(name.len <= max_len);
        const entry = try self.map.getOrPut(self.gpa, name);
        // `getOrPut` grows the table before its lookup, so even a name it finds can move
        // every entry.
        self.hot = @splat(null);
        if (!entry.found_existing) {
            errdefer self.map.removeByPtr(entry.key_ptr);
            entry.key_ptr.* = try self.gpa.dupe(u8, name);
            entry.value_ptr.* = .{ .value = .{ .scalar = &.{} }, .attrs = .{ .unset = true } };
        }
        assert(entry.key_ptr.len == name.len);
        return entry.value_ptr;
    }

    /// Replaces the value of `v` with a copy of `text`, keeping its attributes.
    pub fn setScalar(self: *Store, v: *Var, text: Bytes) Error!void {
        assert(text.len <= max_len);
        // A loop sets `$_` and BASH_COMMAND to the same text each pass, which keeps its buffer.
        if (v.value == .scalar and std.mem.eql(u8, v.value.scalar, text)) {
            v.attrs.unset = false;
            return;
        }
        // A value that fits the old buffer's size class reuses it, unless the new text lies
        // in that buffer, whose tail a shrink may overwrite.
        if (v.value == .scalar and text.len > 0) {
            const old = v.value.scalar;
            const start = @intFromPtr(text.ptr);
            const base = @intFromPtr(old.ptr);
            const apart = start + text.len <= base or start >= base + old.len;
            if (old.len > 0 and apart and self.gpa.resize(old, text.len)) {
                v.value.scalar = old.ptr[0..text.len];
                @memcpy(v.value.scalar, text);
                v.attrs.unset = false;
                return;
            }
        }
        const copy = try self.gpa.dupe(u8, text);
        self.freeValue(&v.value);
        v.value = .{ .scalar = copy };
        v.attrs.unset = false;
        assert(!v.attrs.unset);
    }

    /// Appends `text` to a set scalar. The allocator grows the buffer in place within its
    /// size class or remaps its pages, so repeated appends cost amortized linear time.
    pub fn appendScalar(self: *Store, v: *Var, text: Bytes) Error!void {
        assert(v.value == .scalar);
        assert(!v.attrs.unset);
        const old = v.value.scalar;
        if (old.len + text.len > max_len) return error.OutOfMemory;
        const grown = try self.gpa.realloc(old, old.len + text.len);
        @memcpy(grown[grown.len - text.len ..], text);
        v.value.scalar = grown;
        assert(v.value.scalar.len >= text.len);
    }

    /// Sets element `key` of an indexed array, converting a scalar into element 0.
    pub fn setIndex(self: *Store, v: *Var, key: i64, text: Bytes) Error!void {
        assert(self.saved.items.len <= max_len);
        assert(text.len <= max_len);
        try self.toIndexed(v);
        const list = &v.value.indexed;
        const copy = try self.gpa.dupe(u8, text);
        assert(copy.len == text.len);
        const slot = elementSlot(list.items, key);
        if (slot.found) {
            self.gpa.free(list.items[slot.at].value);
            list.items[slot.at].value = copy;
        } else {
            errdefer self.gpa.free(copy);
            try list.insert(self.gpa, slot.at, .{ .key = key, .value = copy });
        }
        v.attrs.unset = false;
    }

    pub fn toIndexed(self: *Store, v: *Var) Error!void {
        assert(self.saved.items.len <= max_len);
        switch (v.value) {
            .indexed => return,
            .assoc => return,
            .scalar => |s| {
                var list: std.ArrayList(Element) = .empty;
                if (!v.attrs.unset) try list.append(
                    self.gpa,
                    .{ .key = 0, .value = s },
                ) else self.gpa.free(s);
                v.value = .{ .indexed = list };
                v.attrs.indexed = true;
            },
        }
        assert(v.value == .indexed);
    }

    pub fn toAssoc(self: *Store, v: *Var) Error!void {
        assert(self.saved.items.len <= max_len);
        if (v.value == .assoc) return;
        var list: std.ArrayList(Pair) = .empty;
        if (v.value == .scalar and !v.attrs.unset) {
            const k = try self.gpa.dupe(u8, "0");
            errdefer self.gpa.free(k);
            try list.append(self.gpa, .{ .key = k, .value = v.value.scalar });
            v.value = .{ .scalar = "" };
        } else self.freeValue(&v.value);
        v.value = .{ .assoc = list };
        v.attrs.assoc = true;
        v.attrs.indexed = false;
        assert(v.value == .assoc);
    }

    pub fn setKey(self: *Store, v: *Var, key: Bytes, text: Bytes) Error!void {
        assert(key.len <= max_len);
        assert(text.len <= max_len);
        try self.toAssoc(v);
        const list = &v.value.assoc;
        const copy = try self.gpa.dupe(u8, text);
        assert(copy.len == text.len);
        if (pairIndex(list.items, key)) |i| {
            const p = &list.items[i];
            self.gpa.free(p.value);
            p.value = copy;
            v.attrs.unset = false;
            return;
        }
        errdefer self.gpa.free(copy);
        const k = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(k);
        // Bash lists a key by its hash bucket, and a new key first within its bucket.
        const lo = bucketStart(list.items, bucket(key));
        assert(lo <= list.items.len);
        try list.insert(self.gpa, lo, .{ .key = k, .value = copy });
        v.attrs.unset = false;
    }

    /// Clears the value of `v` to an empty array of its kind.
    pub fn clearArray(self: *Store, v: *Var) Error!void {
        assert(self.saved.items.len <= max_len);
        assert(self.map.count() <= max_len);
        const assoc = v.value == .assoc or v.attrs.assoc;
        self.freeValue(&v.value);
        v.value = if (assoc) .{ .assoc = .empty } else .{ .indexed = .empty };
        if (!assoc) v.attrs.indexed = true;
        v.attrs.unset = false;
    }

    pub fn unsetIndex(self: *Store, v: *Var, key: i64) void {
        assert(self.saved.items.len <= max_len);
        assert(self.map.count() <= max_len);
        if (v.value != .indexed) return;
        const list = &v.value.indexed;
        const slot = elementSlot(list.items, key);
        if (!slot.found) return;
        self.gpa.free(list.items[slot.at].value);
        _ = list.orderedRemove(slot.at);
    }

    pub fn unsetKey(self: *Store, v: *Var, key: Bytes) void {
        assert(self.saved.items.len <= max_len);
        assert(key.len <= max_len);
        if (v.value != .assoc) return;
        const list = &v.value.assoc;
        const i = pairIndex(list.items, key) orelse return;
        self.gpa.free(list.items[i].key);
        self.gpa.free(list.items[i].value);
        _ = list.orderedRemove(i);
    }

    /// Removes `name`. A local binding keeps its slot, so the scope still restores it.
    pub fn remove(self: *Store, name: Bytes) void {
        assert(self.saved.items.len <= max_len);
        assert(name.len <= max_len);
        self.hot = @splat(null);
        const entry = self.map.fetchRemove(name) orelse return;
        var v = entry.value;
        self.freeValue(&v.value);
        // Unset of an assignment before a command shows the binding it covered, where unset
        // of a local leaves the name unset in the local's scope (bash's unbind_variable).
        if (self.isLocal(name) and !self.tempOuter(name)) {
            const key = entry.key;
            self.map.putAssumeCapacity(
                key,
                .{ .value = .{ .scalar = &.{} }, .attrs = .{ .unset = true } },
            );
            return;
        }
        self.gpa.free(entry.key);
        // A local of a calling function goes, so the binding it shadowed shows again, as
        // bash's unset reaches a previous scope's variable. An assignment before the call
        // shares the function's scope and goes with it.
        var depth: ?u32 = null;
        var i = self.saved.items.len;
        while (i > 0) {
            i -= 1;
            const at = self.saved.items[i];
            if (!std.mem.eql(u8, at.name, name)) continue;
            if (depth) |d| if (!at.merged or at.depth + 1 != d) return;
            const s = self.saved.orderedRemove(i);
            depth = s.depth;
            if (self.map.fetchRemove(name)) |e| {
                var shown = e.value;
                self.freeValue(&shown.value);
                self.gpa.free(e.key);
            }
            if (s.previous) |p| {
                self.map.putAssumeCapacity(s.name, p);
            } else self.gpa.free(s.name);
        }
    }

    /// Marks the assignments before a function call as part of the function's scope, as
    /// the call starts.
    pub fn mergeTemp(self: *Store) void {
        assert(self.saved.items.len <= max_len);
        var i = self.saved.items.len;
        while (i > 0) {
            i -= 1;
            const s = &self.saved.items[i];
            if (s.depth != self.depth) break;
            if (s.temp) s.merged = true;
        }
        assert(i <= self.saved.items.len);
    }

    /// Marks the local `name` as an assignment before a command, or as a plain local when
    /// `temp` is false.
    pub fn markTemp(self: *Store, name: Bytes, temp: bool) void {
        assert(self.saved.items.len > 0);
        assert(self.depth > 0);
        var i = self.saved.items.len;
        while (i > 0) {
            i -= 1;
            const s = &self.saved.items[i];
            if (s.depth != self.depth) return;
            if (!std.mem.eql(u8, s.name, name)) continue;
            s.temp = temp;
            s.merged = s.merged and temp;
            return;
        }
    }

    /// Reports whether `name` is local to the function call in progress.
    pub fn isLocal(self: *const Store, name: Bytes) bool {
        assert(self.saved.items.len <= max_len);
        assert(name.len <= max_len);
        if (self.depth == 0) return false;
        var i = self.saved.items.len;
        while (i > 0) {
            i -= 1;
            const s = self.saved.items[i];
            if (s.depth < self.depth) return false;
            if (std.mem.eql(u8, s.name, name)) return true;
        }
        return false;
    }

    /// Makes `name` local to the current call and returns its new, unset binding.
    pub fn local(self: *Store, name: Bytes) Error!*Var {
        assert(name.len <= max_len);
        assert(self.depth > 0);
        // A local shadowing an assignment before the call takes its value, as bash's
        // make_local_variable reads the temporary environment.
        if (!self.isLocal(name) and self.tempOuter(name)) return self.inherit(name);
        const home = self.homeDepth(name);
        if (home == self.depth) return self.bind(name);
        // A local made under `NAME=VALUE eval` belongs to the function, past the eval's
        // assignments.
        const key = try self.gpa.dupe(u8, name);
        assert(key.len == name.len);
        errdefer self.gpa.free(key);
        var at: usize = self.saved.items.len;
        while (at > 0 and self.saved.items[at - 1].depth > home) at -= 1;
        try self.saved.insert(self.gpa, at, .{ .name = key, .previous = null, .depth = home });
        self.hot = @splat(null);
        const entry = self.map.fetchRemove(name);
        if (entry) |e| self.gpa.free(e.key);
        self.saved.items[at].previous = if (entry) |e| e.value else null;
        const v = try self.ensure(name);
        if (entry) |e| v.attrs.exported = e.value.attrs.exported;
        return v;
    }

    /// Binds `name` as an assignment before a command, in the scope the command opened.
    pub fn bindTemp(self: *Store, name: Bytes) Error!void {
        assert(name.len <= max_len);
        assert(self.depth > 0);
        _ = if (!self.isLocal(name) and self.tempOuter(name))
            try self.inherit(name)
        else
            try self.bind(name);
        self.markTemp(name, true);
    }

    /// Returns the depth a new local of `name` binds at: the innermost function's, unless
    /// a scope of assignments above it already holds the name.
    fn homeDepth(self: *const Store, name: Bytes) u32 {
        assert(self.depth > 0);
        assert(name.len <= max_len);
        var d = self.depth;
        while (d > 1 and d < max_temp_depth and self.temps.isSet(d)) d -= 1;
        for (self.saved.items) |s| {
            if (s.depth > d and std.mem.eql(u8, s.name, name)) return self.depth;
        }
        return d;
    }

    /// Makes `name` local to the current call with a new, unset binding.
    fn bind(self: *Store, name: Bytes) Error!*Var {
        assert(name.len <= max_len);
        assert(self.depth > 0);
        if (self.isLocal(name)) return self.ensure(name);
        const key = try self.gpa.dupe(u8, name);
        assert(key.len == name.len);
        errdefer self.gpa.free(key);
        self.hot = @splat(null);
        const previous: ?Var = if (self.map.fetchRemove(name)) |e| blk: {
            self.gpa.free(e.key);
            break :blk e.value;
        } else null;
        try self.saved.append(
            self.gpa,
            .{ .name = key, .previous = previous, .depth = self.depth },
        );
        const v = try self.ensure(name);
        if (previous) |p| v.attrs.exported = p.attrs.exported;
        return v;
    }

    /// Whether the binding of `name` in effect comes from an assignment before a command.
    fn tempOuter(self: *const Store, name: Bytes) bool {
        assert(name.len <= max_len);
        assert(self.depth > 0);
        var i = self.saved.items.len;
        while (i > 0) {
            i -= 1;
            const s = self.saved.items[i];
            if (std.mem.eql(u8, s.name, name)) return s.temp;
        }
        return false;
    }

    /// Makes `name` local, as `local -I` does: the new binding copies the value and
    /// attributes of the one it shadows.
    pub fn inherit(self: *Store, name: Bytes) Error!*Var {
        assert(name.len <= max_len);
        assert(self.depth > 0);
        const fresh = !self.isLocal(name);
        const v = try self.bind(name);
        if (!fresh) return v;
        assert(self.saved.items.len > 0);
        const prev = self.saved.items[self.saved.items.len - 1].previous orelse return v;
        const value = try copyValue(self.gpa, prev.value);
        self.freeValue(&v.value);
        v.* = .{ .value = value, .attrs = prev.attrs };
        return v;
    }

    /// Swaps the global binding of a name that a local shadows with the binding in effect,
    /// so `declare -g` reaches the global. A second call swaps them back. Returns false when
    /// no local shadows the name.
    pub fn swapGlobal(self: *Store, name: Bytes) bool {
        assert(name.len <= max_len);
        assert(self.saved.items.len <= max_len);
        const slot = for (self.saved.items) |*s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else return false;
        const entry = self.map.getPtr(name) orelse return false;
        const blank: Var = .{ .value = .{ .scalar = &.{} }, .attrs = .{ .unset = true } };
        const outer = slot.previous orelse blank;
        const inner = entry.*;
        entry.* = outer;
        const plain = @as(u16, @bitCast(inner.attrs)) == @as(u16, @bitCast(blank.attrs)) and
            inner.value == .scalar and inner.value.scalar.len == 0;
        slot.previous = if (plain) null else inner;
        return true;
    }

    pub fn enter(self: *Store) void {
        assert(self.saved.items.len <= max_len);
        self.depth += 1;
        assert(self.depth > 0);
        if (self.depth < max_temp_depth) self.temps.unset(self.depth);
    }

    /// Starts a scope for the assignments before a command.
    pub fn enterTemp(self: *Store) void {
        self.enter();
        assert(self.depth > 0);
        if (self.depth < max_temp_depth) self.temps.set(self.depth);
    }

    /// Ends the innermost call and restores every binding its locals shadowed.
    pub fn leave(self: *Store) void {
        assert(self.saved.items.len <= max_len);
        assert(self.depth > 0);
        self.hot = @splat(null);
        while (self.saved.items.len > 0) {
            const s = self.saved.items[self.saved.items.len - 1];
            if (s.depth < self.depth) break;
            assert(s.depth >= self.depth);
            _ = self.saved.pop();
            if (self.map.fetchRemove(s.name)) |e| {
                var v = e.value;
                self.freeValue(&v.value);
                self.gpa.free(e.key);
            }
            if (s.previous) |p| {
                self.map.put(self.gpa, s.name, p) catch unreachable;
            } else self.gpa.free(s.name);
        }
        self.depth -= 1;
    }

    /// Returns a deep copy, as a subshell starts with.
    pub fn clone(self: *const Store, gpa: Allocator) Error!Store {
        assert(self.saved.items.len <= max_len);
        assert(self.map.count() <= max_len);
        var out: Store = .{
            .gpa = gpa,
            .depth = self.depth,
            .temps = self.temps,
            .map = try self.cloneMap(gpa),
        };
        errdefer out.deinit();
        for (self.saved.items) |s| {
            const name = try gpa.dupe(u8, s.name);
            assert(name.len == s.name.len);
            const prev: ?Var = if (s.previous) |p| .{
                .value = try copyValue(gpa, p.value),
                .attrs = p.attrs,
            } else null;
            try out.saved.append(
                gpa,
                .{
                    .name = name,
                    .previous = prev,
                    .depth = s.depth,
                    .temp = s.temp,
                    .merged = s.merged,
                },
            );
        }
        return out;
    }

    /// A deep copy of the map. One copy of the table keeps every hash and slot, so no name
    /// hashes again, and then each entry takes its own key and value.
    fn cloneMap(self: *const Store, gpa: Allocator) Error!@FieldType(Store, "map") {
        assert(self.map.count() <= max_len);
        var map = try self.map.clone(gpa);
        var copied: u32 = 0;
        errdefer {
            var owner: Store = .{ .gpa = gpa };
            var undo = map.iterator();
            var k: u32 = 0;
            while (undo.next()) |e| : (k += 1) {
                if (k >= copied) break;
                var value = e.value_ptr.value;
                owner.freeValue(&value);
                gpa.free(e.key_ptr.*);
            }
            map.deinit(gpa);
        }
        var it = map.iterator();
        while (it.next()) |e| : (copied += 1) {
            const key = try gpa.dupe(u8, e.key_ptr.*);
            errdefer gpa.free(key);
            e.value_ptr.value = try copyValue(gpa, e.value_ptr.value);
            e.key_ptr.* = key;
        }
        assert(copied == map.count());
        return map;
    }

    pub fn deinit(self: *Store) void {
        assert(self.saved.items.len <= max_len);
        assert(self.map.count() <= max_len);
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.freeValue(&e.value_ptr.value);
            self.gpa.free(e.key_ptr.*);
        }
        self.map.deinit(self.gpa);
        for (self.saved.items) |*s| {
            if (s.previous) |*p| self.freeValue(&p.value);
            self.gpa.free(s.name);
        }
        self.saved.deinit(self.gpa);
        self.* = undefined;
    }
};

fn copyValue(gpa: Allocator, value: Value) Error!Value {
    switch (value) {
        .scalar => |s| return .{ .scalar = try gpa.dupe(u8, s) },
        .indexed => |list| {
            var out: std.ArrayList(Element) = .empty;
            try out.ensureTotalCapacity(gpa, list.items.len);
            for (list.items) |e| out.appendAssumeCapacity(
                .{ .key = e.key, .value = try gpa.dupe(u8, e.value) },
            );
            return .{ .indexed = out };
        },
        .assoc => |list| {
            var out: std.ArrayList(Pair) = .empty;
            try out.ensureTotalCapacity(gpa, list.items.len);
            for (list.items) |p| out.appendAssumeCapacity(
                .{ .key = try gpa.dupe(u8, p.key), .value = try gpa.dupe(u8, p.value) },
            );
            return .{ .assoc = out };
        },
    }
}
