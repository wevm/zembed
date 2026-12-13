//! A seeded generator of Code Mode cells for the simulation (`tests/sim/zembed.zig`). Each cell
//! is a list of top-level statements over a few `let` bindings, built from literals, operators,
//! closures, bounded loops, `try`, and calls of builtins, so it ends and reads no clock or
//! entropy. Every statement appends what it computes to an output list, which the cell prints
//! as one text at its end, so a difference anywhere shows in the report.
//!
//! The statements stay separate strings, so a reducer can drop them one at a time. The cells
//! avoid behavior where quickjs-ng, the generator's first oracle, departed from the engine.
const std = @import("std");
const assert = std.debug.assert;

pub const header =
    \\const __o = []; const out = (x) => { __o.push(typeof x === 'string' ? x : (() => { try { return JSON.stringify(x) ?? String(x) } catch (e) { return String(x) } })()) }
;

pub const footer = "text(__o.join('\\n'))";

const max_depth = 4;
const vars = 5;

pub const Gen = struct {
    rng: std.Random.DefaultPrng,
    out: std.Io.Writer.Allocating,
    depth: u32 = 0,
    /// How many of `v0` to `v4` are declared so far.
    declared: u32 = 0,
    loop_depth: u32 = 0,
    in_fn: u32 = 0,
    /// The labels of the loops that enclose the statement `completionJump` writes, from
    /// `labels[0]`: each loop at depth d has label `labels[d]` when bit d is set.
    open_labels: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, seed: u64) Gen {
        return .{ .rng = .init(seed), .out = .init(gpa) };
    }

    fn r(g: *Gen) std.Random {
        return g.rng.random();
    }

    fn below(g: *Gen, n: u32) u32 {
        assert(n > 0);
        return g.r().uintLessThan(u32, n);
    }

    fn w(g: *Gen, s: []const u8) void {
        g.out.writer.writeAll(s) catch @panic("OOM");
    }

    fn p(g: *Gen, comptime fmt: []const u8, values: anytype) void {
        g.out.writer.print(fmt, values) catch @panic("OOM");
    }

    /// A program: `n` top-level statements, each its own string.
    pub fn program(g: *Gen, gpa: std.mem.Allocator, n: u32) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            g.out.clearRetainingCapacity();
            g.statement();
            try list.append(gpa, try gpa.dupe(u8, g.out.written()));
        }
        assert(list.items.len == n);
        return list.items;
    }

    fn statement(g: *Gen) void {
        if (g.declared < vars and g.below(3) == 0) {
            g.p("let v{d} = ", .{g.declared});
            g.declared += 1;
            g.expr();
            return;
        }
        switch (g.below(27)) {
            26 => g.typedArrays(),
            25 => g.bigints(),
            23 => g.completions(),
            24 => g.asyncIteration(),
            19 => g.generators(),
            20 => g.iterables(),
            21 => g.symbols(),
            22 => g.properties(),
            10 => g.classBlock(),
            11 => g.accessors(),
            12 => g.collections(),
            13 => g.destructuring(),
            14 => g.asyncTools(),
            15 => g.control(),
            16 => g.counter(),
            17 => g.stringBuilding(),
            18 => g.ctorFunction(),
            0, 1, 2 => {
                g.w("out(");
                g.expr();
                g.w(")");
            },
            3 => if (g.declared > 0) {
                g.p("v{d} = ", .{g.below(g.declared)});
                g.expr();
            } else g.w("out(1)"),
            4 => g.ifStatement(),
            5 => g.loop(),
            6 => g.tryStatement(),
            7 => g.forOf(),
            8 => {
                g.w("out(((a, b) => { ");
                g.body();
                g.w(" return ");
                g.expr();
                g.w(" })(");
                g.expr();
                g.w(", ");
                g.expr();
                g.w("))");
            },
            else => {
                g.w("out(String(");
                g.expr();
                g.w("))");
            },
        }
    }

    /// One to three statements that only append to the output.
    fn body(g: *Gen) void {
        const n = 1 + g.below(3);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            g.w("out(");
            g.expr();
            g.w("); ");
        }
        assert(i == n);
    }

    /// A class with fields, a private field, a getter, methods, statics, and maybe a base.
    fn classBlock(g: *Gen) void {
        const derived = g.below(2) == 0;
        g.w("out((() => { ");
        if (derived) {
            g.w("class B { constructor(x) { this.base = x } who() { return 'B' + this.base } ");
            g.w("static s() { return 'sB' } } ");
        }
        g.w("class K");
        if (derived) g.w(" extends B");
        g.w(" { f = ");
        g.expr();
        g.w("; #p = ");
        g.expr();
        g.w("; static n = ");
        g.expr();
        if (derived and g.below(2) == 0) {
            g.w("; constructor(x) { super(x); this.made = ");
            g.expr();
            g.w(" }");
        } else if (!derived and g.below(2) == 0) {
            g.w("; constructor(x) { this.x = x }");
        }
        g.w(" get g() { return [this.f, this.#p] } set g(v) { this.#p = v } m(a) { return ");
        g.expr();
        g.w(" } ");
        if (derived) g.w("who() { return super.who() + 'K' } static s() { return super.s() + 'K' } ");
        g.w("toString() { return 'K!' + this.f } } ");
        g.w("const o = new K(");
        g.expr();
        g.w("); o.g = ");
        g.expr();
        g.w("; return [o.g, o.m(");
        g.expr();
        g.w("), JSON.stringify(o), String(o), `${o}`, o + '', Object.keys(o), K.n, ");
        g.w("o instanceof K, typeof K");
        if (derived) g.w(", o.who(), K.s(), o instanceof B, o.base");
        g.w("] })())");
    }

    /// An object literal with a getter and setter, read and written through every path.
    fn accessors(g: *Gen) void {
        g.w("out((() => { const o = { _v: ");
        g.expr();
        g.w(", get v() { return this._v }, set v(x) { this._v = x }, k: ");
        g.expr();
        g.w(" }; o.v = ");
        g.expr();
        g.w("; const c = { ...o }; return [o.v, o['v'], JSON.stringify(o), c.v, Object.values(o), ");
        g.w("Object.entries(o), Object.assign({}, o).v, Object.keys(o)] })())");
    }

    fn collections(g: *Gen) void {
        g.w("out((() => { const m = new Map([[");
        g.expr();
        g.w(", ");
        g.expr();
        g.w("], ['k', 1]]); m.set(");
        g.expr();
        g.w(", 2); const s = new Set([");
        g.expr();
        g.w(", ");
        g.expr();
        g.w(", 'k']); s.add(");
        g.expr();
        g.w("); m.delete('k'); return [m.size, [...m.keys()], [...m.values()], [...m], ");
        g.w("s.size, [...s], s.has('k'), m.has('k'), Array.from(s, (x) => typeof x)] })())");
    }

    /// A generator driven by `next`, `return`, `throw`, spread, and `yield*`, with `finally`.
    fn generators(g: *Gen) void {
        g.w("out((() => { const log = []; function* inner(a) { try { const x = yield a; ");
        g.w("yield [x, ");
        g.expr();
        g.w("]; return 'r' } finally { log.push('fin') } } function* gen(a) { const r = yield* inner(a); ");
        g.w("yield r; yield* [");
        g.expr();
        g.w(", 'z'] } const it = gen(");
        g.expr();
        const ends = [_][]const u8{
            "it.return(5)", "(() => { try { return it.throw(new Error('t')) } catch (e) { return e.message } })()",
            "it.next(9)",   "[...it]",
        };
        g.w("); const steps = [it.next(), it.next(");
        g.expr();
        g.p(")]; steps.push({s}); steps.push(it.next()); return [steps, log, [...gen(1)]] }})())", .{ends[g.below(ends.len)]});
    }

    /// A user iterable whose loop breaks, returns, or throws, logging `next` and `return`.
    fn iterables(g: *Gen) void {
        g.w("out((() => { const log = []; const it = { [Symbol.iterator]() { let i = 0; return { ");
        g.w("next() { log.push('n' + i); return { value: i++, done: i > ");
        g.p("{d}", .{g.below(5)});
        g.w(" } }, return() { log.push('r'); return {} } } } }; const got = []; try { for (const v of it) { ");
        const bodies = [_][]const u8{ "if (v == 1) break; ", "if (v == 2) throw new Error('x'); ", "", "got.push(...it); " };
        g.w(bodies[g.below(bodies.len)]);
        g.w("got.push(v) } } catch (e) { got.push(e.message) } const [a, b] = it; return [got, a, b, log, Array.from(it), ");
        g.w("new Set(it).size, Object.fromEntries([[");
        g.expr();
        g.w(", 1]])] })())");
    }

    fn symbols(g: *Gen) void {
        g.w("out((() => { const s = Symbol(");
        g.stringLiteral();
        g.w("); const o = { [s]: ");
        g.expr();
        g.w(", k: 1 }; return [typeof s, String(s), s.description, o[s], Object.keys(o), JSON.stringify(o), ");
        g.w("Object.getOwnPropertySymbols(o).length, s === Symbol.for('k'), Symbol.keyFor(Symbol.for('k')), ");
        g.w("Object.prototype.toString.call({ [Symbol.toStringTag]: 'T' })] })())");
    }

    /// Property attributes and locks, with the error of each refused change.
    fn properties(g: *Gen) void {
        const locks = [_][]const u8{ "freeze", "seal", "preventExtensions" };
        const lock = locks[g.below(locks.len)];
        g.w("out((() => { const r = []; const t = (f) => { try { r.push(f()) } catch (e) { r.push(e.message) } }; ");
        g.w("const o = { a: ");
        g.expr();
        g.w(" }; Object.defineProperty(o, 'b', { value: ");
        g.expr();
        g.p(", enumerable: {s} }}); const a = [1, 2]; Object.{s}(o); Object.{s}(a); ", .{ if (g.below(2) == 0) "true" else "false", lock, lock });
        g.w("t(() => { o.a = 3; return o.a }); t(() => { o.c = 1; return o.c }); t(() => delete o.a); t(() => a.push(1)); ");
        g.w("t(() => a.pop()); t(() => { a[0] = 9; return a }); t(() => Object.defineProperty(o, 'b', { value: 7 }).b); ");
        g.w("t(() => [Object.isFrozen(o), Object.isSealed(o), Object.isExtensible(o)]); ");
        g.w("t(() => Object.getOwnPropertyDescriptors(o)); t(() => Reflect.ownKeys(o)); ");
        g.w("t(() => Reflect.set(o, 'a', 4)); return r })())");
    }

    fn destructuring(g: *Gen) void {
        g.w("out((() => { const { a, b = ");
        g.expr();
        g.w(", ...r } = ");
        g.object();
        g.w(" ?? {}; const [x, , y = ");
        g.expr();
        g.w(", ...z] = ");
        g.array();
        g.w("; return [a, b, r, x, y, z] })())");
    }

    fn asyncTools(g: *Gen) void {
        switch (g.below(4)) {
            0 => {
                g.w("out(await tools.echo(");
                g.json();
                g.w("))");
            },
            1 => {
                g.w("out(await Promise.all([tools.echo(");
                g.json();
                g.w("), tools.echo(");
                g.json();
                g.w("), ");
                g.expr();
                g.w("]))");
            },
            2 => {
                g.w("try { await tools.fail(");
                g.json();
                g.w(") } catch (e) { out(e instanceof Error ? e.message : e) }");
            },
            else => {
                g.w("out(await (async (x) => { const y = await tools.echo(x); await null; return [y, ");
                g.expr();
                g.w("] })(");
                g.json();
                g.w("))");
            },
        }
    }

    /// A typed array, DataView, or ArrayBuffer built from edge values and changed by a few
    /// methods, printed element by element with -0 marked, or the error a step throws.
    fn typedArrays(g: *Gen) void {
        const kinds = [_][]const u8{ "Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array", "Int32Array", "Uint32Array", "Float16Array", "Float32Array", "Float64Array", "BigInt64Array", "BigUint64Array" };
        const k = g.below(kinds.len);
        const big = k >= 10;
        g.w("try { const show = (a) => Array.from(a, (x) => Object.is(x, -0) ? '-0' : String(x)).join(); ");
        g.p("const a = new {s}([", .{kinds[k]});
        const n = g.below(7);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (i > 0) g.w(", ");
            g.typedLeaf(big);
        }
        g.w("]); ");
        const steps = 1 + g.below(4);
        i = 0;
        while (i < steps) : (i += 1) g.typedStep(big, k >= 7 and k <= 9, k == 0);
        g.w("out(show(a)) } catch (e) { out(e.name + ': ' + e.message) }");
    }

    fn typedLeaf(g: *Gen, big: bool) void {
        if (big) {
            const edges = [_][]const u8{ "0n", "-1n", "1n", "(2n ** 63n)", "-(2n ** 63n)", "(2n ** 64n - 1n)", "(2n ** 64n + 5n)", "-(2n ** 65n + 3n)", "'12'", "true" };
            return g.w(edges[g.below(edges.len)]);
        }
        const edges = [_][]const u8{ "0", "-0", "1.5", "2.5", "-1.5", "255.5", "300", "-129", "65536", "1e10", "-1e10", "NaN", "Infinity", "-Infinity", "0.1", "65520", "1e-8", "'7'", "'x'", "true", "null", "undefined", "2 ** 31", "-(2 ** 31) - 1", "2 ** 53 + 2", "5e-324" };
        g.w(edges[g.below(edges.len)]);
    }

    fn typedStep(g: *Gen, big: bool, float: bool, int8: bool) void {
        const idx = [_][]const u8{ "0", "1", "-1", "5", "'1.5'", "'-0'", "-0", "2", "'2'", "NaN" };
        // A float kind's NaN bits are implementation-defined: zembed keeps one canonical NaN, where
        // quickjs-ng keeps the sign, so its bytes are never viewed.
        switch (g.below(if (float) 9 else 12)) {
            0 => {
                g.p("a[{s}] = ", .{idx[g.below(idx.len)]});
                g.typedLeaf(big);
                g.w("; ");
            },
            1 => g.p("out(String(a[{s}])); ", .{idx[g.below(idx.len)]}),
            2 => {
                g.w("a.fill(");
                g.typedLeaf(big);
                g.p(", {d}, {d}); ", .{ @as(i32, @intCast(g.below(6))) - 2, @as(i32, @intCast(g.below(8))) - 2 });
            },
            3 => g.p("out(show(a.slice({d}, {d}))); ", .{ @as(i32, @intCast(g.below(6))) - 3, @as(i32, @intCast(g.below(8))) - 3 }),
            4 => g.p("out(show(a.subarray({d}).fill(a[0] ?? 0))); ", .{@as(i32, @intCast(g.below(5))) - 2}),
            5 => g.w(if (g.below(2) == 0) "a.sort(); " else "a.reverse(); "),
            6 => g.p("a.copyWithin({d}, {d}); ", .{ g.below(4), @as(i32, @intCast(g.below(5))) - 2 }),
            7 => {
                const offs = [_][]const u8{ "0", "1", "3" };
                g.p("a.set([", .{});
                g.typedLeaf(big);
                g.p("], {s}); ", .{offs[g.below(offs.len)]});
            },
            // The reverse scan of an Int8Array compares each byte with a 16-bit copy of
            // the value, so `lastIndexOf(-1)` returns -1 (`js_typed_array_indexOf`, `scan8`, in
            // quickjs-ng 0.18.0 `quickjs.c`). An Int8Array searches through Array.prototype.
            8 => g.p("out([a.indexOf(a[{d}]), a.includes(a[1]), {s}, a.length, a.byteLength].join()); ", .{
                g.below(3),
                if (int8) "Array.prototype.lastIndexOf.call(a, a[0])" else "a.lastIndexOf(a[0])",
            }),
            9 => g.p("out(show(new Uint8Array(a.buffer, {d}))); ", .{g.below(3)}),
            10 => {
                const ops = [_][]const u8{ "getInt8", "getUint16", "getInt32", "getFloat32", "getFloat64", "getBigInt64", "getFloat16", "getUint32" };
                g.p("out(String(new DataView(a.buffer).{s}({d}, {s}))); ", .{ ops[g.below(ops.len)], g.below(9), if (g.below(2) == 0) "true" else "false" });
            },
            else => g.w("out(new Uint8Array(a.buffer).toBase64() + ' ' + new Uint8Array(a.buffer).toHex()); "),
        }
    }

    /// BigInt arithmetic, a comparison, or a conversion, whose error prints when it throws.
    /// Comparisons with a number stay within 2^40, where quickjs-ng 0.18 compares exactly.
    fn bigints(g: *Gen) void {
        g.w("try { out(");
        switch (g.below(6)) {
            0 => {
                g.w("String(");
                g.bigExpr(0);
                g.w(")");
            },
            1 => {
                const ops = [_][]const u8{ " < ", " <= ", " > ", " >= ", " == ", " === ", " != " };
                g.bigExpr(1);
                g.w(ops[g.below(ops.len)]);
                g.bigExpr(1);
            },
            2 => {
                const ops = [_][]const u8{ " < ", " > ", " == ", " != " };
                g.p("{d}n", .{@as(i64, g.below(2000)) - 1000});
                g.w(ops[g.below(ops.len)]);
                const nums = [_][]const u8{ "0", "-1", "999.5", "-1000.25", "1e12", "'12'", "'x'", "true", "NaN", "Infinity", "null" };
                g.w(nums[g.below(nums.len)]);
            },
            3 => {
                g.w("(");
                g.bigExpr(1);
                g.p(").toString({d})", .{2 + g.below(35)});
            },
            4 => {
                g.p("BigInt.as{s}N({d}, ", .{ if (g.below(2) == 0) "Int" else "Uint", g.below(140) });
                g.bigExpr(1);
                g.w(")");
            },
            else => {
                g.w("typeof (");
                g.bigExpr(2);
                g.w(") + Number(");
                g.bigExpr(2);
                g.w(")");
            },
        }
        g.w(") } catch (e) { out(e.name + ': ' + e.message) }");
    }

    fn bigExpr(g: *Gen, depth: u32) void {
        if (depth >= 3 or g.below(3) == 0) return g.bigLeaf();
        switch (g.below(5)) {
            0 => {
                g.w(if (g.below(2) == 0) "-(" else "~(");
                g.bigExpr(depth + 1);
                g.w(")");
            },
            1 => {
                g.w("(");
                g.bigExpr(depth + 1);
                g.w(if (g.below(2) == 0) " << " else " >> ");
                g.p("{d}n)", .{@as(i64, g.below(270)) - 70});
            },
            2 => {
                g.w("(");
                g.bigExpr(depth + 1);
                g.p(" ** {d}n)", .{g.below(40)});
            },
            else => {
                const ops = [_][]const u8{ " + ", " - ", " * ", " / ", " % ", " & ", " | ", " ^ " };
                g.w("(");
                g.bigExpr(depth + 1);
                g.w(ops[g.below(ops.len)]);
                g.bigExpr(depth + 1);
                g.w(")");
            },
        }
    }

    fn bigLeaf(g: *Gen) void {
        switch (g.below(6)) {
            0 => g.p("{d}n", .{@as(i64, g.below(41)) - 20}),
            1 => {
                const edges = [_][]const u8{ "(2n ** 63n - 1n)", "-(2n ** 63n)", "(2n ** 64n)", "-(2n ** 64n - 1n)", "(2n ** 32n)", "0n", "-0n", "(10n ** 30n)" };
                g.w(edges[g.below(edges.len)]);
            },
            2 => {
                g.w(if (g.below(2) == 0) "0x" else "-0x");
                const n = 1 + g.below(60);
                var i: u32 = 0;
                while (i < n) : (i += 1) g.p("{x}", .{g.below(16)});
                g.w("n");
            },
            3 => g.p("BigInt({d})", .{@as(i64, g.below(1 << 30)) - (1 << 29)}),
            4 => {
                g.w("BigInt('");
                if (g.below(2) == 0) g.w("-");
                const n = 1 + g.below(40);
                var i: u32 = 0;
                while (i < n) : (i += 1) g.p("{d}", .{g.below(10)});
                g.w("')");
            },
            else => g.p("{d}n", .{g.below(1 << 31)}),
        }
    }

    /// A value that survives the round trip through a tool's JSON input.
    fn json(g: *Gen) void {
        const values = [_][]const u8{
            "1",    "0",  "-2.5", "'s'", "''", "null", "true", "[1, 'a']", "{ a: 1, b: [null] }",
            "'日本'",
            "1e21", "[]", "{}",
        };
        g.w(values[g.below(values.len)]);
    }

    fn control(g: *Gen) void {
        switch (g.below(4)) {
            0 => {
                g.w("{ let n = 0; while (n < ");
                g.p("{d}", .{g.below(5)});
                g.w(") { n++; out(n + ");
                g.expr();
                g.w(") } }");
            },
            1 => {
                g.w("{ let n = 0; do { out(n); n++ } while (n < ");
                g.p("{d}", .{g.below(4)});
                g.w(") }");
            },
            2 => {
                g.w("switch (");
                g.expr();
                g.w(") { case 1: out('one'); case 'a': out('a'); break; case null: out('null'); ");
                g.w("break; default: out('default') }");
            },
            else => {
                g.w("{ outer: for (let i = 0; i < 3; i++) { for (let j = 0; j < 3; j++) { ");
                g.w("if (j === 1) continue outer; if (i === 2) break outer; out([i, j]) } } }");
            },
        }
    }

    /// Nested loops and try blocks inside an async function, left by `break`, `continue`,
    /// `return`, and `throw` at seeded points, so each completion runs every `finally` and
    /// closes every iterator it leaves in order.
    fn completions(g: *Gen) void {
        g.w("out(await (async () => { const log = []; const it = (n) => ({ i: 0, ");
        g.w("[Symbol.iterator]() { return this }, next() { return { value: this.i, done: this.i++ >= n } }, ");
        g.w("return() { log.push('close' + n); return {} } }); try { ");
        g.completionBlock(0);
        g.w(" } catch (e) { log.push('caught ' + e) } return log })())");
    }

    fn completionBlock(g: *Gen, depth: u32) void {
        const label = [_][]const u8{ "a", "b", "c" };
        if (depth >= 3 or g.below(4) == 0) return g.completionJump(depth);
        const n = 1 + g.below(3);
        const kind = g.below(5);
        const saved = g.open_labels;
        defer g.open_labels = saved;
        if (kind < 3) g.open_labels |= @as(u32, 1) << @intCast(depth);
        switch (kind) {
            0 => g.p("{s}: for (const x{d} of it({d})) {{ log.push('x{d}=' + x{d}); ", .{ label[depth], depth, n, depth, depth }),
            1 => g.p("{s}: for await (const x{d} of it({d})) {{ log.push('a{d}=' + x{d}); ", .{ label[depth], depth, n, depth, depth }),
            2 => g.p("{s}: for (let x{d} = 0; x{d} < {d}; x{d}++) {{ log.push('i{d}=' + x{d}); ", .{ label[depth], depth, depth, n, depth, depth, depth }),
            3 => g.w("try { log.push('try'); "),
            else => g.w("try { log.push('try'); "),
        }
        g.completionBlock(depth + 1);
        if (kind == 3) {
            g.w(" } finally { log.push('finally'); ");
            if (g.below(4) == 0) g.completionJump(depth);
            g.w(" }");
            return;
        }
        if (kind == 4) {
            g.w(" } catch (e) { log.push('catch ' + e); ");
            if (g.below(3) == 0) g.completionJump(depth);
            g.w(" }");
            return;
        }
        g.w(" }");
    }

    fn completionJump(g: *Gen, depth: u32) void {
        _ = depth;
        const label = [_][]const u8{ "a", "b", "c" };
        g.w("log.push('jump'); ");
        switch (g.below(7)) {
            0 => g.w("if (log.length > 3) break; "),
            1 => g.w("if (log.length % 2) continue; "),
            2 => g.w("if (log.length > 4) return log; "),
            3 => g.w("if (log.length > 5) throw 'boom'; "),
            4, 5 => {
                const pick = g.below(3);
                if (g.open_labels & (@as(u32, 1) << @intCast(pick)) == 0) return;
                const word = if (g.below(2) == 0) "break" else "continue";
                g.p("if (log.length > 2) {s} {s}; ", .{ word, label[pick] });
            },
            else => g.w("await null; "),
        }
    }

    /// Async generators and `for await`: values, awaits, `yield*`, early exits, and requests
    /// that queue.
    fn asyncIteration(g: *Gen) void {
        g.w("out(await (async () => { const log = []; async function* gen(n) { try { for (let i = 0; i < n; i++) { ");
        if (g.below(2) == 0) g.w("await null; ");
        g.w("const r = yield i; if (r !== undefined) log.push('got ' + r) } ");
        if (g.below(2) == 0) g.w("yield* [10, 11]; ");
        if (g.below(3) == 0) g.w("throw 'end'; ");
        g.w("return 'done' } finally { log.push('fin') } } ");
        switch (g.below(3)) {
            0 => g.p("for await (const v of gen({d})) {{ log.push(v); if (v === {d}) break }} ", .{
                g.below(4),
                g.below(3),
            }),
            // Version 0.18.0 never settles a `return()` after requests queued on a generator
            // that completes, so the queued requests here are all `next()`. It also never
            // settles requests queued on a generator that completes at its first `next()`,
            // where djs and node do, so the generator yields at least once.
            1 => g.p("const it = gen({d}); log.push(await Promise.all([it.next(), it.next('x'), it.next()])) ", .{1 + g.below(3)}),
            else => g.p("const it = gen({d}); log.push(await it.next(), await it.throw('t').catch((e) => 'rej ' + e), await it.next()) ", .{g.below(4)}),
        }
        g.w("; return log })().catch((e) => 'outer ' + e))");
    }

    fn counter(g: *Gen) void {
        g.w("out((() => { const make = (n) => { let c = n; return { inc: () => ++c, get: () => c } }; ");
        g.w("const a = make(");
        g.number();
        g.w("); a.inc(); a.inc(); const b = make(");
        g.expr();
        g.w("); b.inc(); return [a.get(), b.get(), typeof a.inc] })())");
    }

    fn stringBuilding(g: *Gen) void {
        g.w("out((() => { let s = ''; for (let i = 0; i < ");
        g.p("{d}", .{g.below(6)});
        g.w("; i++) s += String(");
        g.expr();
        g.w(") + i; return [s, s.length, s.replace(/[0-9]+/g, '#'), /a|b/.test(s), ");
        g.w("s.split('').reverse().join(''), (s.match(/\\d/g) ?? []).length] })())");
    }

    fn ctorFunction(g: *Gen) void {
        g.w("out((() => { function P(x) { this.x = x } P.prototype.get = function () { ");
        g.w("return this.x }; const p = new P(");
        g.expr();
        g.w("); return [p.get(), p instanceof P, Object.keys(p), JSON.stringify(p), ");
        g.w("Object.getPrototypeOf(p) === P.prototype] })())");
    }

    fn ifStatement(g: *Gen) void {
        g.w("if (");
        g.expr();
        g.w(") { ");
        g.body();
        g.w("} else { ");
        g.body();
        g.w("}");
    }

    fn loop(g: *Gen) void {
        const names = [_][]const u8{ "i", "j" };
        const name = names[@min(g.loop_depth, 1)];
        if (g.loop_depth >= 2) return g.w("out(0)");
        g.loop_depth += 1;
        defer g.loop_depth -= 1;
        g.p("for (let {s} = 0; {s} < {d}; {s}++) {{ ", .{ name, name, g.below(5), name });
        if (g.below(4) == 0) g.p("if ({s} === 2) continue; ", .{name});
        if (g.below(5) == 0) g.p("if ({s} === 3) break; ", .{name});
        g.p("out({s} + ':' + ", .{name});
        g.expr();
        g.w("); }");
    }

    fn forOf(g: *Gen) void {
        g.w("for (const x of ");
        switch (g.below(3)) {
            0 => g.array(),
            1 => g.stringLiteral(),
            else => g.w("[1, 'a', null, [2], { k: 3 }]"),
        }
        g.w(") { out(x); out(");
        g.expr();
        g.w(") }");
    }

    fn tryStatement(g: *Gen) void {
        g.w("try { ");
        switch (g.below(4)) {
            0 => {
                g.w("throw ");
                g.expr();
            },
            1 => g.w("null.x"),
            2 => {
                g.w("JSON.parse(");
                g.stringLiteral();
                g.w(")");
            },
            else => {
                g.w("out(");
                g.expr();
                g.w(")");
            },
        }
        g.w(" } catch (e) { out(e instanceof Error ? e.name + ': ' + e.message : e) }");
        if (g.below(2) == 0) g.w(" finally { out('finally') }");
    }

    pub fn expr(g: *Gen) void {
        if (g.depth >= max_depth) return g.leaf();
        g.depth += 1;
        defer g.depth -= 1;
        switch (g.below(16)) {
            0, 1, 2 => g.leaf(),
            3, 4, 5 => g.binary(),
            6 => g.unary(),
            7 => {
                g.w("(");
                g.expr();
                g.w(" ? ");
                g.expr();
                g.w(" : ");
                g.expr();
                g.w(")");
            },
            8 => g.array(),
            9 => g.object(),
            10, 11 => g.method(),
            12 => g.member(),
            13 => g.template(),
            14 => g.global(),
            else => g.closure(),
        }
    }

    fn leaf(g: *Gen) void {
        switch (g.below(8)) {
            0, 1 => g.number(),
            2, 3 => g.stringLiteral(),
            4 => {
                const words = [_][]const u8{ "true", "false", "null", "undefined" };
                g.w(words[g.below(4)]);
            },
            else => if (g.declared > 0) g.p("v{d}", .{g.below(g.declared)}) else g.number(),
        }
    }

    fn number(g: *Gen) void {
        const special = [_][]const u8{
            "0",    "-0",      "1",    "-1",               "2",         "3",          "7",
            "10",   "255",     "0.5",  "0.1",              "1.5",       "-2.5",       "1e21",
            "1e-7", "123.456", "NaN",  "Infinity",         "-Infinity", "2147483647", "4294967296",
            "0x1f", "0b101",   "0o17", "9007199254740993", "1_000",     "100",        "65",
        };
        if (g.below(3) == 0) return g.p("{d}", .{g.below(1000)});
        g.w(special[g.below(special.len)]);
    }

    fn stringLiteral(g: *Gen) void {
        const strings = [_][]const u8{
            "''",      "'a'",      "'abc'",   "'Hello World'", "'  pad  '",     "'1'",
            "'10'",    "'-3.5'",   "'0x10'",
            "'é'",
            "'日本語'",
            "'😀x'",
            "'a,b,c'", "'\\n\\t'", "'\"q\"'", "'{\"a\":1}'",   "'[1,2]'",       "'null'",
            "'true'",  "'a-b_c'",  "'AbC'",   "'\\u00ff'",     "'x'.repeat(3)",
        };
        g.w(strings[g.below(strings.len)]);
    }

    fn binary(g: *Gen) void {
        const ops = [_][]const u8{
            "+",   "-",  "*",   "/",  "%",   "**", "&", "|",  "^",  "<<", ">>",
            ">>>", "==", "===", "!=", "!==", "<",  ">", "<=", ">=", "&&", "||",
            "??",  "+",  "+",   "in",
        };
        const op = ops[g.below(ops.len)];
        g.w("(");
        if (std.mem.eql(u8, op, "in")) {
            g.stringLiteral();
            g.w(" in ");
            g.object();
        } else {
            g.expr();
            g.p(" {s} ", .{op});
            g.expr();
        }
        g.w(")");
    }

    fn unary(g: *Gen) void {
        const ops = [_][]const u8{ "-", "+", "!", "~", "typeof ", "void " };
        g.w("(");
        g.w(ops[g.below(ops.len)]);
        g.expr();
        g.w(")");
    }

    fn array(g: *Gen) void {
        g.w("[");
        const n = g.below(5);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (i > 0) g.w(", ");
            if (g.below(8) == 0) g.w("...");
            g.expr();
        }
        g.w("]");
    }

    fn object(g: *Gen) void {
        const keys = [_][]const u8{ "a", "b", "length", "'x y'", "1", "0", "__proto__x", "k" };
        g.w("({");
        const n = g.below(4);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (i > 0) g.w(", ");
            g.p("{s}: ", .{keys[g.below(keys.len)]});
            g.expr();
        }
        g.w("})");
    }

    fn member(g: *Gen) void {
        const props = [_][]const u8{ ".length", "[0]", "[1]", ".a", "?.a", "?.[0]", "['b']", ".k" };
        g.w("(");
        g.expr();
        g.w(")");
        g.w(props[g.below(props.len)]);
    }

    /// A template in parentheses: quickjs-ng 0.18.0 reads a `/` right after a template inside a
    /// pattern's default as a regular expression and rejects the cell (`variable name
    /// expected`), which no other engine does.
    fn template(g: *Gen) void {
        g.w("(`t");
        g.w("${");
        g.expr();
        g.w("}-${");
        g.expr();
        g.w("}`)");
    }

    fn closure(g: *Gen) void {
        g.w("((x) => ");
        g.expr();
        g.w(")(");
        g.expr();
        g.w(")");
    }

    fn global(g: *Gen) void {
        const calls = [_][]const u8{
            "Math.max",         "Math.min",       "Math.floor",  "Math.round",           "Math.abs",
            "Math.trunc",       "Math.sign",      "Math.ceil",   "Math.sqrt",            "Number",
            "String",           "Boolean",        "parseInt",    "parseFloat",           "isNaN",
            "Number.isInteger", "Array.isArray",  "Object.keys", "Object.values",        "JSON.stringify",
            "Array.from",       "Object.entries", "isFinite",    "Number.isSafeInteger",
        };
        g.w(calls[g.below(calls.len)]);
        g.w("(");
        g.expr();
        if (g.below(3) == 0) {
            g.w(", ");
            g.expr();
        }
        g.w(")");
    }

    fn method(g: *Gen) void {
        const string_methods = [_][]const u8{
            "slice",    "indexOf",    "includes", "split",       "toUpperCase", "trim",
            "padStart", "at",         "charAt",   "replace",     "startsWith",  "repeat",
            "concat",   "substring",  "endsWith", "lastIndexOf", "toLowerCase", "charCodeAt",
            "padEnd",   "replaceAll", "trimEnd",  "search",      "match",       "codePointAt",
        };
        const array_methods = [_][]const u8{
            "slice", "indexOf", "includes", "join",  "concat",  "at",     "reverse",     "flat",
            "fill",  "push",    "pop",      "shift", "unshift", "splice", "lastIndexOf", "keys",
            "sort",
        };
        const callback_methods = [_][]const u8{
            "map", "filter", "some", "every", "find", "findIndex", "flatMap", "reduce", "forEach",
        };
        switch (g.below(5)) {
            0, 1 => {
                g.w("String(");
                g.expr();
                g.p(").{s}(", .{string_methods[g.below(string_methods.len)]});
                g.args();
            },
            2 => {
                g.array();
                g.p(".{s}(", .{array_methods[g.below(array_methods.len)]});
                g.args();
            },
            3 => {
                g.array();
                g.p(".{s}((x, i) => ", .{callback_methods[g.below(callback_methods.len)]});
                g.expr();
                g.w(")");
            },
            else => {
                const number_methods = [_][]const u8{ "toFixed", "toString", "toPrecision", "toExponential" };
                const name = number_methods[g.below(number_methods.len)];
                const digits = g.below(2) == 0;
                // A radix string follows V8, not quickjs-ng, by design (`src/number.zig`), and
                // the two agree only on integers below 2^53, where both digits are exact.
                const radix = digits and std.mem.eql(u8, name, "toString");
                g.w(if (radix) "Number(Math.trunc(" else "Number(");
                g.expr();
                g.p("{s}).{s}(", .{ if (radix) ") % 9007199254740992" else "", name });
                if (digits) g.p("{d}", .{g.below(22)});
                g.w(")");
            },
        }
    }

    fn args(g: *Gen) void {
        const n = g.below(3);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (i > 0) g.w(", ");
            g.expr();
        }
        g.w(")");
    }
};
