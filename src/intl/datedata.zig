//! The DateTimeFormat tables of the Intl files, as `src/intl/gen/dates.mjs` writes them. A
//! locale file with date data holds its names, its pattern tables cut into rows of 16, its
//! zone names, its calendars and its range tables. `en.zint` holds English, which formats
//! from its own tables, and `zones.zint` the tables every locale shares.
//!
//! A pattern cell is a string id, or `none`. A range cell is a string id in a pattern region,
//! or a pair index in an entry region, or `none`, or `same` (the start alone).

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");

pub const ids = struct {
    pub const names: u16 = 20;
    pub const keys: u16 = 21;
    pub const rows: u16 = 22;
    pub const styles: u16 = 23;
    pub const timez_ex: u16 = 24;
    pub const weekday_ex: u16 = 25;
    pub const zones: u16 = 26;
    pub const local: u16 = 27;
    pub const en_date: u16 = 28;
    pub const en_time: u16 = 29;
    pub const en_style: u16 = 30;
    pub const en_zones: u16 = 31;
    pub const en_alt: u16 = 32;
    pub const cal_info: u16 = 40;
    pub const cal_names: u16 = 41;
    pub const range_info: u16 = 50;
    pub const range_keys: u16 = 51;
    pub const range_rows: u16 = 52;
    pub const range_pairs: u16 = 53;
    pub const tz_zones: u16 = 60;
    pub const tz_aliases: u16 = 61;
    pub const tz_index: u16 = 62;
    pub const tz_history: u16 = 63;
    pub const tz_tuple_at: u16 = 64;
    pub const tz_tuples: u16 = 65;
    pub const tz_names: u16 = 66;
    pub const tz_locales: u16 = 67;
    pub const tz_meta: u16 = 68;
    pub const chinese: u16 = 70;
    pub const dangi: u16 = 71;
    pub const umalqura: u16 = 72;
    pub const islamic: u16 = 73;
};

pub const none: u16 = 0xffff;
pub const same: u16 = 0xfffe;

/// Columns of the names row: months and days in six forms (format long, short, narrow, then
/// stand-alone), eras and day periods in three widths, the two glue sets and the GMT format.
pub const col = struct {
    pub const months: u16 = 0;
    pub const days: u16 = 72;
    pub const eras: u16 = 114;
    pub const ampm: u16 = 120;
    pub const periods: u16 = 122;
    pub const style_glue: u16 = 200;
    pub const glue: u16 = 204;
    pub const gmt: u16 = 208;
};

/// Columns of the keys row: row indices of the date, datez, time and timez tables.
pub const key = struct {
    pub const date: u16 = 0;
    pub const datez: u16 = 54;
    pub const time: u16 = 108;
    pub const timez: u16 = 297;
};

/// Columns of a calendar row.
pub const cal = struct {
    pub const id: u16 = 0;
    pub const has_time: u16 = 1;
    pub const leap: u16 = 2;
    pub const glue: u16 = 3;
    pub const style_glue: u16 = 7;
    pub const styles: u16 = 11;
    pub const months_at: u16 = 15;
    pub const months_len: u16 = 16;
    pub const eras_at: u16 = 17;
    pub const eras_len: u16 = 18;
    pub const years_at: u16 = 19;
    pub const years_len: u16 = 20;
    pub const date: u16 = 21;
    pub const datez: u16 = 75;
    pub const time: u16 = 129;
    pub const timez: u16 = 318;
    pub const time_styles: u16 = 507;
};

/// A file with date tables: its names row, pattern rows and the tables a lookup reads.
pub const Locale = struct {
    file: data.File,
    names: data.Table,

    pub fn open(f: data.File) ?Locale {
        const n = f.table(ids.names) orelse return null;
        assert(n.columns == 210);
        assert(n.rows >= 1);
        return .{ .file = f, .names = n };
    }

    pub fn name(l: Locale, column: u16) []const u8 {
        return l.names.text(0, column);
    }

    /// The pattern in cell `k` of the table whose row indices start at keys column `at`.
    pub fn cell(l: Locale, at: u16, k: u32) ?[]const u8 {
        const keys = l.file.table(ids.keys) orelse return null;
        return rowCell(l.file, keys.cell(0, at + @as(u16, @intCast(k >> 4))), k & 15);
    }

    pub fn style(l: Locale, i: u32) ?[]const u8 {
        const t = l.file.table(ids.styles) orelse return null;
        return pattern(l.file, t.cell(0, @intCast(i)));
    }
};

/// The pattern a cell names, or null for `none`.
pub fn pattern(f: data.File, id: u16) ?[]const u8 {
    if (id == none) return null;
    return f.string(id);
}

/// Cell `i` of pattern row `row` of a file's shared row table.
pub fn rowCell(f: data.File, row: u16, i: u32) ?[]const u8 {
    assert(i < 16);
    const t = f.table(ids.rows) orelse return null;
    if (row >= t.rows) return null;
    return pattern(f, t.cell(row, @intCast(i)));
}

/// The pattern of a sorted (key, pattern) table whose key starts at column `first`, matching
/// the columns before it to `prefix`.
pub fn find(t: data.Table, prefix: ?u16, k: u32) ?[]const u8 {
    const kc: u16 = if (prefix == null) 0 else 1;
    var r: u32 = 0;
    while (r < t.rows) : (r += 1) {
        if (prefix) |p| if (t.cell(r, 0) != p) continue;
        if (t.cell(r, kc) == k) return pattern(t.file, t.cell(r, kc + 1));
    }
    assert(t.columns == kc + 2);
    return null;
}
