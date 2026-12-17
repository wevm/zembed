//! Prints a function as bash 5.3 shows it in `declare -f` and `type`: one command per line,
//! four spaces per level, `;` after each command, and here-document bodies after their
//! line. bash 5.3, print_cmd.c, `named_function_string` and `make_command_string_internal`.
//!
//! bash's printer recurses over its command tree. This one keeps an explicit stack of
//! tasks, each a command, a list, or a piece of text, so the same order of output comes
//! from a bounded loop. `elif` prints as a nested `if` in `else`, since bash's parser
//! builds it that way.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const syntax = @import("syntax.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Command = syntax.Command;
const Redirect = syntax.Redirect;

/// The most tasks the printer holds at once.
const max_tasks = 1 << 16;

const Task = union(enum) {
    command: *const Command,
    /// A list from its element `at`, entered when `at` is 0.
    list: struct { cmds: []const Command, at: u32 },
    /// The connector after a list element, and whether another element follows.
    link: struct { link: syntax.Link, more: bool },
    /// Ends a list of more than one element.
    list_end,
    text: Bytes,
    newline: Bytes,
    semicolon,
    indent: i32,
    skip,
    deferred,
    /// The words after `then`, `do` and `in`, which print `do` or `then` after a here-doc.
    keyword: Bytes,
    redirects: []const Redirect,
    reset_heredoc,
};

const Printer = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    tasks: std.ArrayList(Task) = .empty,
    indentation: i32 = 0,
    skip: u32 = 0,
    connection: u32 = 0,
    was_heredoc: bool = false,
    deferred_docs: std.ArrayList(*const syntax.Heredoc) = .empty,

    fn text(p: *Printer, s: Bytes) Allocator.Error!void {
        assert(p.out.items.len <= max_len);
        assert(s.len <= max_len);
        try p.out.appendSlice(p.a, s);
    }

    fn indent(p: *Printer) Allocator.Error!void {
        assert(p.out.items.len <= max_len);
        assert(p.indentation >= 0);
        try p.out.appendNTimes(p.a, ' ', @intCast(p.indentation));
    }

    fn newline(p: *Printer, s: Bytes) Allocator.Error!void {
        assert(p.out.items.len <= max_len);
        assert(s.len <= max_len);
        try p.text("\n");
        try p.indent();
        try p.text(s);
    }

    fn semicolon(p: *Printer) Allocator.Error!void {
        assert(p.out.items.len <= max_len);
        assert(p.tasks.items.len <= max_len);
        const o = p.out.items;
        if (o.len > 0 and o[o.len - 1] == '\n') return;
        if (o.len > 1 and o[o.len - 1] == '&' and o[o.len - 2] == ' ') return;
        try p.text(";");
    }

    /// Pushes tasks so that the first one given runs first.
    fn push(p: *Printer, tasks: []const Task) Allocator.Error!void {
        assert(tasks.len <= max_len);
        if (p.tasks.items.len + tasks.len > max_tasks) return error.OutOfMemory;
        var k = tasks.len;
        while (k > 0) {
            k -= 1;
            try p.tasks.append(p.a, tasks[k]);
        }
        assert(p.tasks.items.len <= max_tasks);
    }

    /// Prints the bodies of deferred here-documents after `connector`.
    fn deferred(p: *Printer, connector: Bytes) Allocator.Error!void {
        assert(p.out.items.len <= max_len);
        assert(connector.len <= max_len);
        const shows = connector.len > 0 and (connector[0] != ';' or connector.len > 1);
        if (shows) try p.text(connector);
        if (p.deferred_docs.items.len == 0) return;
        assert(p.deferred_docs.items.len != 0);
        try p.text("\n");
        for (p.deferred_docs.items) |doc| {
            try p.text(doc.body);
            try p.text(doc.delimiter);
            try p.text("\n");
        }
        if (shows) try p.text(" ");
        p.deferred_docs.clearRetainingCapacity();
        p.was_heredoc = true;
    }
};

/// Returns a function as `declare -f` prints it, without the final newline.
pub fn function(a: Allocator, name: Bytes, body: *const Command) Allocator.Error!Bytes {
    assert(name.len <= max_len);
    var p: Printer = .{ .a = a };
    // bash prints a top-level function without the keyword, whatever its name.
    try p.text(name);
    try p.text(" () \n{ \n");
    p.indentation = 4;
    const group = body.kind == .group;
    const redirected = group and body.redirects.len > 0;
    if (redirected) try p.push(&.{.{ .redirects = body.redirects }});
    try p.push(&.{ .deferred, .{ .indent = -4 }, .{ .newline = if (redirected) "} " else "}" } });
    if (group) {
        try p.push(&.{.{ .list = .{ .cmds = body.kind.group, .at = 0 } }});
    } else try p.push(&.{.{ .command = body }});
    try run(&p);
    assert(p.indentation == 0);
    return p.out.items;
}

/// Returns an asynchronous list as `jobs` prints it, without its final `&`.
pub fn job(a: Allocator, cmds: []const Command) Allocator.Error!Bytes {
    assert(cmds.len > 0);
    const copy = try a.dupe(Command, cmds);
    copy[copy.len - 1].next = .end;
    var p: Printer = .{ .a = a };
    try p.push(&.{.{ .list = .{ .cmds = copy, .at = 0 } }});
    try run(&p);
    assert(p.indentation == 0);
    if (std.mem.indexOf(u8, p.out.items, "<<") != null) return p.out.items;
    return flatten(a, p.out.items);
}

/// Joins printed lines into one, as `jobs` shows a job: a line that ends a command takes
/// `;` before the next, and one that opens a construct takes a space.
fn flatten(a: Allocator, text: Bytes) Allocator.Error!Bytes {
    assert(text.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    // The line after `case WORD in` or after `;;` is a pattern, which a space follows.
    var pattern = false;
    var after_pattern = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " ");
        if (line.len == 0) continue;
        if (after_pattern) {
            try out.append(a, ' ');
        } else if (!first) {
            const prev = std.mem.trimEnd(u8, out.items, " ");
            const ends = [_]Bytes{ ";", "&", "{", "(", "|", " then", " do", " else", " in" };
            const opens = for (ends) |end| {
                if (std.mem.endsWith(u8, prev, end)) break true;
                if (end[0] == ' ' and std.mem.eql(u8, prev, end[1..])) break true;
            } else false;
            const closes = std.mem.startsWith(u8, line, ";;");
            try out.appendSlice(a, if (opens or closes) " " else "; ");
        }
        first = false;
        try out.appendSlice(a, line);
        after_pattern = pattern and std.mem.endsWith(u8, line, ")");
        const opens_case = std.mem.startsWith(u8, line, "case ") and
            std.mem.endsWith(u8, line, " in");
        pattern = opens_case or std.mem.startsWith(u8, line, ";;");
    }
    assert(out.items.len <= text.len * 2);
    return out.items;
}

fn run(p: *Printer) Allocator.Error!void {
    assert(p.out.items.len <= max_len);
    assert(p.tasks.items.len <= max_len);
    for (0..max_tasks * 4) |_| {
        const task = p.tasks.pop() orelse return;
        switch (task) {
            .command => |c| try command(p, c),
            .list => |l| try list(p, l.cmds, l.at),
            .link => |l| try link(p, l.link, l.more),
            .list_end => {
                if (p.connection == 1) try p.deferred("");
                p.connection -= 1;
            },
            .text => |s| try p.text(s),
            .newline => |s| try p.newline(s),
            .semicolon => try p.semicolon(),
            .indent => |n| p.indentation += n,
            .skip => p.skip += 1,
            .deferred => try p.deferred(""),
            .keyword => |s| if (p.was_heredoc) {
                try p.indent();
                try p.text(s[1..]);
                p.was_heredoc = false;
            } else try p.text(s),
            .redirects => |r| try redirects(p, r),
            .reset_heredoc => p.was_heredoc = false,
        }
    }
    unreachable;
}

fn list(p: *Printer, cmds: []const Command, at: u32) Allocator.Error!void {
    assert(cmds.len <= max_len);
    if (cmds.len == 0) return;
    assert(cmds.len != 0);
    assert(at < cmds.len);
    const last = cmds[cmds.len - 1];
    const connected = cmds.len > 1 or last.next == .background;
    if (!connected) return p.push(&.{.{ .command = &cmds[0] }});
    if (at == 0) {
        if (p.skip > 0) p.skip -= 1 else try p.indent();
        p.skip += 1;
        p.connection += 1;
    }
    const more = at + 1 < cmds.len;
    if (more) return p.push(&.{
        .{ .command = &cmds[at] },
        .{ .link = .{ .link = cmds[at].next, .more = true } },
        .{ .list = .{ .cmds = cmds, .at = at + 1 } },
    });
    if (cmds[at].next == .background) return p.push(&.{
        .{ .command = &cmds[at] },
        .{ .link = .{ .link = .background, .more = false } },
        .list_end,
    });
    try p.push(&.{ .{ .command = &cmds[at] }, .list_end });
}

fn link(p: *Printer, l: syntax.Link, more: bool) Allocator.Error!void {
    assert(p.out.items.len <= max_len);
    switch (l) {
        .pipe, .pipe_both, .background => {
            if (l == .pipe_both) try p.text(" 2>&1");
            try p.deferred(if (l == .background) " &" else " |");
            if (l != .background or more) {
                try p.text(" ");
                p.skip += 1;
            }
        },
        .and_if, .or_if => {
            try p.deferred(if (l == .and_if) " && " else " || ");
            if (more) p.skip += 1;
        },
        .seq, .end => {
            if (p.deferred_docs.items.len > 0) {
                try p.deferred("");
            } else if (p.was_heredoc) {
                p.was_heredoc = false;
            } else try p.text(";");
            try p.text("\n");
        },
    }
    assert(p.indentation >= 0);
}

fn joined(p: *Printer, words: []const syntax.Word, sep: Bytes) Allocator.Error!void {
    assert(words.len <= max_len);
    assert(sep.len <= max_len);
    for (words, 0..) |w, k| {
        if (k > 0) try p.text(sep);
        try p.text(w.raw);
    }
}

fn command(p: *Printer, c: *const Command) Allocator.Error!void {
    assert(p.out.items.len <= max_len);
    assert(p.tasks.items.len <= max_len);
    if (p.skip > 0) p.skip -= 1 else try p.indent();
    if (c.time) try p.text("time ");
    if (c.negate) try p.text("! ");
    // A compound command's redirections print after the tasks it pushes, so they go first.
    if (c.kind != .simple and c.redirects.len > 0)
        try p.push(&.{ .{ .text = " " }, .{ .redirects = c.redirects } });
    switch (c.kind) {
        .simple => |words| {
            try joined(p, words, " ");
            if (c.redirects.len == 0) return;
            assert(c.redirects.len != 0);
            if (words.len > 0) try p.text(" ");
            return redirects(p, c.redirects);
        },
        .group => |body| try p.push(&.{
            .{ .text = "{ \n" }, .{ .indent = 4 },  .{ .list = .{ .cmds = body, .at = 0 } },
            .deferred,           .{ .indent = -4 }, .{ .newline = "}" },
            .reset_heredoc,
        }),
        .subshell => |body| try p.push(&.{
            .{ .text = "( " }, .skip,             .{ .list = .{ .cmds = body, .at = 0 } },
            .deferred,         .{ .text = " )" }, .reset_heredoc,
        }),
        .@"if" => |x| try ifCommand(p, c, x.clauses, x.otherwise),
        .loop => |x| try p.push(&.{
            .{ .text = if (x.until) "until " else "while " },
            .skip,
            .{ .list = .{ .cmds = x.cond, .at = 0 } },
            .deferred,
            .semicolon,
            .{ .keyword = " do\n" },
            .{ .indent = 4 },
            .{ .list = .{ .cmds = x.body, .at = 0 } },
            .deferred,
            .{ .indent = -4 },
            .semicolon,
            .{ .newline = "done" },
        }),
        .@"for" => |x| {
            try p.text(if (x.select) "select " else "for ");
            try p.text(x.name);
            try p.text(" in ");
            if (x.words) |words| try joined(p, words, " ") else try p.text("\"$@\"");
            try p.text(";");
            try loopBody(p, x.body);
        },
        .arith_for => |x| {
            try p.out.print(p.a, "for (({s}; {s}; {s}))", .{ x.init, x.cond, x.step });
            try loopBody(p, x.body);
        },
        .case => |x| try caseCommand(p, x.word, x.items),
        .function => |f| try nested(p, f.name, f.body),
        .cond => |tokens| {
            try p.text("[[ ");
            for (tokens, 0..) |t, k| {
                if (k > 0) try p.text(" ");
                try p.text(t.word.raw);
            }
            try p.text(" ]]");
        },
        .arith => |expr| try p.out.print(p.a, "(({s}))", .{expr}),
    }
}

fn loopBody(p: *Printer, body: []const Command) Allocator.Error!void {
    assert(body.len <= max_len);
    assert(p.indentation >= 0);
    try p.push(&.{
        .{ .newline = "do\n" },
        .{ .indent = 4 },
        .{ .list = .{ .cmds = body, .at = 0 } },
        .deferred,
        .semicolon,
        .{ .indent = -4 },
        .{ .newline = "done" },
    });
}

fn ifCommand(
    p: *Printer,
    c: *const Command,
    clauses: []const syntax.Clause,
    otherwise: ?[]const Command,
) Allocator.Error!void {
    assert(clauses.len <= max_len);
    assert(clauses.len > 0);
    const first = clauses[0];
    const rest = clauses[1..];
    assert(rest.len <= clauses.len);
    const has_else = rest.len > 0 or otherwise != null;
    try p.push(&.{ .semicolon, .{ .newline = "fi" } });
    if (has_else) {
        const inner: Task = if (rest.len > 0) blk: {
            // Bash's parser turns `elif` into an `if` inside `else`.
            const nested_if = try p.a.create(Command);
            const fields = try p.a.create(syntax.If);
            fields.* = .{ .clauses = rest, .otherwise = otherwise };
            const kind: syntax.Kind = .{ .@"if" = fields };
            nested_if.* = .{ .kind = kind, .line = c.line };
            break :blk .{ .command = nested_if };
        } else .{ .list = .{ .cmds = otherwise.?, .at = 0 } };
        try p.push(&.{
            .semicolon,
            .{ .newline = "else\n" },
            .{ .indent = 4 },
            inner,
            .deferred,
            .{ .indent = -4 },
        });
    }
    try p.push(&.{
        .{ .text = "if " },
        .skip,
        .{ .list = .{ .cmds = first.cond, .at = 0 } },
        .deferred,
        .semicolon,
        .{ .keyword = " then\n" },
        .{ .indent = 4 },
        .{ .list = .{ .cmds = first.body, .at = 0 } },
        .deferred,
        .{ .indent = -4 },
    });
}

fn caseCommand(
    p: *Printer,
    word: syntax.Word,
    items: []const syntax.CaseItem,
) Allocator.Error!void {
    assert(p.out.items.len <= max_len);
    assert(items.len <= max_len);
    try p.text("case ");
    try p.text(word.raw);
    try p.text(" in ");
    try p.push(&.{ .{ .indent = -4 }, .{ .newline = "esac" } });
    var k = items.len;
    while (k > 0) {
        k -= 1;
        const item = items[k];
        var head: std.ArrayList(u8) = .empty;
        if (item.patterns.len > 0 and std.mem.eql(u8, item.patterns[0].raw, "esac"))
            try head.append(p.a, '(');
        for (item.patterns, 0..) |w, n| {
            if (n > 0) try head.appendSlice(p.a, " | ");
            try head.appendSlice(p.a, w.raw);
            assert(head.items.len >= w.raw.len);
        }
        try head.appendSlice(p.a, ")\n");
        try p.push(&.{
            .{ .newline = "" },
            .{ .text = head.items },
            .{ .indent = 4 },
            .{ .list = .{ .cmds = item.body, .at = 0 } },
            .{ .indent = -4 },
            .deferred,
            .{ .newline = switch (item.next) {
                .stop => ";;",
                .fall => ";&",
                .retest => ";;&",
            } },
        });
    }
    try p.push(&.{.{ .indent = 4 }});
}

/// A function defined inside a function, as bash's print_function_def writes it.
fn nested(p: *Printer, name: Bytes, body: *const Command) Allocator.Error!void {
    assert(name.len <= max_len);
    assert(name.len > 0);
    try p.text("function ");
    try p.text(name);
    try p.text(" () \n");
    try p.indent();
    try p.text("{ \n");
    const inner: Task = if (body.kind == .group)
        .{ .list = .{ .cmds = body.kind.group, .at = 0 } }
    else
        .{ .command = body };
    const closing: Bytes = if (body.kind == .group and body.redirects.len > 0) "} " else "}";
    if (body.kind == .group and body.redirects.len > 0)
        try p.push(&.{.{ .redirects = body.redirects }});
    try p.push(&.{
        .{ .indent = 4 },
        inner,
        .deferred,
        .{ .indent = -4 },
        .{ .newline = closing },
        .reset_heredoc,
    });
}

fn fdPrefix(p: *Printer, r: Redirect, default: u32) Allocator.Error!void {
    assert(p.out.items.len <= max_len);
    assert(p.tasks.items.len <= max_len);
    if (r.fd_var) |v| return p.out.print(p.a, "{{{s}}}", .{v});
    if (r.fd) |fd| if (fd != default) try p.out.print(p.a, "{d}", .{fd});
}

fn isNumber(s: Bytes) bool {
    assert(s.len <= max_len);
    if (s.len == 0) return false;
    assert(s.len != 0);
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn redirection(p: *Printer, r: Redirect) Allocator.Error!void {
    assert(p.out.items.len <= max_len);
    assert(p.tasks.items.len <= max_len);
    const t = r.target.raw;
    switch (r.op) {
        .read, .write, .append, .clobber, .read_write, .herestring => {
            const reads = r.op == .read or r.op == .read_write or r.op == .herestring;
            try fdPrefix(p, r, if (reads) 0 else 1);
            try p.text(switch (r.op) {
                .read => "< ",
                .write => "> ",
                .append => ">> ",
                .clobber => ">| ",
                .read_write => "<> ",
                else => "<<< ",
            });
            try p.text(t);
        },
        .dup_in, .dup_out => {
            const default: u32 = if (r.op == .dup_in) 0 else 1;
            const op: Bytes = if (r.op == .dup_in) "<&" else ">&";
            const fixed = isNumber(t) or std.mem.eql(u8, t, "-") or
                (t.len > 1 and t[t.len - 1] == '-' and isNumber(t[0 .. t.len - 1]));
            if (fixed) {
                if (r.fd_var) |v| {
                    try p.out.print(p.a, "{{{s}}}", .{v});
                } else try p.out.print(p.a, "{d}", .{r.fd orelse default});
                try p.text(if (std.mem.eql(u8, t, "-")) ">&" else op);
            } else {
                try fdPrefix(p, r, default);
                try p.text(op);
            }
            try p.text(t);
        },
        .both => {
            try p.text("&> ");
            try p.text(t);
        },
        .both_append => {
            try p.text("&>> ");
            try p.text(t);
        },
        .heredoc => {
            const doc = r.heredoc.?;
            try fdPrefix(p, r, 0);
            try p.text(if (doc.strip) "<<-" else "<<");
            if (doc.quoted) {
                try p.out.print(p.a, "'{s}'", .{doc.delimiter});
            } else try p.text(doc.delimiter);
        },
    }
}

fn redirects(p: *Printer, list_: []const Redirect) Allocator.Error!void {
    assert(p.out.items.len <= max_len);
    assert(list_.len <= max_len);
    p.was_heredoc = false;
    var docs: std.ArrayList(*const syntax.Heredoc) = .empty;
    for (list_, 0..) |r, k| {
        if (k > 0) try p.text(" ");
        try redirection(p, r);
        if (r.op == .heredoc) try docs.append(p.a, r.heredoc.?);
    }
    if (docs.items.len == 0) return;
    assert(docs.items.len != 0);
    if (p.connection > 0) return p.deferred_docs.appendSlice(p.a, docs.items);
    try p.text("\n");
    for (docs.items) |doc| {
        try p.text(doc.body);
        try p.text(doc.delimiter);
        try p.text("\n");
    }
    p.was_heredoc = true;
}
