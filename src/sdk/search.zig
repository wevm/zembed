//! The guest's `search`: it ranks a runtime's custom tool actions for a query, so a harness
//! can declare a few tools to its model and let scripts find the rest.
//!
//! Ranking follows OpenCode's Code Mode catalog search (`rank` in
//! `packages/codemode/src/codemode/tool-runtime.ts` at anomalyco/opencode `c16e89ba`), which
//! its authors compared with other rankers on an 11,000-tool catalog. It is field-weighted
//! BM25 with k1 1.2 and b 0.75 over four fields: the action's name (weight 3), its tool's name
//! (2), its description (1), and its input's property names (0.3). Statistics come from every
//! action the run may call, also under a `namespace`. A query word of four or more letters
//! also matches longer words it starts with, at 0.3 of the weight, and each action counts a
//! query word once, through its best match. A score grows by half over the words in the
//! action's name, so a short name wins a tie.
//!
//! Words split at non-alphanumerics and at a lowercase letter or digit before a capital, and a
//! camel-case run also counts whole. They lose plural endings as OpenCode strips them. Unlike
//! OpenCode, a run of non-ASCII bytes stays one word without case folding, since the core
//! links no Unicode word segmenter. OpenCode's fifth field, a namespace's description, has no
//! counterpart, since a Zembed tool has no description of its own.
//!
//! A query that names an action's path, with or without `tools.`, returns that action alone.
//! A query without words lists the actions in path order. `namespace` keeps one tool's
//! actions, or one action by its path. A page with more after it names the next `offset`.
//!
//! Pure: every function allocates from the caller's arena and returns slices into it.
const std = @import("std");
const declarations = @import("declarations.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The most actions one page returns, and the page size when the input names none.
pub const max_limit: u32 = 50;
pub const default_limit: u32 = 10;
/// The longest query, in bytes, which bounds the query's words.
const max_query: u32 = 1024;

const k1: f64 = 1.2;
const b: f64 = 0.75;
const brevity: f64 = 0.5;
const prefix_weight: f64 = 0.3;
const prefix_min: u32 = 4;

/// One action the run may call.
pub const Entry = struct {
    /// The tool's name, which `namespace` matches.
    tool: []const u8,
    action: []const u8,
    description: []const u8 = "",
    /// The input's JSON Schema as JSON text, which creation validated, or null for none.
    schema: ?[]const u8 = null,
    /// Its tool answers at once, so the action returns a value instead of a promise.
    sync: bool = false,
};

pub const Request = struct {
    query: []const u8 = "",
    namespace: ?[]const u8 = null,
    limit: u32 = default_limit,
    offset: u32 = 0,
};

pub const Error = error{ OutOfMemory, InvalidInput };

/// The weights of an action's name, its tool's name, its description and its parameter names,
/// in the order `documentOf` reads them.
const weights = [_]f64{ 3, 2, 1, 0.3 };
const field_count = weights.len;

/// The request in a guest's input: a query string, null for none, or an object with `query`,
/// `namespace`, `limit` and `offset`. `error.InvalidInput` reports any other input.
pub fn parseRequest(arena: Allocator, input: []const u8) Error!Request {
    const root = declarations.parse(arena, input) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSchema => error.InvalidInput,
    };
    var request: Request = .{};
    switch (root) {
        .null => {},
        .string => |text| request.query = text,
        .object => |members| for (members) |member| {
            const value = member.value;
            if (std.mem.eql(u8, member.key, "query") and value == .string) {
                request.query = value.string;
            } else if (std.mem.eql(u8, member.key, "namespace") and value == .string) {
                request.namespace = value.string;
            } else if (std.mem.eql(u8, member.key, "limit") and value == .number) {
                request.limit = try whole(value.number);
                if (request.limit < 1 or request.limit > max_limit) return error.InvalidInput;
            } else if (std.mem.eql(u8, member.key, "offset") and value == .number) {
                request.offset = try whole(value.number);
            } else return error.InvalidInput;
        },
        else => return error.InvalidInput,
    }
    if (request.query.len > max_query) return error.InvalidInput;
    assert(request.limit >= 1);
    assert(request.limit <= max_limit);
    return request;
}

/// A JSON number as a count: a whole number from 0 to 2^32 - 1, written without a fraction.
fn whole(number: []const u8) Error!u32 {
    assert(number.len > 0);
    return std.fmt.parseInt(u32, number, 10) catch error.InvalidInput;
}

/// The page of `entries` that `request` selects, as JSON:
/// `{"items":[{"path","signature","description"}],"remaining":N,"next":{"offset":N}|null}`.
pub fn run(arena: Allocator, entries: []const Entry, request: Request) Error![]const u8 {
    assert(request.limit >= 1);
    assert(request.limit <= max_limit);
    const namespace = if (request.namespace) |name| bare(name) else null;
    const query = bare(std.mem.trim(u8, request.query, " \t\r\n"));
    for (entries) |entry| {
        if (!pathIs(entry, query) or !inScope(entry, namespace)) continue;
        return write(arena, &.{entry}, 0, 1);
    }
    const terms = try words(arena, query);
    const ordered = if (terms.len == 0)
        try byPath(arena, entries)
    else
        try rank(arena, entries, terms);
    var scoped: std.ArrayList(Entry) = .empty;
    for (ordered) |entry| if (inScope(entry, namespace)) try scoped.append(arena, entry);
    const total: u32 = @intCast(scoped.items.len);
    const start = @min(request.offset, total);
    const end = @min(start + request.limit, total);
    return write(arena, scoped.items[start..end], total - end, end);
}

fn bare(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "tools.")) path["tools.".len..] else path;
}

/// Whether `entry` is in `namespace`: its tool, or its own path.
fn inScope(entry: Entry, namespace: ?[]const u8) bool {
    assert(entry.tool.len > 0);
    const name = namespace orelse return true;
    return std.mem.eql(u8, entry.tool, name) or pathIs(entry, name);
}

fn pathIs(entry: Entry, path: []const u8) bool {
    assert(entry.tool.len > 0);
    assert(entry.action.len > 0);
    if (path.len != entry.tool.len + 1 + entry.action.len) return false;
    return std.mem.startsWith(u8, path, entry.tool) and path[entry.tool.len] == '.' and
        std.mem.endsWith(u8, path, entry.action);
}

fn lessPath(_: void, left: Entry, right: Entry) bool {
    const order = std.mem.order(u8, left.tool, right.tool);
    if (order != .eq) return order == .lt;
    return std.mem.order(u8, left.action, right.action) == .lt;
}

fn byPath(arena: Allocator, entries: []const Entry) Error![]const Entry {
    const sorted = try arena.dupe(Entry, entries);
    std.sort.heap(Entry, sorted, {}, lessPath);
    assert(sorted.len == entries.len);
    return sorted;
}

/// An entry's words by field, as ids in the `Index`, and the count of words in its action's
/// name.
const Document = struct {
    fields: [field_count][]const u32,
    name_words: u32,
};

/// The entries' words, numbered in first-seen order, with how many entries hold each.
const Index = struct {
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    words: std.ArrayList([]const u8) = .empty,
    holders: std.ArrayList(u32) = .empty,
    /// One more than the last document that counted each word, so a document counts it once.
    counted: std.ArrayList(u32) = .empty,

    fn intern(index: *Index, arena: Allocator, word: []const u8, document: u32) Error!u32 {
        assert(word.len > 0);
        const slot = try index.ids.getOrPut(arena, word);
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(index.words.items.len);
            try index.words.append(arena, word);
            try index.holders.append(arena, 0);
            try index.counted.append(arena, 0);
        }
        const id = slot.value_ptr.*;
        if (index.counted.items[id] != document + 1) {
            index.counted.items[id] = document + 1;
            index.holders.items[id] += 1;
        }
        assert(index.holders.items[id] <= document + 1);
        return id;
    }
};

/// What scoring one query word reads: each word's match factor for it, 0 for none.
const Corpus = struct {
    holders: []const u32,
    factors: []const f64,
    average: [field_count]f64,
    documents: f64,
};

const Scored = struct { entry: Entry, score: f64 };

fn moreRelevant(_: void, left: Scored, right: Scored) bool {
    if (left.score != right.score) return left.score > right.score;
    return lessPath({}, left.entry, right.entry);
}

/// The entries with a positive score for `terms`, best first, ties in path order.
fn rank(arena: Allocator, entries: []const Entry, terms: []const []const u8) Error![]const Entry {
    assert(terms.len > 0);
    var index: Index = .{};
    const documents = try arena.alloc(Document, entries.len);
    var average: [field_count]f64 = @splat(0);
    for (entries, documents, 0..) |entry, *document, i| {
        document.* = try documentOf(arena, &index, entry, @intCast(i));
        for (document.fields, &average) |list, *sum| sum.* += @floatFromInt(list.len);
    }
    const count: f64 = @floatFromInt(entries.len);
    for (&average) |*sum| sum.* = if (sum.* == 0) 1 else sum.* / count;
    const factors = try arena.alloc(f64, index.words.items.len);
    const scores = try arena.alloc(f64, entries.len);
    @memset(scores, 0);
    var matched: std.ArrayList(Match) = .empty;
    for (terms) |term| {
        for (index.words.items, factors) |word, *factor| factor.* = matchFactor(word, term);
        const corpus: Corpus = .{
            .holders = index.holders.items,
            .factors = factors,
            .average = average,
            .documents = count,
        };
        for (documents, scores) |document, *score|
            score.* += try termScore(arena, &matched, document, corpus);
    }
    var scored: std.ArrayList(Scored) = .empty;
    for (entries, documents, scores) |entry, document, score| {
        if (score <= 0) continue;
        const name_words: f64 = @floatFromInt(@max(1, document.name_words));
        try scored.append(arena, .{ .entry = entry, .score = score * (1 + brevity / name_words) });
    }
    std.sort.heap(Scored, scored.items, {}, moreRelevant);
    const ranked = try arena.alloc(Entry, scored.items.len);
    for (scored.items, ranked) |item, *entry| entry.* = item.entry;
    assert(ranked.len <= entries.len);
    return ranked;
}

fn documentOf(arena: Allocator, index: *Index, entry: Entry, number: u32) Error!Document {
    const parameters = try parameterText(arena, entry.schema);
    const texts: [field_count][]const u8 = .{
        entry.action,
        entry.tool,
        entry.description,
        parameters,
    };
    var document: Document = undefined;
    for (texts, &document.fields) |text, *field| {
        const list = try words(arena, text);
        const ids = try arena.alloc(u32, list.len);
        for (list, ids) |word, *id| id.* = try index.intern(arena, word, number);
        field.* = ids;
    }
    // The name field holds the whole camel-case run too, which is not a word of the name.
    document.name_words = countSplit(entry.action);
    assert(document.fields[0].len >= document.name_words);
    return document;
}

/// How much `word` matches the query word `term`: 1 for itself, `prefix_weight` for a longer
/// word it starts, and 0 for no match.
fn matchFactor(word: []const u8, term: []const u8) f64 {
    assert(word.len > 0);
    assert(term.len > 0);
    if (std.mem.eql(u8, word, term)) return 1;
    const longer = term.len >= prefix_min and word.len > term.len;
    return if (longer and std.mem.startsWith(u8, word, term)) prefix_weight else 0;
}

/// A matched word and its field-weighted, length-normalized term frequency in one document.
const Match = struct { id: u32, weight: f64 };

/// The BM25 score of one query word in one document, through its best-scoring match.
/// `matched` is scratch the caller reuses across documents.
fn termScore(
    arena: Allocator,
    matched: *std.ArrayList(Match),
    document: Document,
    corpus: Corpus,
) Error!f64 {
    assert(corpus.documents > 0);
    matched.clearRetainingCapacity();
    for (document.fields, 0..) |list, i| {
        const length: f64 = @floatFromInt(list.len);
        const norm = 1 - b + b * length / corpus.average[i];
        for (list) |id| {
            if (corpus.factors[id] == 0) continue;
            const slot = for (matched.items) |*item| {
                if (item.id == id) break item;
            } else slot: {
                try matched.append(arena, .{ .id = id, .weight = 0 });
                break :slot &matched.items[matched.items.len - 1];
            };
            slot.weight += weights[i] / norm;
        }
    }
    var best: f64 = 0;
    for (matched.items) |item| {
        const holders: f64 = @floatFromInt(corpus.holders[item.id]);
        const n = corpus.documents;
        const idf = @log(1 + (n - holders + 0.5) / (holders + 0.5));
        const score = corpus.factors[item.id] * idf * item.weight * (k1 + 1) / (item.weight + k1);
        best = @max(best, score);
    }
    assert(best >= 0);
    return best;
}

/// The property names of a schema's top-level `properties`, space-separated. OpenCode leaves
/// out their descriptions, which held half of all words and did not improve its ranking.
fn parameterText(arena: Allocator, schema: ?[]const u8) Error![]const u8 {
    const text = schema orelse return "";
    const root = declarations.parse(arena, text) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSchema => "",
    };
    const properties = root.get("properties") orelse return "";
    if (properties != .object) return "";
    var out: std.ArrayList(u8) = .empty;
    for (properties.object) |member| {
        try out.appendSlice(arena, member.key);
        try out.append(arena, ' ');
    }
    assert(out.items.len >= properties.object.len);
    return out.items;
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// A camel-case boundary: a lowercase letter or digit before a capital.
fn boundary(text: []const u8, i: usize) bool {
    assert(i > 0);
    assert(i < text.len);
    const before = text[i - 1];
    return (std.ascii.isLower(before) or std.ascii.isDigit(before)) and std.ascii.isUpper(text[i]);
}

/// The searchable words of `text`: its split words, then each camel-case run whole, all
/// lowercased and stemmed. The words are slices of one lowercase copy of `text`.
fn words(arena: Allocator, text: []const u8) Error![]const []const u8 {
    const lower = try std.ascii.allocLowerString(arena, text);
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (!isWordByte(text[i])) {
            i += 1;
            continue;
        }
        const start = i;
        var camel = false;
        while (i < text.len and isWordByte(text[i])) : (i += 1) {
            if (i > start and boundary(text, i)) camel = true;
        }
        var from = start;
        for (start + 1..i) |at| if (boundary(text, at)) {
            try out.append(arena, try stem(arena, lower[from..at]));
            from = at;
        };
        try out.append(arena, try stem(arena, lower[from..i]));
        if (camel) try out.append(arena, try stem(arena, lower[start..i]));
    }
    assert(i == text.len);
    return out.items;
}

/// The count of split words in `text`, without the whole camel-case runs.
fn countSplit(text: []const u8) u32 {
    var count: u32 = 0;
    for (text, 0..) |c, i| {
        if (!isWordByte(c)) continue;
        const starts = i == 0 or !isWordByte(text[i - 1]);
        count += @intFromBool(starts or boundary(text, i));
    }
    assert(count <= text.len);
    return count;
}

/// `word`, which is lowercase, without a plural ending: `settings`, `statuses` and `vms` lose
/// theirs, and `entries` becomes `entry` in a copy, since `word` shares its bytes.
fn stem(arena: Allocator, word: []const u8) Error![]const u8 {
    assert(word.len > 0);
    const n = word.len;
    if (n > 4 and std.mem.endsWith(u8, word, "ies")) {
        const copy = try arena.dupe(u8, word[0 .. n - 2]);
        copy[n - 3] = 'y';
        return copy;
    }
    for ([_][]const u8{ "sses", "shes", "ches", "xes", "zes", "uses" }) |ending| {
        if (n > 4 and std.mem.endsWith(u8, word, ending)) return word[0 .. n - 2];
    }
    const keeps = std.mem.endsWith(u8, word, "ss") or std.mem.endsWith(u8, word, "us") or
        std.mem.endsWith(u8, word, "is");
    if (n > 2 and word[n - 1] == 's' and !keeps) return word[0 .. n - 1];
    return word;
}

/// The call of `entry` as the declarations write it, such as
/// `tools.market.quote(input: number): Promise<unknown>`. Only a page's items render one.
fn signature(arena: Allocator, entry: Entry) Error![]const u8 {
    assert(entry.tool.len > 0);
    const typed = if (entry.schema) |schema| declarations.typeOf(arena, schema) else "unknown";
    const input = typed catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSchema => unreachable,
    };
    const parameter = if (entry.schema == null) "input?: " else "input: ";
    const output = if (entry.sync) "unknown" else "Promise<unknown>";
    const text = try arena.print("tools.{s}.{s}({s}{s}): {s}", .{
        entry.tool, entry.action, parameter, input, output,
    });
    assert(text.len > entry.tool.len);
    return text;
}

fn write(arena: Allocator, items: []const Entry, remaining: u32, end: u32) Error![]const u8 {
    assert(end >= items.len);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll("{\"items\":[") catch return error.OutOfMemory;
    for (items, 0..) |item, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        w.print("{{\"path\":\"tools.{s}.{s}\",\"signature\":{f},\"description\":{f}}}", .{
            item.tool,
            item.action,
            std.json.fmt(try signature(arena, item), .{}),
            std.json.fmt(item.description, .{}),
        }) catch return error.OutOfMemory;
    }
    w.print("],\"remaining\":{d},\"next\":", .{remaining}) catch return error.OutOfMemory;
    if (remaining == 0) {
        w.writeAll("null}") catch return error.OutOfMemory;
    } else {
        w.print("{{\"offset\":{d}}}}}", .{end}) catch return error.OutOfMemory;
    }
    assert(out.written().len > 0);
    return out.written();
}
