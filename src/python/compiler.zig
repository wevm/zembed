//! Compile the PY-000 Python subset before dispatch. The compiler resolves names over
//! whole function blocks, as in Python's execution model, section 4.2.2. Nested def,
//! global and nonlocal declarations need closure semantics and fail at compile time.

const std = @import("std");
const lex = @import("lexer.zig");
const bc = @import("code.zig");
const Error = @import("value.zig").Error;
const assert = std.debug.assert;
const Op = bc.Op;
const Code = bc.Code;
const Bytes = []const u8;

/// Append one module transactionally. Source and arena storage must outlive its code.
pub fn compile(alloc: std.mem.Allocator, source: Bytes, code: *Code) Error!void {
    if (source.len >= std.math.maxInt(u32)) return error.LimitExceeded;
    if (std.mem.indexOfScalar(u8, source, 0) != null or !std.unicode.utf8ValidateSlice(source))
        return error.SyntaxError;
    const start = code.len;
    assert(start <= code.instructions.len);
    errdefer code.len = start;
    var parser: Parser = .{ .alloc = alloc, .lexer = .{ .source = source }, .code = code };
    try parser.advance();
    try parser.module();
    assert(parser.token.kind == .eof);
    try parser.op(.halt);
}

const Block = struct {
    kind: enum { branch, fallback, loop, function, protected, handler, context },
    patch: u32 = 0,
    start: u32 = 0,
    exits: u32 = 0,
    multiline: bool = false,
};

const Expr = struct {
    state: enum { prefix, tail, group, unary, binary, logic, index, items, key, value, iterable, filter } = .prefix,
    scope: u32 = 0,
    next: u32 = 0,
    collect: u32 = 0,
    min: u8 = 1,
    compared: bool = false,
    text: Bytes = "",
    mark: u32 = 0,
    build: Op = .list,
    count: u32 = 0,

    fn close(self: Expr) Bytes {
        return switch (self.build) {
            .list => "]",
            .dict => "}",
            .call => ")",
            else => unreachable,
        };
    }
};

const Parser = struct {
    alloc: std.mem.Allocator,
    lexer: lex.Lexer,
    code: *Code,
    token: lex.Token = undefined,
    in_function: bool = false,

    fn advance(p: *Parser) Error!void {
        p.token = try p.lexer.next();
    }

    fn take(p: *Parser, text: Bytes) Error!bool {
        assert(text.len > 0);
        if (!eq(p.token.text, text)) return false;
        try p.advance();
        return true;
    }

    fn expect(p: *Parser, text: Bytes) Error!void {
        if (!try p.take(text)) return error.SyntaxError;
    }

    fn name(p: *Parser) Error!Bytes {
        const text = p.token.text;
        if (p.token.kind != .name or reserved(text)) return error.SyntaxError;
        try p.advance();
        return text;
    }

    fn emit(p: *Parser, inst: bc.Instruction) Error!void {
        const at = p.code.len;
        if (at == p.code.instructions.len) return error.LimitExceeded;
        p.code.instructions[at] = inst;
        if (inst.line == 0) p.code.instructions[at].line = p.token.line;
        p.code.len += 1;
        assert(p.code.len <= p.code.instructions.len);
    }

    fn op(p: *Parser, kind: Op) Error!void {
        try p.emit(.{ .op = kind });
    }

    fn patch(p: *Parser, at: u32) void {
        assert(at < p.code.len);
        p.code.instructions[at].arg = p.code.len;
    }

    // Each pass consumes a statement, a continuation clause or one block terminator.
    fn module(p: *Parser) Error!void {
        var blocks: [64]Block = undefined;
        var depth: u32 = 0;
        while (true) {
            assert(depth <= blocks.len);
            if (depth != 0) {
                const top = blocks[depth - 1];
                if (!top.multiline or p.token.kind == .dedent) {
                    if (top.multiline) try p.advance();
                    depth -= 1;
                    if (try p.finish(top)) |more| {
                        blocks[depth] = try p.suite(more);
                        depth += 1;
                    }
                    continue;
                }
            }
            if (p.token.kind == .eof) {
                if (depth != 0) return error.SyntaxError;
                return;
            }
            if (try p.compound()) |block| {
                if (depth == blocks.len) return error.LimitExceeded;
                blocks[depth] = try p.suite(block);
                depth += 1;
            } else try p.simpleLine();
        }
    }

    fn suite(p: *Parser, block: Block) Error!Block {
        try p.expect(":");
        var result = block;
        if (p.token.kind == .newline) {
            try p.advance();
            if (p.token.kind != .indent) return error.SyntaxError;
            try p.advance();
            result.multiline = true;
        } else try p.simpleLine();
        return result;
    }

    fn compound(p: *Parser) Error!?Block {
        const start = p.code.len;
        if (try p.take("def")) {
            if (p.in_function) return error.SyntaxError;
            p.in_function = true;
            try p.emit(.{ .op = .function, .text = try p.name() });
            try p.expect("(");
            while (!try p.take(")")) {
                const param = try p.name();
                if (p.code.len - start > 256) return error.LimitExceeded;
                for (p.code.instructions[start + 1 .. p.code.len]) |prev| {
                    if (eq(prev.text, param)) return error.SyntaxError;
                }
                try p.emit(.{ .op = .param, .text = param });
                if (!try p.take(",")) {
                    try p.expect(")");
                    break;
                }
            }
            return .{ .kind = .function, .start = start };
        }
        if (try p.take("if")) return try p.branch(0);
        if (try p.take("while")) {
            try p.expression();
            const at = p.code.len;
            try p.op(.jump_false);
            return .{ .kind = .loop, .start = start, .patch = at };
        }
        if (try p.take("for")) {
            const target = try p.loopTarget();
            try p.expression();
            try p.op(.iter);
            const at = p.code.len;
            try p.op(.next);
            try p.emit(.{ .op = .store, .text = target });
            return .{ .kind = .loop, .start = at, .patch = at };
        }
        if (try p.take("with")) {
            try p.expression();
            try p.op(.enter_with);
            try p.bindOrPop();
            return .{ .kind = .context };
        }
        if (try p.take("try")) {
            try p.op(.setup_except);
            return .{ .kind = .protected, .patch = start };
        }
        return null;
    }

    fn bindOrPop(p: *Parser) Error!void {
        if (try p.take("as")) {
            try p.emit(.{ .op = .store, .text = try p.name() });
        } else try p.op(.pop);
    }

    fn branch(p: *Parser, exits: u32) Error!Block {
        try p.expression();
        const at = p.code.len;
        try p.op(.jump_false);
        return .{ .kind = .branch, .patch = at, .exits = exits };
    }

    // Pending jumps form a backwards chain in the code, with zero as its sentinel.
    fn leave(p: *Parser, block: Block) Error!u32 {
        const at = p.code.len;
        assert(at > block.patch);
        assert(at > block.exits);
        try p.emit(.{ .op = .jump, .arg = block.exits });
        p.patch(block.patch);
        return at;
    }

    fn finish(p: *Parser, block: Block) Error!?Block {
        var exits = block.exits;
        switch (block.kind) {
            .function => {
                assert(p.in_function);
                try p.op(.none);
                try p.op(.ret);
                try resolve(p.code.instructions[block.start + 1 .. p.code.len]);
                p.patch(block.start);
                try p.emit(.{ .op = .store, .text = p.code.instructions[block.start].text });
                p.in_function = false;
            },
            .loop => {
                try p.emit(.{ .op = .jump, .arg = block.start });
                p.patch(block.patch);
            },
            .branch => {
                if (try p.take("elif")) return try p.branch(try p.leave(block));
                if (try p.take("else")) return .{ .kind = .fallback, .exits = try p.leave(block) };
                p.patch(block.patch);
            },
            .fallback => {},
            .context => try p.op(.exit_with),
            .protected, .handler => {
                if (block.kind == .protected) try p.op(.end_except);
                exits = try p.leave(block);
                if (try p.take("except")) {
                    if (eq(p.token.text, ":")) {
                        try p.op(.pop);
                        return .{ .kind = .fallback, .exits = exits };
                    }
                    const at = p.code.len;
                    try p.emit(.{ .op = .match_except, .text = try p.name() });
                    try p.bindOrPop();
                    return .{ .kind = .handler, .patch = at, .exits = exits };
                }
                if (block.kind == .protected) return error.SyntaxError;
                try p.op(.raise);
            },
        }
        while (exits != 0) {
            const prev = p.code.instructions[exits].arg;
            assert(prev < exits);
            p.patch(exits);
            exits = prev;
        }
        return null;
    }

    fn simpleLine(p: *Parser) Error!void {
        while (true) {
            try p.simple();
            if (!try p.take(";") or p.token.kind == .newline) break;
        }
        if (p.token.kind != .newline) return error.SyntaxError;
        try p.advance();
    }

    fn simple(p: *Parser) Error!void {
        if (try p.take("pass")) return;
        if (try p.take("return")) {
            if (!p.in_function) return error.SyntaxError;
            if (p.token.kind == .newline or eq(p.token.text, ";")) {
                try p.op(.none);
            } else try p.expression();
            return p.op(.ret);
        }
        if (try p.take("raise")) {
            try p.expression();
            return p.op(.raise);
        }
        if (try p.take("import")) return p.imports(null);
        if (try p.take("from")) {
            const origin = try p.moduleName();
            try p.expect("import");
            return p.imports(origin);
        }
        const start = p.code.len;
        try p.expression();
        const target = p.code.instructions[p.code.len - 1];
        if (try p.take("=")) {
            if (target.op != .load or p.code.len != start + 1) return error.SyntaxError;
            p.code.len = start;
            try p.assignmentValue();
            return p.emit(.{ .op = .store, .text = target.text });
        }
        const text = p.token.text;
        if (text.len >= 2 and text[text.len - 1] == '=' and
            precedence(text[0 .. text.len - 1]) >= 5)
        {
            if (target.op != .load or p.code.len != start + 1) return error.SyntaxError;
            try p.advance();
            try p.assignmentValue();
            try p.emit(.{ .op = .binary, .text = text[0 .. text.len - 1] });
            return p.emit(.{ .op = .store, .text = target.text });
        }
        try p.op(.pop);
    }

    // A conditional RHS evaluates its guard before either arm. Relocate only expression
    // branches, whose targets belong to the first arm including its end position.
    fn assignmentValue(p: *Parser) Error!void {
        const begin = p.code.len;
        try p.expression();
        if (!try p.take("if")) return;
        try p.insertJump(begin);
        const exit = p.code.len;
        try p.op(.jump);
        p.patch(begin);
        try p.expression();
        try p.expect("else");
        try p.emit(.{ .op = .jump_false, .arg = p.code.len + 2 });
        try p.emit(.{ .op = .jump, .arg = begin + 1 });
        try p.expression();
        p.patch(exit);
    }

    fn insertJump(p: *Parser, begin: u32) Error!void {
        const end = p.code.len;
        try p.op(.jump);
        const code = &p.code.instructions;
        @memmove(code[begin + 1 .. end + 1], code[begin..end]);
        for (code[begin + 1 .. end + 1]) |*inst| switch (inst.op) {
            .jump_false, .jump, .next, .begin_comp, .collect_list, .collect_dict => inst.arg += 1,
            .bind_comp => if (inst.arg != 0) {
                inst.arg += 1;
            },
            else => {},
        };
        code[begin] = .{ .op = .jump, .line = p.token.line };
    }

    fn moduleName(p: *Parser) Error!Bytes {
        const start = p.lexer.pos - @as(u32, @intCast(p.token.text.len));
        var end = p.lexer.pos;
        _ = try p.name();
        while (try p.take(".")) {
            end = p.lexer.pos;
            _ = try p.name();
        }
        const path = p.lexer.source[start..end];
        if (std.mem.indexOfAny(u8, path, " \t") != null) return error.SyntaxError;
        return path;
    }

    fn imports(p: *Parser, origin: ?Bytes) Error!void {
        while (true) {
            const path = if (origin == null) try p.moduleName() else try p.name();
            try p.emit(.{ .op = .import_module, .text = origin orelse path });
            if (origin != null) try p.emit(.{ .op = .attribute, .text = path });
            if (std.mem.indexOfScalar(u8, path, '.') != null and !eq(p.token.text, "as"))
                return error.SyntaxError;
            const alias = if (try p.take("as")) try p.name() else path;
            try p.emit(.{ .op = .store, .text = alias });
            if (!try p.take(",")) return;
        }
    }

    // An explicit precedence stack bounds nested calls, groups and right operands.
    fn expression(p: *Parser) Error!void {
        var frames: [128]Expr = undefined;
        var depth: u32 = 1;
        frames[0] = .{};
        while (depth > 0) {
            const f = &frames[depth - 1];
            var min: u8 = 1;
            switch (f.state) {
                .prefix => min = try p.prefix(f),
                .tail => {
                    min = try p.tail(f);
                    if (min == 0 and f.state == .tail) {
                        depth -= 1;
                        continue;
                    }
                },
                .items, .value => {
                    if (f.count == 0 and f.build != .call and try p.take("for")) {
                        try p.insertJump(f.mark);
                        f.collect = p.code.len;
                        try p.op(if (f.build == .dict) .collect_dict else .collect_list);
                        p.patch(f.mark);
                        try p.compTarget(f);
                        f.mark += 1;
                    } else if (try p.take(",")) {
                        f.count += 1;
                        min = try p.item(f);
                    } else {
                        f.count += 1;
                        try p.expect(f.close());
                        try p.build(f);
                        continue;
                    }
                },
                .iterable, .filter => if (!try p.clause(f)) continue,
                .key => {
                    try p.expect(":");
                    f.state = .value;
                },
                else => {
                    switch (f.state) {
                        .unary => try p.emit(.{ .op = .unary, .text = f.text }),
                        .binary => try p.emit(.{ .op = .binary, .text = f.text }),
                        .logic => p.patch(f.mark),
                        .group => try p.expect(")"),
                        .index => {
                            try p.expect("]");
                            try p.op(.index);
                        },
                        else => unreachable,
                    }
                    f.state = .tail;
                    continue;
                },
            }
            if (min == 0) continue;
            if (depth == frames.len) return error.LimitExceeded;
            frames[depth] = .{ .min = min };
            depth += 1;
        }
    }

    fn loopTarget(p: *Parser) Error!Bytes {
        const name_text = try p.name();
        if (eq(name_text, "__debug__")) return error.SyntaxError;
        try p.expect("in");
        return name_text;
    }

    fn compTarget(p: *Parser, f: *Expr) Error!void {
        f.text = try p.loopTarget();
        f.state = .iterable;
    }

    // Only the first iterable runs outside the scope. Exhausting any inner iterator
    // advances its parent directly, without evaluating the element or later filters.
    fn clause(p: *Parser, f: *Expr) Error!bool {
        const code = &p.code.instructions;
        if (f.state == .iterable) {
            try p.op(.iter);
            if (f.scope == 0) {
                f.scope = p.code.len;
                try p.op(.begin_comp);
            }
            const parent = f.next;
            f.next = p.code.len;
            try p.emit(.{ .op = .next, .arg = parent });
            const previous = code[f.scope].arg;
            p.patch(f.scope);
            try p.emit(.{ .op = .bind_comp, .text = f.text, .arg = previous });
        } else try p.emit(.{ .op = .jump_false, .arg = f.next });
        if (try p.take("for")) {
            try p.compTarget(f);
        } else if (try p.take("if")) {
            f.state = .filter;
        } else {
            try p.expect(f.close());
            try p.emit(.{ .op = .jump, .arg = f.mark });
            code[f.collect].arg = f.next;
            p.patch(f.scope + 1);
            try p.emit(.{ .op = .end_comp, .arg = @intFromBool(f.build == .dict) });
            f.state = .tail;
            return false;
        }
        return true;
    }

    fn prefix(p: *Parser, f: *Expr) Error!u8 {
        const tok = p.token;
        const text = tok.text;
        if (try p.take("+") or try p.take("-") or try p.take("not")) {
            f.state = .unary;
            f.text = text;
            if (!eq(text, "not")) return 7;
            if (f.min > 3) return error.SyntaxError;
            return 3;
        }
        if (try p.take("(")) {
            f.state = .group;
            return 1;
        }
        if (try p.take("[") or try p.take("{")) {
            f.mark = p.code.len;
            f.build = if (eq(text, "[")) .list else .dict;
            return p.item(f);
        }
        switch (tok.kind) {
            .name => {
                if (eq(text, "None")) {
                    try p.op(.none);
                } else if (eq(text, "True") or eq(text, "False")) {
                    try p.emit(.{ .op = .boolean, .arg = @intFromBool(eq(text, "True")) });
                } else {
                    if (reserved(text)) return error.SyntaxError;
                    try p.emit(.{ .op = .load, .text = text });
                }
            },
            .integer => try p.emit(.{ .op = .integer, .text = text }),
            .float => try p.emit(.{ .op = .float, .text = text }),
            .string => try p.emit(.{ .op = .string, .text = try decode(p.alloc, text) }),
            else => return error.SyntaxError,
        }
        try p.advance();
        f.state = .tail;
        return 0;
    }

    fn tail(p: *Parser, f: *Expr) Error!u8 {
        while (true) {
            if (try p.take(".")) {
                try p.emit(.{ .op = .attribute, .text = try p.name() });
            } else if (try p.take("[")) {
                f.state = .index;
                return 1;
            } else if (try p.take("(")) {
                f.build = .call;
                f.count = 0;
                f.text = "";
                if (try p.item(f) != 0) return 1;
            } else break;
        }
        var text = p.token.text;
        const prec = if (eq(text, "not")) 4 else precedence(text);
        if (prec < f.min) return 0;
        try p.advance();
        if (prec == 4) {
            if (f.compared) return error.SyntaxError;
            f.compared = true;
            if (eq(text, "not")) {
                try p.expect("in");
                text = "not in";
            } else if (eq(text, "is") and try p.take("not")) text = "is not";
        }
        if (prec <= 2) {
            try p.op(.dup);
            if (eq(text, "or")) try p.emit(.{ .op = .unary, .text = "not" });
            f.mark = p.code.len;
            try p.op(.jump_false);
            try p.op(.pop);
            f.state = .logic;
        } else {
            f.state = .binary;
            f.text = text;
        }
        return if (prec == 8) 7 else prec + 1;
    }

    fn item(p: *Parser, f: *Expr) Error!u8 {
        if (try p.take(f.close())) {
            try p.build(f);
            return 0;
        }
        if (f.build == .call) {
            if (f.text.len != 0) return error.SyntaxError;
            if (eq(p.token.text, "file")) {
                var look = p.lexer;
                if (eq((try look.next()).text, "=")) {
                    try p.advance();
                    try p.expect("=");
                    f.text = "file";
                }
            }
        }
        f.state = if (f.build == .dict) .key else .items;
        return 1;
    }

    fn build(p: *Parser, f: *Expr) Error!void {
        try p.emit(.{ .op = f.build, .arg = f.count, .text = f.text });
        f.state = .tail;
    }
};

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn precedence(text: Bytes) u8 {
    if (eq(text, "or")) return 1;
    if (eq(text, "and")) return 2;
    for ([_]Bytes{ "==", "!=", "<", ">", "<=", ">=", "is", "in" }) |cmp| {
        if (eq(text, cmp)) return 4;
    }
    if (eq(text, "+") or eq(text, "-")) return 5;
    if (eq(text, "*") or eq(text, "/") or eq(text, "//") or eq(text, "%")) return 6;
    if (eq(text, "**")) return 8;
    return 0;
}

fn reserved(text: Bytes) bool {
    const keywords = "False None True and as assert async await break class continue def del " ++
        "elif else except finally for from global if import in is lambda nonlocal not or " ++
        "pass raise return try while with yield";
    var it = std.mem.tokenizeScalar(u8, keywords, ' ');
    while (it.next()) |word| if (eq(text, word)) return true;
    return false;
}

fn decode(alloc: std.mem.Allocator, quoted: Bytes) Error!Bytes {
    assert(quoted.len >= 2);
    const raw = quoted[1 .. quoted.len - 1];
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    const out = try alloc.alloc(u8, raw.len);
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != '\\') {
            out[n] = raw[i];
        } else {
            i += 1;
            assert(i < raw.len);
            out[n] = switch (raw[i]) {
                '\\', '\'', '"' => raw[i],
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                '0' => 0,
                'a' => 7,
                'b' => 8,
                'f' => 12,
                'v' => 11,
                else => return error.SyntaxError,
            };
        }
        n += 1;
    }
    return out[0..n];
}

fn resolve(body: []bc.Instruction) Error!void {
    var locals: [256]Bytes = undefined;
    var count: u32 = 0;
    bindings: for (body) |inst| {
        if (inst.op != .store and inst.op != .param) continue;
        for (locals[0..count]) |local| if (eq(local, inst.text)) continue :bindings;
        if (count == locals.len) return error.LimitExceeded;
        locals[count] = inst.text;
        count += 1;
    }
    for (body) |*inst| {
        if (inst.op != .load) continue;
        for (locals[0..count]) |local| {
            if (eq(local, inst.text)) {
                inst.op = .load_local;
                break;
            }
        }
    }
}
