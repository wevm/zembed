//! Scopes and name resolution, as CPython's `symtable.c` resolves them: a name is local to the
//! function that binds it, free in a nested function that reads it, and a cell in the function
//! that binds it for a nested reader. Class bodies bind names in a dict, and their nested
//! functions skip them.
const std = @import("std");
const assert = std.debug.assert;
const ast = @import("ast.zig");
const typeparams = @import("typeparams.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum { module, class, function, comprehension };

/// What a scope does with a name.
pub const Binding = enum { local, cell, free, global_explicit, global_implicit, name };

const def_local: u8 = 1;
const def_param: u8 = 2;
const def_global: u8 = 4;
const def_nonlocal: u8 = 8;
const use: u8 = 16;
const def_annot: u8 = 32;
/// An iteration variable of a comprehension, which `:=` may not rebind.
const def_iter: u8 = 64;

pub const Scope = struct {
    kind: Kind,
    name: []const u8,
    parent: ?*Scope,
    flags: std.StringArrayHashMapUnmanaged(u8) = .empty,
    children: std.ArrayList(*Scope) = .empty,
    /// Resolved bindings, filled by `analyze`.
    bindings: std.StringArrayHashMapUnmanaged(Binding) = .empty,
    /// Parameters in order, then other locals in first-binding order.
    varnames: std.ArrayList([]const u8) = .empty,
    cellvars: std.ArrayList([]const u8) = .empty,
    freevars: std.ArrayList([]const u8) = .empty,
    generator: bool = false,
    coroutine: bool = false,
    /// A method reads `super` or `__class__`, so it needs the class's cell.
    needs_class: bool = false,
    /// A class body whose methods need its `__class__` cell.
    class_cell: bool = false,
    /// The `__annotate__` scope that evaluates a function's, a module's or a class's
    /// annotations when read (PEP 649).
    annotate: ?*Scope = null,
    /// An annotation scope of a class body, which reads class-level names through the
    /// class's `__classdict__` cell before the globals.
    class_annotate: bool = false,
    /// A class body whose annotation scope needs its `__classdict__` cell.
    classdict_cell: bool = false,
    /// A list, set or dict comprehension that runs in its host's frame (PEP 709). Its names
    /// resolve here, and its locals and cells occupy slots of `host()`.
    inlined: bool = false,
    /// The free names of an inlined comprehension that a closure inside it reads, which its
    /// parent keeps in cells. A free name that only the comprehension reads stays a local.
    capture: std.ArrayList([]const u8) = .empty,
    line: u32 = 0,

    /// The scope whose frame runs this one: itself, or the nearest scope that is not inlined.
    pub fn host(s: *Scope) *Scope {
        var h = s;
        while (h.inlined) h = h.parent.?;
        assert(!h.inlined);
        return h;
    }

    pub fn binding(s: *const Scope, name: []const u8) Binding {
        return s.bindings.get(name) orelse switch (s.kind) {
            .module, .class => .name,
            else => .global_implicit,
        };
    }

    pub fn localIndex(s: *const Scope, name: []const u8) ?u32 {
        for (s.varnames.items, 0..) |v, i| if (std.mem.eql(u8, v, name)) return @intCast(i);
        return null;
    }

    pub fn derefIndex(s: *const Scope, name: []const u8) ?u32 {
        for (s.cellvars.items, 0..) |v, i| if (std.mem.eql(u8, v, name)) return @intCast(i);
        for (s.freevars.items, 0..) |v, i| if (std.mem.eql(u8, v, name)) return @intCast(s.cellvars.items.len + i);
        return null;
    }
};

pub const Error = error{ SyntaxError, OutOfMemory };

pub const Table = struct {
    gpa: Allocator,
    /// Scopes keyed by the address of the node that opens them.
    scopes: std.AutoHashMapUnmanaged(usize, *Scope) = .empty,
    top: *Scope = undefined,
    current: *Scope = undefined,
    message: []const u8 = "",
    line: u32 = 0,
    /// The expression nesting being walked, bounded by `ast.max_nest`.
    nest: u32 = 0,
    /// The innermost enclosing class's name, which private names take as the compiler's
    /// `mangle` writes them, so each scope binds a private name under its mangled form.
    private: []const u8 = "",

    /// Builds the scopes of `module` into `t`, which starts as `.{ .gpa = gpa }`. On a syntax
    /// error `t.message` and `t.line` describe it.
    pub fn build(t: *Table, module: ast.Module) Error!void {
        t.top = try t.open(.module, "<module>", 0, 0);
        t.current = t.top;
        for (module.body) |s| try t.stmt(s);
        try t.analyze(t.top, &.{});
    }

    pub fn lookup(t: *const Table, node: usize) *Scope {
        return t.scopes.get(node).?;
    }

    fn fail(t: *Table, text: []const u8, line: u32) Error {
        if (t.message.len == 0) {
            t.message = text;
            t.line = line;
        }
        return error.SyntaxError;
    }

    fn open(t: *Table, kind: Kind, name: []const u8, key: usize, line: u32) Error!*Scope {
        const s = try t.gpa.create(Scope);
        s.* = .{ .kind = kind, .name = name, .parent = if (kind == .module) null else t.current, .line = line };
        if (kind != .module) try t.current.children.append(t.gpa, s);
        try t.scopes.put(t.gpa, key, s);
        return s;
    }

    /// `__x` in a class `C`, or in a scope nested in it, becomes `_C__x`.
    fn mangle(t: *Table, name: []const u8) Error![]const u8 {
        if (t.private.len == 0) return name;
        if (name.len < 3 or !std.mem.startsWith(u8, name, "__")) return name;
        if (std.mem.endsWith(u8, name, "__") or std.mem.indexOfScalar(u8, name, '.') != null) return name;
        const cls = std.mem.trimStart(u8, t.private, "_");
        if (cls.len == 0) return name;
        const mangled = try std.mem.concat(t.gpa, u8, &.{ "_", cls, name });
        assert(mangled.len > name.len);
        return mangled;
    }

    fn add(t: *Table, raw: []const u8, flag: u8, line: u32) Error!void {
        const name = try t.mangle(raw);
        const s = t.current;
        const entry = try s.flags.getOrPut(t.gpa, name);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        const old = entry.value_ptr.*;
        if (flag == def_global or flag == def_nonlocal) {
            const word = if (flag == def_global) "global" else "nonlocal";
            if (old & def_param != 0) return t.fail(try t.gpa.print("name '{s}' is parameter and {s}", .{ raw, word }), line);
            const other: u8 = if (flag == def_global) def_nonlocal else def_global;
            if (old & other != 0) {
                const first = if (flag == def_global) "nonlocal" else "global";
                return t.fail(try t.gpa.print("name '{s}' is {s} and {s}", .{ raw, first, word }), line);
            }
            if (old & (def_local | use | def_annot) != 0) {
                const how = if (old & use != 0) "used" else if (old & def_annot != 0) "annotated" else "assigned to";
                return t.fail(try t.gpa.print("name '{s}' is {s} before {s} declaration", .{ raw, how, word }), line);
            }
        }
        if (flag == def_param and old & def_param != 0)
            return t.fail(try t.gpa.print("duplicate argument '{s}' in function definition", .{raw}), line);
        entry.value_ptr.* = old | flag;
        if ((flag == def_local or flag == def_param or flag == def_annot) and t.current.kind != .module and t.current.kind != .class) {
            if (t.current.localIndex(name) == null) try t.current.varnames.append(t.gpa, name);
        }
        // CPython numbers an inlined comprehension's locals in its host's code where they
        // first appear, so the host's varnames take them in that order.
        if (flag == def_local and t.current.kind == .comprehension) {
            var h = t.current;
            while (h.kind == .comprehension and !h.generator and !h.parent.?.class_annotate) {
                h = h.parent.?;
            }
            if (h != t.current and h.localIndex(name) == null) try h.varnames.append(t.gpa, name);
        }
    }

    fn function(t: *Table, key: usize, name: []const u8, args: *const ast.Arguments, line: u32, kind: Kind) Error!*Scope {
        try t.defaults(args);
        const s = try t.open(kind, name, key, line);
        const saved = t.current;
        t.current = s;
        for (args.posonly) |a| try t.add(a.name, def_param, line);
        for (args.args) |a| try t.add(a.name, def_param, line);
        for (args.kwonly) |a| try t.add(a.name, def_param, line);
        if (args.vararg) |a| try t.add(a.name, def_param, line);
        if (args.kwarg) |a| try t.add(a.name, def_param, line);
        t.current = saved;
        return s;
    }

    /// Whether an annotation scope opened here reads a class's names: the current scope is
    /// a type parameter list's scope that reads them.
    fn seesClass(t: *const Table) bool {
        const s = t.current;
        if (!s.class_annotate) return false;
        assert(s.kind == .function);
        return std.mem.startsWith(u8, s.name, typeparams.scope_prefix);
    }

    fn defaults(t: *Table, args: *const ast.Arguments) Error!void {
        for (args.defaults) |d| try t.expr(d);
        for (args.kw_defaults) |d| if (d) |e| try t.expr(e);
    }

    /// Opens the scope of a function's `__annotate__`, or returns null when nothing is annotated.
    fn annotate(t: *Table, key: usize, args: *const ast.Arguments, returns: ?*ast.Expr, line: u32) Error!?*Scope {
        const groups = [_][]const ast.Arg{ args.posonly, args.args, args.kwonly };
        var any = returns != null;
        for (groups) |g| for (g) |a| if (a.annotation != null) {
            any = true;
        };
        for ([_]?ast.Arg{ args.vararg, args.kwarg }) |m| if (m) |a| if (a.annotation != null) {
            any = true;
        };
        if (!any) return null;
        // A statement's address is 8-aligned, so the next byte is a key no other scope uses.
        const s = try t.open(.function, "__annotate__", key + 1, line);
        s.class_annotate = t.current.kind == .class or t.seesClass();
        const saved = t.current;
        t.current = s;
        defer t.current = saved;
        try t.add("format", def_param, line);
        for (groups) |g| for (g) |a| if (a.annotation) |e| try t.expr(e);
        for ([_]?ast.Arg{ args.vararg, args.kwarg }) |m| if (m) |a| if (a.annotation) |e| try t.expr(e);
        if (returns) |r| try t.expr(r);
        assert(s.kind == .function);
        return s;
    }

    /// Visit a module's or class's annotation in the body's `__annotate__` scope, opened on the
    /// first annotation.
    fn bodyAnnotation(t: *Table, e: *ast.Expr, line: u32) Error!void {
        const owner = t.current;
        const s = owner.annotate orelse blk: {
            // A scope's address is 8-aligned, so the next byte is a key no other scope uses.
            const opened = try t.open(.function, "__annotate__", @intFromPtr(owner) + 1, line);
            opened.class_annotate = owner.kind == .class;
            owner.annotate = opened;
            t.current = opened;
            try t.add("format", def_param, line);
            break :blk opened;
        };
        t.current = s;
        defer t.current = owner;
        try t.expr(e);
        assert(s.kind == .function);
    }

    fn body(t: *Table, s: *Scope, list: []*ast.Stmt) Error!void {
        const saved = t.current;
        t.current = s;
        defer t.current = saved;
        for (list) |st| try t.stmt(st);
    }

    fn stmts(t: *Table, list: []*ast.Stmt) Error!void {
        for (list) |s| try t.stmt(s);
    }

    fn stmt(t: *Table, s: *ast.Stmt) Error!void {
        switch (s.kind) {
            .expr => |e| try t.expr(e),
            .assign => |a| {
                try t.expr(a.value);
                for (a.targets) |e| try t.store(e);
            },
            .aug_assign => |a| {
                try t.expr(a.value);
                try t.store(a.target);
                if (a.target.kind == .name) try t.add(a.target.kind.name, use, s.line);
            },
            .ann_assign => |a| {
                if (a.value) |v| try t.expr(v);
                if (a.simple and a.target.kind == .name) {
                    if (t.current.kind == .module or t.current.kind == .class) try t.bodyAnnotation(a.annotation, s.line);
                    if (a.value != null) try t.store(a.target) else try t.add(a.target.kind.name, def_annot, s.line);
                } else {
                    try t.expr(a.annotation);
                    try t.store(a.target);
                }
            },
            .type_alias => |a| try t.store(a.name),
            .function => |f| try t.functionDef(@intFromPtr(s), f, s.line),
            .class => |c| try t.classDef(s, c),
            .@"return" => |v| if (v) |e| try t.expr(e),
            .delete => |list| for (list) |e| try t.store(e),
            .pass, .@"break", .@"continue" => {},
            .@"if" => |i| {
                try t.expr(i.cond);
                try t.stmts(i.body);
                try t.stmts(i.else_body);
            },
            .@"while" => |w| {
                try t.expr(w.cond);
                try t.stmts(w.body);
                try t.stmts(w.else_body);
            },
            .@"for" => |f| {
                try t.expr(f.iter);
                try t.store(f.target);
                try t.stmts(f.body);
                try t.stmts(f.else_body);
            },
            .with => |w| {
                for (w.items) |item| {
                    try t.expr(item.context);
                    if (item.vars) |v| try t.store(v);
                }
                try t.stmts(w.body);
            },
            .raise => |r| {
                if (r.exc) |e| try t.expr(e);
                if (r.cause) |e| try t.expr(e);
            },
            .@"try" => |tr| {
                try t.stmts(tr.body);
                for (tr.handlers) |h| {
                    if (h.type) |e| try t.expr(e);
                    if (h.name) |n| try t.add(n, def_local, h.line);
                    try t.stmts(h.body);
                }
                try t.stmts(tr.else_body);
                try t.stmts(tr.final);
            },
            .assert => |a| {
                try t.expr(a.cond);
                if (a.msg) |m| try t.expr(m);
            },
            .import => |names| for (names) |alias| {
                const bound = alias.asname orelse firstPart(alias.name);
                try t.add(bound, def_local, s.line);
            },
            .import_from => |f| for (f.names) |alias| {
                if (std.mem.eql(u8, alias.name, "*")) {
                    // The compiler reports a lazy star import with its own message.
                    if (t.current.kind != .module and !s.lazy) return t.fail("import * only allowed at module level", s.line);
                    continue;
                }
                try t.add(alias.asname orelse alias.name, def_local, s.line);
            },
            .global => |names| for (names) |n| try t.add(n, def_global, s.line),
            .nonlocal => |names| {
                if (t.current.kind == .module) return t.fail("nonlocal declaration not allowed at module level", s.line);
                for (names) |n| try t.add(n, def_nonlocal, s.line);
            },
            .match => |m| {
                try t.expr(m.subject);
                for (m.cases) |c| {
                    try t.pattern(c.pattern);
                    if (c.guard) |g| try t.expr(g);
                    try t.stmts(c.body);
                }
            },
        }
    }

    fn firstPart(name: []const u8) []const u8 {
        const dot = std.mem.indexOfScalar(u8, name, '.') orelse return name;
        return name[0..dot];
    }

    fn functionDef(t: *Table, key: usize, f: ast.Stmt.Function, line: u32) Error!void {
        for (f.decorators) |d| try t.expr(d);
        const ann = try t.annotate(key, f.args, f.returns, line);
        const s = try t.function(key, f.name, f.args, line, .function);
        // A type parameter list's scope reads its class's names (PEP 695).
        const generic = std.mem.startsWith(u8, f.name, typeparams.scope_prefix);
        if (generic) s.class_annotate = t.current.kind == .class;
        if (f.evaluator) s.class_annotate = t.seesClass();
        s.annotate = ann;
        s.coroutine = f.is_async;
        try t.add(f.name, def_local, line);
        try t.body(s, f.body);
    }

    fn classDef(t: *Table, s: *ast.Stmt, c: anytype) Error!void {
        for (c.decorators) |d| try t.expr(d);
        for (c.bases) |b| try t.expr(b);
        for (c.keywords) |k| try t.expr(k.value);
        const scope = try t.open(.class, c.name, @intFromPtr(s), s.line);
        try t.add(c.name, def_local, s.line);
        const outer = t.private;
        t.private = c.name;
        defer t.private = outer;
        try t.body(scope, c.body);
    }

    fn pattern(t: *Table, p: *ast.Pattern) Error!void {
        switch (p.kind) {
            .value => |e| try t.expr(e),
            .singleton => {},
            .capture => |n| if (n) |name| try t.add(name, def_local, p.line),
            .star => |n| if (n) |name| try t.add(name, def_local, p.line),
            .sequence, .alternatives => |items| for (items) |item| try t.pattern(item),
            .mapping => |m| {
                for (m.keys) |k| try t.expr(k);
                for (m.patterns) |item| try t.pattern(item);
                if (m.rest) |r| try t.add(r, def_local, p.line);
            },
            .class => |c| {
                try t.expr(c.cls);
                for (c.patterns) |item| try t.pattern(item);
                for (c.kw_patterns) |item| try t.pattern(item);
            },
            .as => |a| {
                if (a.pattern) |inner| try t.pattern(inner);
                if (a.name) |n| try t.add(n, def_local, p.line);
            },
        }
    }

    /// Visits the replacement fields of an f-string or a t-string.
    fn fields(t: *Table, parts: []const ast.FString) Error!void {
        for (parts) |part| switch (part) {
            .literal => {},
            .field => |f| {
                try t.expr(f.value);
                if (f.spec) |s| try t.expr(s);
            },
        };
    }

    fn store(t: *Table, e: *ast.Expr) Error!void {
        switch (e.kind) {
            .name => |n| try t.add(n, def_local, e.line),
            .tuple, .list => |items| for (items) |item| try t.store(item),
            .starred => |inner| try t.store(inner),
            .attribute => |a| try t.expr(a.value),
            .subscript => |s| {
                try t.expr(s.value);
                try t.expr(s.index);
            },
            else => try t.expr(e),
        }
    }

    fn expr(t: *Table, e: *ast.Expr) Error!void {
        t.nest += 1;
        defer t.nest -= 1;
        if (t.nest > ast.max_nest) return t.fail(ast.too_deep, e.line);
        switch (e.kind) {
            .name => |n| {
                try t.add(n, use, e.line);
                if (std.mem.eql(u8, n, "super") and t.current.kind == .function) t.current.needs_class = true;
                if (std.mem.eql(u8, n, "__class__") and t.current.kind != .class) t.current.needs_class = true;
            },
            .constant => {},
            .template => |parts| {
                // The compiler lowers a t-string to a call of `__template__`.
                try t.add("__template__", use, e.line);
                try t.fields(parts);
            },
            .joined => |parts| try t.fields(parts),
            .binop => |b| {
                try t.expr(b.left);
                try t.expr(b.right);
            },
            .unary => |u| try t.expr(u.operand),
            .boolop => |b| for (b.values) |v| try t.expr(v),
            .compare => |c| {
                try t.expr(c.left);
                for (c.rights) |r| try t.expr(r);
            },
            .call => |c| {
                try t.expr(c.func);
                for (c.args) |a| try t.expr(a);
                for (c.keywords) |k| try t.expr(k.value);
            },
            .attribute => |a| try t.expr(a.value),
            .subscript => |s| {
                try t.expr(s.value);
                try t.expr(s.index);
            },
            .slice => |s| {
                if (s.lower) |x| try t.expr(x);
                if (s.upper) |x| try t.expr(x);
                if (s.step) |x| try t.expr(x);
            },
            .starred => |inner| try t.expr(inner),
            .list, .tuple, .set => |items| for (items) |item| try t.expr(item),
            .dict => |d| {
                for (d.keys) |k| if (k) |key| try t.expr(key);
                for (d.values) |v| try t.expr(v);
            },
            .list_comp, .set_comp, .generator => |c| try t.comprehension(e, c.generators, &.{c.elt}),
            .dict_comp => |c| try t.comprehension(e, c.generators, &.{ c.key, c.value }),
            .lambda => |l| {
                const s = try t.function(@intFromPtr(e), "<lambda>", l.args, e.line, .function);
                if (l.evaluator) s.class_annotate = t.seesClass();
                const saved = t.current;
                t.current = s;
                defer t.current = saved;
                try t.expr(l.body);
            },
            .if_exp => |i| {
                try t.expr(i.cond);
                try t.expr(i.body);
                try t.expr(i.else_body);
            },
            .named => |named| {
                try t.expr(named.value);
                var n = named;
                n.target = try t.mangle(named.target);
                var inside = t.current;
                while (inside.kind == .comprehension) : (inside = inside.parent.?) {
                    if ((inside.flags.get(n.target) orelse 0) & def_iter != 0) {
                        // The message names the variable as written, as CPython's does.
                        return t.fail(try t.gpa.print("assignment expression cannot rebind comprehension iteration variable '{s}'", .{named.target}), e.line);
                    }
                }
                // An assignment expression in a comprehension binds in the enclosing function.
                var s = t.current;
                while (s.kind == .comprehension) s = s.parent.?;
                if (s.kind == .class) return t.fail("assignment expression within a comprehension cannot be used in a class body", e.line);
                const saved = t.current;
                t.current = s;
                try t.add(n.target, def_local, e.line);
                t.current = saved;
                const global = s.kind == .module or (s.flags.get(n.target) orelse 0) & def_global != 0;
                var c = t.current;
                while (c != s) : (c = c.parent.?) {
                    const entry = try c.flags.getOrPut(t.gpa, n.target);
                    if (!entry.found_existing) entry.value_ptr.* = 0;
                    entry.value_ptr.* |= if (global) def_global else def_nonlocal;
                }
            },
            .yield => |v| {
                try t.markGenerator(e.line);
                if (v) |x| try t.expr(x);
            },
            .yield_from => |v| {
                try t.markGenerator(e.line);
                try t.expr(v);
            },
            .await => |v| {
                // An await makes its comprehension asynchronous, as in CPython's symtable.
                if (t.current.kind == .comprehension) t.current.coroutine = true;
                try t.expr(v);
            },
        }
    }

    /// Marks the scope a generator. A comprehension's own scope refuses `yield`, as CPython's
    /// symtable does, since the comprehension's frame is not the generator the user wrote.
    fn markGenerator(t: *Table, line: u32) Error!void {
        if (t.current.kind == .comprehension) {
            const name = t.current.name;
            return t.fail(if (std.mem.eql(u8, name, "<listcomp>"))
                "'yield' inside list comprehension"
            else if (std.mem.eql(u8, name, "<setcomp>"))
                "'yield' inside set comprehension"
            else if (std.mem.eql(u8, name, "<dictcomp>"))
                "'yield' inside dict comprehension"
            else
                "'yield' inside generator expression", line);
        }
        t.current.generator = true;
    }

    fn comprehension(t: *Table, e: *ast.Expr, gens: []ast.Comprehension, elts: []const *ast.Expr) Error!void {
        // The first iterable runs in the enclosing scope. The rest run inside.
        try t.expr(gens[0].iter);
        const s = try t.open(.comprehension, switch (e.kind) {
            .list_comp => "<listcomp>",
            .set_comp => "<setcomp>",
            .dict_comp => "<dictcomp>",
            else => "<genexpr>",
        }, @intFromPtr(e), e.line);
        if (e.kind == .generator) s.generator = true;
        const saved = t.current;
        t.current = s;
        defer t.current = saved;
        try t.add(".0", def_param, e.line);
        for (gens, 0..) |g, i| {
            if (i != 0) try t.expr(g.iter);
            try t.store(g.target);
            try t.markIter(g.target);
            for (g.ifs) |cond| try t.expr(cond);
            if (g.is_async) s.coroutine = true;
        }
        for (elts) |x| try t.expr(x);
        // Awaiting an inner list, set or dict comprehension suspends the outer one too.
        if (s.coroutine and !s.generator and saved.kind == .comprehension) saved.coroutine = true;
    }

    fn markIter(t: *Table, target: *ast.Expr) Error!void {
        switch (target.kind) {
            .name => |n| {
                const entry = try t.current.flags.getOrPut(t.gpa, try t.mangle(n));
                assert(entry.found_existing);
                entry.value_ptr.* |= def_iter;
            },
            .tuple, .list => |items| for (items) |item| try t.markIter(item),
            .starred => |inner| try t.markIter(inner),
            else => {},
        }
    }

    // Resolve `s` given the names its enclosing functions bind, and return its free names.
    fn analyze(t: *Table, s: *Scope, bound: []const []const u8) Error!void {
        var inner: std.ArrayList([]const u8) = .empty;
        try inner.appendSlice(t.gpa, bound);
        const function_like = s.kind == .function or s.kind == .comprehension;
        var it = s.flags.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const f = entry.value_ptr.*;
            const b: Binding = if (f & def_global != 0)
                .global_explicit
            else if (f & def_nonlocal != 0) b: {
                if (!contains(bound, name)) {
                    return t.fail(try t.gpa.print("no binding for nonlocal '{s}' found", .{name}), s.line);
                }
                break :b .free;
            } else if (f & (def_local | def_param | def_annot) != 0)
                (if (function_like) Binding.local else .name)
            else if (contains(bound, name) and s.kind != .module)
                .free
            else if (function_like) .global_implicit else .name;
            try s.bindings.put(t.gpa, name, b);
            if (function_like and b == .local) try inner.append(t.gpa, name);
        }
        if (s.needs_class and function_like) {
            if (s.parent) |p| if (p.kind == .class or contains(bound, "__class__")) {
                try s.bindings.put(t.gpa, "__class__", .free);
            };
        }
        if (s.class_annotate) try s.bindings.put(t.gpa, "__classdict__", .free);
        if (s.kind == .class) try inner.append(t.gpa, "__class__");
        if (s.kind == .class) try inner.append(t.gpa, "__classdict__");
        for (s.children.items) |child| {
            // CPython inlines every list, set and dict comprehension except in an annotation
            // scope that reads a class's names (PEP 709). A generator expression keeps a frame.
            child.inlined = child.kind == .comprehension and !child.generator and !s.class_annotate;
            try t.analyze(child, inner.items);
            try t.adopt(s, child);
        }
        for (s.bindings.keys(), s.bindings.values()) |name, b| {
            if (b == .free and !contains(s.freevars.items, name)) try s.freevars.append(t.gpa, name);
        }
        if (s.inlined) try t.captures(s) else try t.hostSlots(s);
    }

    /// Records the free names of the inlined `s` that a closure inside it reads.
    fn captures(t: *Table, s: *Scope) Error!void {
        assert(s.inlined);
        for (s.children.items) |child| {
            const names = if (child.inlined) child.capture.items else child.freevars.items;
            for (names) |name| {
                if (s.binding(name) != .free) continue;
                if (!contains(s.capture.items, name)) try s.capture.append(t.gpa, name);
            }
        }
        assert(s.capture.items.len <= s.freevars.items.len);
    }

    /// Gives the comprehensions inlined into `h` slots in its frame: a local slot for each of
    /// their locals, and a cell slot for each of their cells that `h` lacks.
    fn hostSlots(t: *Table, h: *Scope) Error!void {
        assert(!h.inlined);
        var pending: std.ArrayList(*Scope) = .empty;
        defer pending.deinit(t.gpa);
        for (h.children.items) |child| if (child.inlined) try pending.append(t.gpa, child);
        // Each scope enters once, so the loop runs once per inlined descendant.
        while (pending.pop()) |s| {
            assert(s.host() == h);
            for (s.bindings.keys(), s.bindings.values()) |name, b| {
                if (std.mem.eql(u8, name, ".0")) continue;
                if (b == .local and h.localIndex(name) == null) try h.varnames.append(t.gpa, name);
                if (b == .cell and h.derefIndex(name) == null) try h.cellvars.append(t.gpa, name);
            }
            for (s.children.items) |child| if (child.inlined) try pending.append(t.gpa, child);
        }
    }

    // Turn this scope's locals that a child reads freely into cells, and pass other free names up.
    fn adopt(t: *Table, s: *Scope, child: *Scope) Error!void {
        for (child.freevars.items) |name| {
            const current = s.bindings.get(name);
            // An inlined comprehension reads a local of its function from the same frame, so
            // the local needs a cell only for a closure inside the comprehension.
            const local = current == .local or current == .cell;
            const uncaptured = child.inlined and !contains(child.capture.items, name);
            if (uncaptured and local) continue;
            const class_name = std.mem.eql(u8, name, "__class__");
            if (s.kind == .class and class_name and uncaptured) {
                // An inlined comprehension in a class body reads `__class__` as a global, as
                // CPython's `inline_comprehension` drops it from the class's free names.
                try child.bindings.put(t.gpa, name, .global_implicit);
                continue;
            }
            if (s.kind == .class and class_name) {
                s.class_cell = true;
                if (!contains(s.cellvars.items, name)) try s.cellvars.append(t.gpa, name);
                continue;
            }
            if (s.kind == .class and std.mem.eql(u8, name, "__classdict__")) {
                s.classdict_cell = true;
                if (!contains(s.cellvars.items, name)) try s.cellvars.append(t.gpa, name);
                continue;
            }
            if (current == .local or current == .cell) {
                try s.bindings.put(t.gpa, name, .cell);
                if (!contains(s.cellvars.items, name)) try s.cellvars.append(t.gpa, name);
                continue;
            }
            if (s.kind == .class and current == .name) {
                // A method reading a class-level name it also finds outside.
                if (!contains(s.freevars.items, name)) try s.freevars.append(t.gpa, name);
                continue;
            }
            if (current == null or current == .global_implicit or current == .name) {
                try s.bindings.put(t.gpa, name, .free);
            }
        }
    }

    fn contains(list: []const []const u8, name: []const u8) bool {
        for (list) |item| if (std.mem.eql(u8, item, name)) return true;
        return false;
    }
};
