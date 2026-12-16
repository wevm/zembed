//! Byte patterns for search and editing. Each bit marks a position before an atom or a
//! branch end. No branch can shift through its end into another branch.
const std = @import("std");
const Bytes = []const u8;
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Mask = u64;

pub const Match = struct { start: u32, end: u32 };

pub const Pattern = struct {
    accept: [256]Mask = @splat(0),
    skip: Mask = 0,
    repeat: Mask = 0,
    starts: Mask = 0,
    anchored: Mask = 0,
    ends: Mask = 0,
    final: Mask = 0,

    // A terminal bit separates adjacent alternatives. Reserve one before each shift.
    pub fn compile(self: *Pattern, source: Bytes, extended: bool, fold: bool) bool {
        self.* = .{};
        var rest = source;
        var bit: Mask = 1;
        while (true) {
            const start = bit;
            const anchored = take(&rest, '^');
            if (anchored) self.anchored |= bit else self.starts |= bit;
            while (rest.len > 0 and rest[0] != '$' and !(extended and rest[0] == '|')) {
                if (bit == 1 << 63) return false;
                const set = atom(&rest, extended, fold) orelse return false;
                for (&self.accept, 0..) |*mask, i| {
                    if (set.isSet(i)) mask.* |= bit;
                }
                if (take(&rest, '*')) {
                    self.skip |= bit;
                    self.repeat |= bit;
                } else if (quantifier(&rest, extended, '+')) {
                    self.repeat |= bit;
                } else if (quantifier(&rest, extended, '?')) {
                    self.skip |= bit;
                }
                bit <<= 1;
            }
            if (take(&rest, '$')) {
                self.final |= bit;
            } else {
                if (bit == start and !anchored) return false;
                self.ends |= bit;
            }
            if (rest.len == 0) break;
            assert(rest.len != 0);
            if (!extended or !take(&rest, '|') or bit == 1 << 63) return false;
            bit <<= 1;
        }
        assert(self.starts | self.anchored != 0);
        assert(self.ends | self.final != 0);
        return true;
    }

    fn close(self: *const Pattern, active: Mask) Mask {
        var result = active;
        var pending = active & self.skip;
        // Every iteration shifts pending positions toward the most significant bit.
        while (pending != 0) {
            pending = (pending << 1) & ~result;
            result |= pending;
            pending &= self.skip;
        }
        return result;
    }

    fn step(self: *const Pattern, active: Mask, byte: u8) Mask {
        const matched = active & self.accept[byte];
        return self.close((matched << 1) | (matched & self.repeat));
    }

    fn finish(self: *const Pattern, line: Bytes, at: u32, whole: bool, word: bool) Mask {
        assert(line.len <= max_len);
        assert(at <= line.len);
        if (at == line.len) return self.ends | self.final;
        if (whole or (word and isWord(line[at]))) return 0;
        return self.ends;
    }

    fn begin(self: *const Pattern, line: Bytes, at: u32, whole: bool, word: bool) Mask {
        assert(line.len <= max_len);
        assert(at <= line.len);
        if (at == 0) return self.starts | self.anchored;
        if (whole or (word and isWord(line[at - 1]))) return 0;
        return self.starts;
    }

    // Line selection merges all live starts in one pass. It needs no match offsets.
    pub fn matches(self: *const Pattern, line: Bytes, whole: bool, word: bool) bool {
        assert(line.len <= max_len);
        var active: Mask = 0;
        var at: u32 = 0;
        const restart = self.close(self.starts);
        while (true) : (at += 1) {
            if (at == 0) active = self.close(self.starts | self.anchored) else if (!whole and
                (!word or !isWord(line[at - 1]))) active |= restart;
            if (active & self.finish(line, at, whole, word) != 0) return true;
            if (at == line.len or (active == 0 and (whole or restart == 0))) return false;
            active = self.step(active, line[at]);
        }
    }

    // Leftmost-longest extraction can revisit a suffix. Charge every revisit across the call.
    pub fn find(
        self: *const Pattern,
        line: Bytes,
        from: u32,
        whole: bool,
        word: bool,
        fuel: *u32,
    ) error{Limit}!?Match {
        assert(line.len <= max_len);
        assert(from <= line.len);
        var start = from;
        while (start <= line.len) : (start += 1) {
            if (start != 0 and (whole or self.starts == 0)) break;
            var active = self.close(self.begin(line, start, whole, word));
            var best: ?Match = null;
            var at = start;
            while (active != 0) : (at += 1) {
                if (fuel.* == 0) return error.Limit;
                fuel.* -= 1;
                if (active & self.finish(line, at, whole, word) != 0) {
                    best = .{ .start = start, .end = at };
                }
                if (at == line.len) break;
                assert(at != line.len);
                active = self.step(active, line[at]);
            }
            if (best != null) return best;
        }
        return null;
    }
};

pub fn isWord(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn take(rest: *Bytes, ch: u8) bool {
    if (rest.len == 0 or rest.*[0] != ch) return false;
    rest.* = rest.*[1..];
    return true;
}

fn quantifier(rest: *Bytes, extended: bool, ch: u8) bool {
    if (extended) return take(rest, ch);
    if (rest.len < 2 or rest.*[0] != '\\' or rest.*[1] != ch) return false;
    rest.* = rest.*[2..];
    return true;
}

const Set = std.StaticBitSet(256);

fn named(set: *Set, rest: *Bytes) bool {
    assert(std.mem.startsWith(u8, rest.*, "[:"));
    const end = std.mem.find(u8, rest.*, ":]") orelse return false;
    if (end < 3) return false;
    assert(end >= 3);
    const name = rest.*[2..end];
    rest.* = rest.*[end + 2 ..];
    const classes = .{
        .{ "alpha", std.ascii.isAlphabetic }, .{ "alnum", std.ascii.isAlphanumeric },
        .{ "digit", std.ascii.isDigit },      .{ "xdigit", std.ascii.isHex },
        .{ "upper", std.ascii.isUpper },      .{ "lower", std.ascii.isLower },
        .{ "space", std.ascii.isWhitespace }, .{ "print", std.ascii.isPrint },
    };
    inline for (classes) |class| {
        if (std.mem.eql(u8, name, class[0])) {
            for (0..128) |i| if (class[1](@intCast(i))) {
                set.set(i);
            };
            return true;
        }
    }
    return false;
}

fn atom(rest: *Bytes, extended: bool, fold: bool) ?Set {
    assert(rest.len != 0);
    if (take(rest, '.')) return .full;
    var set = Set.empty;
    const bracket = take(rest, '[');
    const negate = bracket and take(rest, '^');
    if (bracket) {
        while (rest.len != 0 and rest.*[0] != ']') {
            if (std.mem.startsWith(u8, rest.*, "[:")) {
                if (!named(&set, rest)) return null;
                continue;
            }
            const lo = rest.*[0];
            if (lo == '[' or lo == '\\') return null;
            rest.* = rest.*[1..];
            var hi = lo;
            if (rest.len >= 2 and rest.*[1] != ']' and take(rest, '-')) {
                hi = rest.*[0];
                if (hi < lo or hi == '\\' or hi == '[') return null;
                rest.* = rest.*[1..];
            }
            set.setRangeValue(.{ .start = lo, .end = @as(u16, hi) + 1 }, true);
        }
        if (set.count() == 0 or !take(rest, ']')) return null;
    } else {
        const escaped = take(rest, '\\');
        if (rest.len == 0) return null;
        assert(rest.len != 0);
        assert(rest.len != 0);
        const ch = rest.*[0];
        if (escaped) {
            if (std.mem.findScalar(u8, "^$.[]*\\/", ch) == null and
                !(extended and std.mem.findScalar(u8, "()+?{}|", ch) != null)) return null;
        } else if (ch == '^' or ch == '*' or
            (extended and std.mem.findScalar(u8, "()+?{}|", ch) != null)) return null;
        set.set(ch);
        rest.* = rest.*[1..];
    }
    if (fold) {
        for ('A'..'Z' + 1) |upper| {
            const lower = upper + 32;
            if (set.isSet(upper)) set.set(lower);
            if (set.isSet(lower)) set.set(upper);
        }
    }
    if (negate) set.toggleAll();
    return set;
}
