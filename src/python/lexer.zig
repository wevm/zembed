//! Stream Python tokens under PY-000. Identifiers use ASCII, indentation uses spaces,
//! and quoted strings span one physical line. Token text borrows the source.

const std = @import("std");
const Error = @import("value.zig").Error;
const assert = std.debug.assert;

pub const Kind = enum { eof, newline, indent, dedent, name, integer, float, string, symbol };
pub const Token = struct {
    kind: Kind,
    text: []const u8 = "",
    line: u32,
};

pub const Lexer = struct {
    source: []const u8,
    pos: u32 = 0,
    line: u32 = 1,
    start: bool = true,
    brackets: u32 = 0,
    indents: [64]u32 = undefined,
    depth: u32 = 0,
    pending: u32 = 0,

    fn peek(self: *const Lexer) u8 {
        assert(self.pos <= self.source.len);
        return if (self.pos == self.source.len) 0 else self.source[self.pos];
    }

    fn take(self: *Lexer, c: u8) bool {
        assert(c != 0);
        if (self.peek() != c) return false;
        self.pos += 1;
        return true;
    }

    fn indent(self: *Lexer, spaces: u32) Error!?Kind {
        assert(self.depth <= self.indents.len);
        assert(self.pending == 0);
        const old = if (self.depth == 0) 0 else self.indents[self.depth - 1];
        if (spaces > old) {
            if (self.depth == self.indents.len) return error.LimitExceeded;
            self.indents[self.depth] = spaces;
            self.depth += 1;
            return .indent;
        }
        if (spaces == old) return null;
        while (self.depth != 0 and spaces < self.indents[self.depth - 1]) {
            self.depth -= 1;
            self.pending += 1;
        }
        if (spaces != (if (self.depth == 0) 0 else self.indents[self.depth - 1]))
            return error.SyntaxError;
        assert(self.pending > 0);
        self.pending -= 1;
        return .dedent;
    }

    pub fn next(self: *Lexer) Error!Token {
        assert(self.pos <= self.source.len);
        if (self.pending != 0) {
            self.pending -= 1;
            return .{ .kind = .dedent, .line = self.line };
        }
        while (true) {
            const begin = self.pos;
            while (self.take(' ')) {}
            if (!self.start or self.brackets != 0) {
                while (self.take('\t') or self.take(' ')) {}
            }
            if (self.take('#')) {
                while (self.peek() != 0 and self.peek() != '\n' and self.peek() != '\r')
                    self.pos += 1;
            }
            if (self.pos == self.source.len) {
                if (self.brackets != 0) return error.SyntaxError;
                if (!self.start) {
                    self.start = true;
                    return .{ .kind = .newline, .line = self.line };
                }
                return .{ .kind = try self.indent(0) orelse .eof, .line = self.line };
            }
            if (self.peek() == '\r' or self.peek() == '\n') {
                _ = self.take('\r');
                _ = self.take('\n');
                self.line += 1;
                if (self.start or self.brackets != 0) continue;
                self.start = true;
                return .{ .kind = .newline, .line = self.line - 1 };
            }
            if (self.start) {
                self.start = false;
                if (try self.indent(self.pos - begin)) |kind|
                    return .{ .kind = kind, .line = self.line };
            }
            const offset = self.pos;
            const kind = try self.scan();
            assert(self.pos > offset);
            return .{ .kind = kind, .text = self.source[offset..self.pos], .line = self.line };
        }
    }

    fn scan(self: *Lexer) Error!Kind {
        assert(self.pos < self.source.len);
        const first = self.peek();
        self.pos += 1;
        switch (first) {
            'A'...'Z', 'a'...'z', '_' => {
                while (std.ascii.isAlphanumeric(self.peek()) or self.peek() == '_') self.pos += 1;
                return .name;
            },
            '0'...'9' => return self.number(first),
            '.' => if (std.ascii.isDigit(self.peek())) return self.number(first),
            '\'', '"' => {
                while (!self.take(first)) {
                    _ = self.take('\\');
                    switch (self.peek()) {
                        0, '\r', '\n' => return error.SyntaxError,
                        else => self.pos += 1,
                    }
                }
                return .string;
            },
            '(', '[', '{' => self.brackets += 1,
            ')', ']', '}' => {
                if (self.brackets == 0) return error.SyntaxError;
                self.brackets -= 1;
            },
            ',', ':', ';' => {},
            '=', '<', '>', '!', '+', '-', '*', '/', '%' => {
                if (first == '*' or first == '/') _ = self.take(first);
                _ = self.take('=');
            },
            else => return error.SyntaxError,
        }
        return .symbol;
    }

    fn number(self: *Lexer, first: u8) Error!Kind {
        assert(first == '.' or std.ascii.isDigit(first));
        var nonzero = false;
        while (std.ascii.isDigit(self.peek())) : (self.pos += 1) {
            if (self.peek() != '0') nonzero = true;
        }
        const dot = first == '.' or self.take('.');
        if (dot) while (std.ascii.isDigit(self.peek())) {
            self.pos += 1;
        };
        const exponent = self.take('e') or self.take('E');
        if (exponent) {
            _ = self.take('-') or self.take('+');
            if (!std.ascii.isDigit(self.peek())) return error.SyntaxError;
            while (std.ascii.isDigit(self.peek())) self.pos += 1;
        }
        if (std.ascii.isAlphabetic(self.peek()) or self.peek() == '_') return error.SyntaxError;
        if (dot or exponent) return .float;
        if (first == '0' and nonzero) return error.SyntaxError;
        return .integer;
    }
};
