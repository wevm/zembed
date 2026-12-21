//! The hash functions behind `_md5`, `_sha1`, `_sha2`, `_sha3` and `_blake2`. A hash object
//! keeps its state in a bytearray on the Python heap, so snapshots carry it. The first byte
//! names the algorithm, and the rest holds fixed-width little-endian fields that read the
//! same on every host. Each native copies the state into a local, runs the algorithm and
//! copies it back, and rejects a state of the wrong length or with an impossible field.
//! `scrypt_romix` runs scrypt's memory-hard mix (RFC 7914) in a bytearray the caller sizes.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const seq = @import("seq.zig");
const num = @import("num.zig");
const object = @import("object.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const crypto = std.crypto;
const KeccakF = crypto.core.keccak.KeccakF(1600);

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(name.len > 0);
    comptime assert(std.mem.indexOfScalar(u8, name, '_') != null);
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("hash_new", hashNew),
    native("blake2_new", blake2New),
    native("hash_update", hashUpdate),
    native("hash_digest", hashDigest),
    native("scrypt_romix", scryptRomix),
};

/// The algorithms. The numbers are the `algo` arguments the library modules pass.
const Algo = enum(u8) {
    md5 = 0,
    sha1 = 1,
    sha224 = 2,
    sha256 = 3,
    sha384 = 4,
    sha512 = 5,
    sha3_224 = 6,
    sha3_256 = 7,
    sha3_384 = 8,
    sha3_512 = 9,
    shake_128 = 10,
    shake_256 = 11,
    blake2b = 12,
    blake2s = 13,
};

const algo_count: u8 = 14;

/// The Merkle-Damgard hashes of std.crypto, which share the fields `s`, `buf`, `buf_len`
/// and `total_len`. The state stores the words, the block buffer, its length, and the total
/// length as a `u128`.
fn Md(comptime T: type) type {
    return struct {
        const S = @FieldType(T, "s");
        const W = @typeInfo(S).array.child;
        const words: u32 = @typeInfo(S).array.len;
        const block: u32 = T.block_length;
        const len: u32 = 1 + words * @sizeOf(W) + block + 1 + 16;

        /// A fresh state with its unused buffer zeroed, so equal runs store equal bytes.
        fn fresh(bytes: []u8) void {
            var t = T.init(.{});
            @memset(&t.buf, 0);
            assert(t.buf_len == 0);
            assert(t.total_len == 0);
            store(&t, bytes);
        }

        fn load(bytes: []const u8) ?T {
            assert(bytes.len == len);
            var t = T.init(.{});
            var p: u32 = 1;
            for (&t.s) |*w| {
                w.* = std.mem.readInt(W, bytes[p..][0..@sizeOf(W)], .little);
                p += @sizeOf(W);
            }
            @memcpy(&t.buf, bytes[p..][0..block]);
            p += block;
            if (bytes[p] >= block) return null;
            t.buf_len = bytes[p];
            t.total_len = @truncate(std.mem.readInt(u128, bytes[p + 1 ..][0..16], .little));
            assert(p + 1 + 16 == len);
            return t;
        }

        fn store(t: *const T, bytes: []u8) void {
            assert(bytes.len == len);
            assert(t.buf_len < block);
            var p: u32 = 1;
            for (t.s) |w| {
                std.mem.writeInt(W, bytes[p..][0..@sizeOf(W)], w, .little);
                p += @sizeOf(W);
            }
            @memcpy(bytes[p..][0..block], &t.buf);
            p += block;
            bytes[p] = t.buf_len;
            std.mem.writeInt(u128, bytes[p + 1 ..][0..16], t.total_len, .little);
        }

        comptime {
            assert(len <= max_state);
            assert(block == 64 or block == 128);
        }

        fn digest(t: *T) [T.digest_length]u8 {
            var out: [T.digest_length]u8 = undefined;
            t.final(&out);
            assert(out.len <= 64);
            assert(out.len >= 16);
            return out;
        }
    };
}

const Md5 = Md(crypto.hash.Md5);
const Sha1 = Md(crypto.hash.Sha1);
const Sha224 = Md(crypto.hash.sha2.Sha224);
const Sha256 = Md(crypto.hash.sha2.Sha256);
const Sha384 = Md(crypto.hash.sha2.Sha384);
const Sha512 = Md(crypto.hash.sha2.Sha512);

/// A Keccak sponge: the 200 state bytes and the position in the rate. SHA-3 pads with the
/// suffix 0x06 and SHAKE with 0x1F, as FIPS 202 defines.
const Sponge = struct {
    st: KeccakF,
    pos: u8,
    rate: u8,
    suffix: u8,

    const len: u32 = 1 + 200 + 1;

    fn of(algo: Algo) Sponge {
        const rate: u8 = switch (algo) {
            .sha3_224 => 144,
            .sha3_256, .shake_256 => 136,
            .sha3_384 => 104,
            .sha3_512 => 72,
            .shake_128 => 168,
            else => unreachable,
        };
        const shake = algo == .shake_128 or algo == .shake_256;
        assert(rate % 8 == 0);
        assert(rate < 200);
        return .{ .st = .{}, .pos = 0, .rate = rate, .suffix = if (shake) 0x1F else 0x06 };
    }

    fn load(algo: Algo, bytes: []const u8) ?Sponge {
        assert(bytes.len == len);
        var s = of(algo);
        s.st = KeccakF.init(bytes[1..201].*);
        if (bytes[201] >= s.rate) return null;
        s.pos = bytes[201];
        assert(s.pos < s.rate);
        return s;
    }

    fn store(s: *Sponge, bytes: []u8) void {
        assert(bytes.len == len);
        assert(s.pos < s.rate);
        s.st.extractBytes(bytes[1..201]);
        bytes[201] = s.pos;
    }

    fn absorb(s: *Sponge, data: []const u8) void {
        assert(s.pos < s.rate);
        assert(data.len <= std.math.maxInt(u32));
        const end: u32 = @intCast(data.len);
        var i: u32 = 0;
        while (i < end) {
            if (s.pos == 0 and end - i >= s.rate) {
                s.st.addBytes(data[i..][0..s.rate]);
                s.st.permute();
                i += s.rate;
                continue;
            }
            s.st.addByte(data[i], s.pos);
            s.pos += 1;
            i += 1;
            if (s.pos == s.rate) {
                s.st.permute();
                s.pos = 0;
            }
        }
        assert(s.pos < s.rate);
    }

    /// Pads the sponge and fills `out` from it. The sponge is a copy the caller discards.
    fn squeeze(s: *Sponge, out: []u8) void {
        assert(s.pos < s.rate);
        s.st.addByte(s.suffix, s.pos);
        s.st.addByte(0x80, s.rate - 1);
        s.st.permute();
        assert(out.len <= std.math.maxInt(u32));
        const end: u32 = @intCast(out.len);
        var o: u32 = 0;
        while (o < end) {
            const n = @min(end - o, s.rate);
            s.st.extractBytes(out[o..][0..n]);
            o += n;
            if (o < end) s.st.permute();
        }
        assert(o == end);
    }
};

/// The message schedule BLAKE2 shares with BLAKE. BLAKE2b's rounds 10 and 11 reuse rows 0
/// and 1.
const sigma = [10][16]u8{
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
    .{ 14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3 },
    .{ 11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4 },
    .{ 7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8 },
    .{ 9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13 },
    .{ 2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9 },
    .{ 12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11 },
    .{ 13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10 },
    .{ 6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5 },
    .{ 10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0 },
};

/// The parameter block of RFC 7693 and the BLAKE2 paper, which the library module checks.
const Params = struct {
    digest_size: u8,
    key: []const u8,
    salt: []const u8,
    person: []const u8,
    fanout: u8,
    depth: u8,
    leaf_size: u32,
    node_offset: u64,
    node_depth: u8,
    inner_size: u8,
    last_node: bool,
};

/// BLAKE2b over `u64` words and BLAKE2s over `u32` words. The state stores the chain value,
/// the counter as two words, the last block, its length, the last-node flag and the digest
/// size. The last block stays in the buffer until `final`, which flags it.
fn Blake2(comptime W: type) type {
    return struct {
        h: [8]W,
        t: [2]W,
        buf: [block]u8,
        buf_len: u8,
        last_node: bool,
        digest_size: u8,

        const Self = @This();
        const wb: u32 = @sizeOf(W);
        const block: u32 = 16 * wb;
        const rounds: u32 = if (W == u64) 12 else 10;
        const rot: [4]u8 = if (W == u64) .{ 32, 24, 16, 63 } else .{ 16, 12, 8, 7 };
        const len: u32 = 1 + 10 * wb + block + 3;
        const iv: [8]W = if (W == u64) .{
            0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
            0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
        } else .{
            0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
            0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
        };

        fn init(p: Params) Self {
            assert(p.digest_size >= 1);
            assert(p.digest_size <= 8 * wb);
            assert(p.key.len <= 8 * wb);
            var block_p: [8 * wb]u8 = @splat(0);
            block_p[0] = p.digest_size;
            block_p[1] = @intCast(p.key.len);
            block_p[2] = p.fanout;
            block_p[3] = p.depth;
            std.mem.writeInt(u32, block_p[4..8], p.leaf_size, .little);
            var offset: [8]u8 = undefined;
            std.mem.writeInt(u64, &offset, p.node_offset, .little);
            const offset_len: u32 = if (W == u64) 8 else 6;
            @memcpy(block_p[8..][0..offset_len], offset[0..offset_len]);
            block_p[8 + offset_len] = p.node_depth;
            block_p[9 + offset_len] = p.inner_size;
            @memcpy(block_p[4 * wb ..][0..p.salt.len], p.salt);
            @memcpy(block_p[6 * wb ..][0..p.person.len], p.person);
            var d: Self = .{
                .h = iv,
                .t = .{ 0, 0 },
                .buf = @splat(0),
                .buf_len = 0,
                .last_node = p.last_node,
                .digest_size = p.digest_size,
            };
            for (&d.h, 0..) |*w, i| w.* ^= std.mem.readInt(W, block_p[i * wb ..][0..wb], .little);
            if (p.key.len > 0) {
                @memcpy(d.buf[0..p.key.len], p.key);
                d.buf_len = @intCast(block);
            }
            return d;
        }

        fn load(bytes: []const u8) ?Self {
            assert(bytes.len == len);
            var d: Self = undefined;
            for (0..10) |i| {
                const w = std.mem.readInt(W, bytes[1 + i * wb ..][0..wb], .little);
                if (i < 8) d.h[i] = w else d.t[i - 8] = w;
            }
            const p: u32 = 1 + 10 * wb;
            @memcpy(&d.buf, bytes[p..][0..block]);
            if (bytes[p + block] > block) return null;
            if (bytes[p + block + 1] > 1) return null;
            const size = bytes[p + block + 2];
            if (size < 1 or size > 8 * wb) return null;
            d.buf_len = bytes[p + block];
            d.last_node = bytes[p + block + 1] == 1;
            d.digest_size = size;
            assert(d.buf_len <= block);
            return d;
        }

        fn store(d: *const Self, bytes: []u8) void {
            assert(bytes.len == len);
            assert(d.buf_len <= block);
            for (0..10) |i| {
                const w = if (i < 8) d.h[i] else d.t[i - 8];
                std.mem.writeInt(W, bytes[1 + i * wb ..][0..wb], w, .little);
            }
            const p: u32 = 1 + 10 * wb;
            @memcpy(bytes[p..][0..block], &d.buf);
            bytes[p + block] = d.buf_len;
            bytes[p + block + 1] = @intFromBool(d.last_node);
            bytes[p + block + 2] = d.digest_size;
        }

        fn count(d: *Self, n: W) void {
            assert(n <= block);
            d.t[0] +%= n;
            if (d.t[0] < n) d.t[1] +%= 1;
            assert(d.buf_len <= block);
        }

        fn update(d: *Self, data: []const u8) void {
            assert(d.buf_len <= block);
            assert(data.len <= std.math.maxInt(u32));
            const end: u32 = @intCast(data.len);
            var i: u32 = 0;
            while (i < end) {
                if (d.buf_len == block) {
                    d.count(block);
                    d.compress(&d.buf, false);
                    d.buf_len = 0;
                }
                while (d.buf_len == 0 and end - i > block) : (i += block) {
                    d.count(block);
                    d.compress(data[i..][0..block], false);
                }
                const take: u8 = @intCast(@min(block - d.buf_len, end - i));
                @memcpy(d.buf[d.buf_len..][0..take], data[i..][0..take]);
                d.buf_len += take;
                i += take;
            }
            assert(i == end);
        }

        /// Writes the digest to `out`. The state is a copy the caller discards.
        fn final(d: *Self, out: []u8) void {
            assert(out.len == d.digest_size);
            assert(d.buf_len <= block);
            d.count(d.buf_len);
            @memset(d.buf[d.buf_len..], 0);
            d.compress(&d.buf, true);
            var full: [8 * wb]u8 = undefined;
            for (d.h, 0..) |w, i| std.mem.writeInt(W, full[i * wb ..][0..wb], w, .little);
            @memcpy(out, full[0..out.len]);
        }

        fn compress(d: *Self, bytes: *const [block]u8, last: bool) void {
            var m: [16]W = undefined;
            for (&m, 0..) |*w, i| w.* = std.mem.readInt(W, bytes[i * wb ..][0..wb], .little);
            var v: [16]W = d.h ++ iv;
            v[12] ^= d.t[0];
            v[13] ^= d.t[1];
            if (last) v[14] = ~v[14];
            if (last and d.last_node) v[15] = ~v[15];
            for (0..rounds) |r| {
                const s = sigma[r % 10];
                mix(&v, .{ 0, 4, 8, 12 }, m[s[0]], m[s[1]]);
                mix(&v, .{ 1, 5, 9, 13 }, m[s[2]], m[s[3]]);
                mix(&v, .{ 2, 6, 10, 14 }, m[s[4]], m[s[5]]);
                mix(&v, .{ 3, 7, 11, 15 }, m[s[6]], m[s[7]]);
                mix(&v, .{ 0, 5, 10, 15 }, m[s[8]], m[s[9]]);
                mix(&v, .{ 1, 6, 11, 12 }, m[s[10]], m[s[11]]);
                mix(&v, .{ 2, 7, 8, 13 }, m[s[12]], m[s[13]]);
                mix(&v, .{ 3, 4, 9, 14 }, m[s[14]], m[s[15]]);
            }
            for (&d.h, 0..) |*w, i| w.* ^= v[i] ^ v[i + 8];
            assert(rounds == 10 or rounds == 12);
        }

        fn mix(v: *[16]W, comptime at: [4]u8, x: W, y: W) void {
            comptime assert(at[0] < 4);
            comptime assert(at[3] >= 12);
            const a = at[0];
            const b = at[1];
            const c = at[2];
            const e = at[3];
            v[a] = v[a] +% v[b] +% x;
            v[e] = std.math.rotr(W, v[e] ^ v[a], rot[0]);
            v[c] = v[c] +% v[e];
            v[b] = std.math.rotr(W, v[b] ^ v[c], rot[1]);
            v[a] = v[a] +% v[b] +% y;
            v[e] = std.math.rotr(W, v[e] ^ v[a], rot[2]);
            v[c] = v[c] +% v[e];
            v[b] = std.math.rotr(W, v[b] ^ v[c], rot[3]);
        }
    };
}

const Blake2b = Blake2(u64);
const Blake2s = Blake2(u32);

/// The size of the state of `algo`, its first byte included.
fn stateLen(algo: Algo) u32 {
    assert(@backingInt(algo) < algo_count);
    assert(Sponge.len == 202);
    return switch (algo) {
        .md5 => Md5.len,
        .sha1 => Sha1.len,
        .sha224 => Sha224.len,
        .sha256 => Sha256.len,
        .sha384 => Sha384.len,
        .sha512 => Sha512.len,
        .sha3_224, .sha3_256, .sha3_384, .sha3_512, .shake_128, .shake_256 => Sponge.len,
        .blake2b => Blake2b.len,
        .blake2s => Blake2s.len,
    };
}

const max_state = 256;

comptime {
    for (0..algo_count) |i| assert(stateLen(@fromBackingInt(@as(u8, @intCast(i)))) <= max_state);
    assert(Blake2b.len == 212);
}

fn isSponge(algo: Algo) bool {
    const n = @backingInt(algo);
    assert(n < algo_count);
    assert(@backingInt(Algo.shake_256) - @backingInt(Algo.sha3_224) == 5);
    return n >= @backingInt(Algo.sha3_224) and n <= @backingInt(Algo.shake_256);
}

fn algoArg(vm: *Vm, v: Value) Err!Algo {
    const n = num.toI64(vm, v) orelse return vm.raiseMsg(.ValueError, "bad hash algorithm");
    if (n < 0 or n >= algo_count) return vm.raiseMsg(.ValueError, "bad hash algorithm");
    const algo: Algo = @fromBackingInt(@as(u8, @intCast(n)));
    assert(@backingInt(algo) == n);
    assert(stateLen(algo) > 1);
    return algo;
}

const State = struct { algo: Algo, bytes: []u8 };

/// The state in a bytearray. The slice points into the heap, so it holds only until the
/// next allocation.
fn stateArg(vm: *Vm, v: Value) Err!State {
    const k = if (v.isRef()) vm.heap.kind(v.asRef()) else null;
    if (k != .bytearray) return vm.raiseMsg(.ValueError, "invalid hash state");
    const bytes = seq.bytesOf(vm, v);
    if (bytes.len == 0 or bytes[0] >= algo_count) {
        return vm.raiseMsg(.ValueError, "invalid hash state");
    }
    const algo: Algo = @fromBackingInt(bytes[0]);
    if (bytes.len != stateLen(algo)) return vm.raiseMsg(.ValueError, "invalid hash state");
    assert(bytes.len <= max_state);
    assert(bytes[0] == @backingInt(algo));
    return .{ .algo = algo, .bytes = bytes };
}

fn bytesArg(vm: *Vm, v: Value) Err![]const u8 {
    const k = if (v.isRef()) vm.heap.kind(v.asRef()) else null;
    if (k != .bytes and k != .bytearray and k != .boxed) {
        const name = object.typeName(vm, v);
        return vm.typeError("a bytes-like object is required, not '{s}'", .{name});
    }
    const bytes = seq.bytesOf(vm, v);
    assert(v.isRef());
    return bytes;
}

fn intArg(vm: *Vm, v: Value, max: u64) Err!u64 {
    const n = num.toI64(vm, v) orelse return vm.raiseMsg(.ValueError, "bad hash parameter");
    if (n < 0 or @as(u64, @intCast(n)) > max) return vm.raiseMsg(.ValueError, "bad hash parameter");
    const out: u64 = @intCast(n);
    assert(n >= 0);
    assert(out <= max);
    return out;
}

fn newState(vm: *Vm, bytes: []const u8) Err!Value {
    assert(bytes.len > 1);
    assert(bytes.len <= max_state);
    return seq.newBytearray(vm, vm.class(.bytearray), bytes);
}

/// `hash_new(algo)`: the state of a fresh hash. BLAKE2 takes `blake2_new` instead.
fn hashNew(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "hash_new", 1, 1);
    const algo = try algoArg(vm, a.at(0));
    var buf: [max_state]u8 = @splat(0);
    const bytes = buf[0..stateLen(algo)];
    bytes[0] = @backingInt(algo);
    assert(bytes.len > 1);
    switch (algo) {
        .md5 => Md5.fresh(bytes),
        .sha1 => Sha1.fresh(bytes),
        .sha224 => Sha224.fresh(bytes),
        .sha256 => Sha256.fresh(bytes),
        .sha384 => Sha384.fresh(bytes),
        .sha512 => Sha512.fresh(bytes),
        .blake2b, .blake2s => return vm.raiseMsg(.ValueError, "bad hash algorithm"),
        else => {
            var s = Sponge.of(algo);
            s.store(bytes);
        },
    }
    assert(bytes[0] == @backingInt(algo));
    return newState(vm, bytes);
}

/// `blake2_new(algo, digest_size, key, salt, person, fanout, depth, leaf_size, node_lo,
/// node_hi, node_depth, inner_size, last_node)`: the state of a fresh BLAKE2 hash. The
/// library module checks each parameter first and raises CPython's errors.
fn blake2New(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "blake2_new", 13, 13);
    const algo = try algoArg(vm, a.at(0));
    if (algo != .blake2b and algo != .blake2s) {
        return vm.raiseMsg(.ValueError, "bad hash algorithm");
    }
    const wide = algo == .blake2b;
    const max: u64 = if (wide) 64 else 32;
    const key = try bytesArg(vm, a.at(2));
    const salt = try bytesArg(vm, a.at(3));
    const person = try bytesArg(vm, a.at(4));
    if (key.len > max or salt.len > max / 4 or person.len > max / 4) {
        return vm.raiseMsg(.ValueError, "bad hash parameter");
    }
    const node_hi = try intArg(vm, a.at(9), if (wide) 0xFFFF_FFFF else 0xFFFF);
    const p: Params = .{
        .digest_size = @intCast(@max(1, try intArg(vm, a.at(1), max))),
        .key = key,
        .salt = salt,
        .person = person,
        .fanout = @intCast(try intArg(vm, a.at(5), 255)),
        .depth = @intCast(try intArg(vm, a.at(6), 255)),
        .leaf_size = @intCast(try intArg(vm, a.at(7), 0xFFFF_FFFF)),
        .node_offset = try intArg(vm, a.at(8), 0xFFFF_FFFF) | node_hi << 32,
        .node_depth = @intCast(try intArg(vm, a.at(10), 255)),
        .inner_size = @intCast(try intArg(vm, a.at(11), max)),
        .last_node = a.at(12) == .true,
    };
    var buf: [max_state]u8 = @splat(0);
    const bytes = buf[0..stateLen(algo)];
    bytes[0] = @backingInt(algo);
    assert(p.salt.len <= max / 4);
    assert(p.person.len <= max / 4);
    if (wide) Blake2b.store(&Blake2b.init(p), bytes) else Blake2s.store(&Blake2s.init(p), bytes);
    assert(bytes.len == stateLen(algo));
    return newState(vm, bytes);
}

/// Runs `data` through a state of type `M` in place: false when the state is invalid.
fn absorbInto(comptime M: type, bytes: []u8, data: []const u8) bool {
    assert(bytes.len == M.len);
    var t = M.load(bytes) orelse return false;
    t.update(data);
    M.store(&t, bytes);
    assert(bytes.len == M.len);
    return true;
}

/// `hash_update(state, data)`: feeds `data` to the state in place.
fn hashUpdate(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "hash_update", 2, 2);
    const st = try stateArg(vm, a.at(0));
    const data = try bytesArg(vm, a.at(1));
    try vm.charge(data.len / 64 + 1);
    assert(st.bytes.len > 1);
    const ok = switch (st.algo) {
        .md5 => absorbInto(Md5, st.bytes, data),
        .sha1 => absorbInto(Sha1, st.bytes, data),
        .sha224 => absorbInto(Sha224, st.bytes, data),
        .sha256 => absorbInto(Sha256, st.bytes, data),
        .sha384 => absorbInto(Sha384, st.bytes, data),
        .sha512 => absorbInto(Sha512, st.bytes, data),
        .blake2b => absorbInto(Blake2b, st.bytes, data),
        .blake2s => absorbInto(Blake2s, st.bytes, data),
        else => blk: {
            var s = Sponge.load(st.algo, st.bytes) orelse break :blk false;
            s.absorb(data);
            s.store(st.bytes);
            break :blk true;
        },
    };
    if (!ok) return vm.raiseMsg(.ValueError, "invalid hash state");
    assert(st.bytes.len == stateLen(st.algo));
    return .none;
}

fn mdDigest(comptime M: type, vm: *Vm, bytes: []const u8) Err!Value {
    assert(bytes.len == M.len);
    var t = M.load(bytes) orelse return vm.raiseMsg(.ValueError, "invalid hash state");
    const out = M.digest(&t);
    assert(out.len > 0);
    return seq.newBytes(vm, &out);
}

fn blake2Digest(comptime M: type, vm: *Vm, bytes: []const u8) Err!Value {
    assert(bytes.len == M.len);
    var d = M.load(bytes) orelse return vm.raiseMsg(.ValueError, "invalid hash state");
    var out: [64]u8 = undefined;
    d.final(out[0..d.digest_size]);
    assert(d.digest_size <= out.len);
    return seq.newBytes(vm, out[0..d.digest_size]);
}

/// The longest SHAKE output, as CPython's limit of `2**29 - 1` bytes.
const shake_max: u32 = (1 << 29) - 1;

/// SHA-3 digests and SHAKE output of `length` bytes. The sponge is a local copy, so the
/// allocation of the result cannot move it.
fn spongeDigest(vm: *Vm, st: State, length: Value) Err!Value {
    assert(isSponge(st.algo));
    var s = Sponge.load(st.algo, st.bytes) orelse {
        return vm.raiseMsg(.ValueError, "invalid hash state");
    };
    const shake = st.algo == .shake_128 or st.algo == .shake_256;
    const n: u32 = if (shake) @intCast(try intArg(vm, length, shake_max)) else (200 - s.rate) / 2;
    try vm.charge(n / 64 + 1);
    const out = try seq.newBytesLen(vm, n);
    s.squeeze(vm.heap.data(out.asRef())[0..n]);
    assert(n <= shake_max);
    return out;
}

/// `hash_digest(state, length)`: the digest, without changing the state. Only SHAKE reads
/// `length`.
fn hashDigest(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "hash_digest", 2, 2);
    const st = try stateArg(vm, a.at(0));
    assert(st.bytes.len == stateLen(st.algo));
    assert(st.bytes.len > 1);
    return switch (st.algo) {
        .md5 => mdDigest(Md5, vm, st.bytes),
        .sha1 => mdDigest(Sha1, vm, st.bytes),
        .sha224 => mdDigest(Sha224, vm, st.bytes),
        .sha256 => mdDigest(Sha256, vm, st.bytes),
        .sha384 => mdDigest(Sha384, vm, st.bytes),
        .sha512 => mdDigest(Sha512, vm, st.bytes),
        .blake2b => blake2Digest(Blake2b, vm, st.bytes),
        .blake2s => blake2Digest(Blake2s, vm, st.bytes),
        else => spongeDigest(vm, st, a.at(1)),
    };
}

/// Salsa20/8's core (RFC 7914, section 3) on one 64-byte block in place.
fn salsa8(block: *[64]u8) void {
    var in: [16]u32 = undefined;
    for (&in, 0..) |*w, i| w.* = std.mem.readInt(u32, block[i * 4 ..][0..4], .little);
    var x = in;
    var round: u32 = 0;
    while (round < 8) : (round += 2) {
        inline for (.{
            .{ 4, 0, 12, 7 },   .{ 8, 4, 0, 9 },    .{ 12, 8, 4, 13 },   .{ 0, 12, 8, 18 },
            .{ 9, 5, 1, 7 },    .{ 13, 9, 5, 9 },   .{ 1, 13, 9, 13 },   .{ 5, 1, 13, 18 },
            .{ 14, 10, 6, 7 },  .{ 2, 14, 10, 9 },  .{ 6, 2, 14, 13 },   .{ 10, 6, 2, 18 },
            .{ 3, 15, 11, 7 },  .{ 7, 3, 15, 9 },   .{ 11, 7, 3, 13 },   .{ 15, 11, 7, 18 },
            .{ 1, 0, 3, 7 },    .{ 2, 1, 0, 9 },    .{ 3, 2, 1, 13 },    .{ 0, 3, 2, 18 },
            .{ 6, 5, 4, 7 },    .{ 7, 6, 5, 9 },    .{ 4, 7, 6, 13 },    .{ 5, 4, 7, 18 },
            .{ 11, 10, 9, 7 },  .{ 8, 11, 10, 9 },  .{ 9, 8, 11, 13 },   .{ 10, 9, 8, 18 },
            .{ 12, 15, 14, 7 }, .{ 13, 12, 15, 9 }, .{ 14, 13, 12, 13 }, .{ 15, 14, 13, 18 },
        }) |q| x[q[0]] ^= std.math.rotl(u32, x[q[1]] +% x[q[2]], q[3]);
    }
    for (&x, in, 0..) |*w, v, i| {
        w.* +%= v;
        std.mem.writeInt(u32, block[i * 4 ..][0..4], w.*, .little);
    }
    assert(round == 8);
}

/// scryptBlockMix (RFC 7914, section 4): mixes the `2 * r` blocks of `x` through `y`.
fn blockMix(x: []u8, y: []u8) void {
    assert(x.len == y.len);
    assert(x.len % 128 == 0);
    const blocks = x.len / 64;
    var t: [64]u8 = x[x.len - 64 ..][0..64].*;
    for (0..blocks) |i| {
        for (&t, x[i * 64 ..][0..64]) |*a, b| a.* ^= b;
        salsa8(&t);
        const at = if (i % 2 == 0) i / 2 else blocks / 2 + i / 2;
        y[at * 64 ..][0..64].* = t;
    }
    @memcpy(x, y);
}

/// `scrypt_romix(work, n)`: scryptROMix (RFC 7914, section 5) on the block `B` at the start
/// of `work`, a bytearray of `128 * r * (n + 2)` bytes that also holds the scratch `Y` and
/// `V`. `n` is a power of two above 1. The result replaces `B`.
fn scryptRomix(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "scrypt_romix", 2, 2);
    const work_v = a.at(0);
    if (!work_v.isRef() or vm.heap.kind(work_v.asRef()) != .bytearray) {
        return vm.typeError("scrypt_romix() needs a bytearray", .{});
    }
    const n: usize = @intCast(try intArg(vm, a.at(1), 1 << 30));
    if (n < 2 or n & (n - 1) != 0) return vm.raiseMsg(.ValueError, "n must be a power of 2");
    const work = seq.bytesOf(vm, work_v);
    const unit = 128 * (n + 2);
    if (work.len == 0 or work.len % unit != 0) return vm.raiseMsg(.ValueError, "bad scrypt work");
    const len = work.len / unit * 128;
    try vm.charge(n * len / 32);
    const x = work[0..len];
    const y = work[len .. 2 * len];
    const v = work[2 * len ..];
    for (0..n) |i| {
        @memcpy(v[i * len ..][0..len], x);
        blockMix(x, y);
    }
    for (0..n) |_| {
        const j: usize = @intCast(std.mem.readInt(u64, x[len - 64 ..][0..8], .little) & (n - 1));
        for (x, v[j * len ..][0..len]) |*b, c| b.* ^= c;
        blockMix(x, y);
    }
    assert(v.len == n * len);
    return .none;
}
