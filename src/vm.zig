//! The interpreter. It never recurses on the Zig stack for a JavaScript call: frames live in
//! a host-supplied array and the dispatch loop returns to the host between any two
//! instructions, so a run can stop on its fuel and continue later. An `await` copies its
//! frame's slice of the stack into an activation object in the heap and returns, and a job
//! resumes it.
//!
//! Builtins that call back into JavaScript (`map`, `then` handlers, `sort` comparators) are
//! JavaScript themselves, in `src/builtins.js`, so no native ever calls a function. The few
//! natives that redirect a call (`call`, `apply`, bound functions, `new Promise`) rewrite the
//! stack and dispatch again.
//!
//! Every allocation may fail with `error.NeedGc`. An instruction allocates before it changes
//! the stack, the pc, or any object, so the loop collects and runs the instruction again
//! (`src/gc.zig`). A second failure throws the preallocated out-of-memory RangeError.

const std = @import("std");
const regexp = @import("regexp.zig");
const bigint = @import("bigint.zig");
const typed = @import("typed.zig");
const assert = std.debug.assert;
const bc = @import("bytecode.zig");
const heap_mod = @import("heap.zig");
const number = @import("number.zig");

const Op = bc.Op;
const Heap = heap_mod.Heap;
const Value = heap_mod.Value;
const Object = heap_mod.Object;
const Prop = heap_mod.Prop;
const Class = heap_mod.Class;

/// `NeedJs`: an instruction met an object whose conversion to a primitive runs JavaScript. It
/// changed nothing, and the run loop converts `Vm.need_value` in JavaScript and runs it again.
/// `NeedHost`: a synchronous host call blocked on an answer the host sends later. It changed
/// nothing, and the run stops as a fuel pause does, so the call runs again once answered.
pub const Error = error{ NeedGc, Throw, NeedJs, NeedHost };

/// The bit of a synchronous host reply's length that marks a blocked call (`Vm.sync_call`).
pub const sync_blocked: u32 = 1 << 31;

/// The native an image's scripts call through `Vm.image_call`.
/// `realm` prepares a child realm before its initializers run.
pub const ImageCall = enum(u8) { script, intl, realm };

/// The most elements an array buffers, so its element cell's byte size fits in a `u32`.
pub const max_elements: u32 = 1 << 28;

/// Why `run` returned.
pub const Status = enum { done, threw, out_of_fuel, exited };

/// A frame's flags.
pub const flag_resumed: u8 = 1;
pub const flag_host: u8 = 2;
pub const flag_job: u8 = 4;
pub const flag_construct: u8 = 8;
pub const flag_executor: u8 = 16;
/// The frame's completion goes nowhere: a class's field initializer, or a setter.
pub const flag_discard: u8 = 32;
/// The frame runs an iterator's `return` while an exception unwinds, saved on the caller's
/// stack just below the frame: the exception continues once the frame ends either way.
pub const flag_rethrow: u8 = 64;
/// The frame runs a generator's body, and `derived` holds the generator object.
pub const flag_generator: u8 = 128;

/// Code flags, in `Code.flags`.
pub const code_async: u16 = 1;
pub const code_arrow: u16 = 2;
pub const code_rest: u16 = 4;
pub const code_method: u16 = 8;
pub const code_class: u16 = 16;
pub const code_derived: u16 = 32;
pub const code_generator: u16 = 64;
/// An async generator: generator code whose `await` yields a marker (`compiler.emitAwait`).
pub const code_async_gen: u16 = 512;
/// The function has a name of its own, from a declaration or a named function expression,
/// which identifies the constructor in diagnostics.
pub const code_named: u16 = 128;
/// The function reads `arguments`, so a call makes the object.
pub const code_arguments: u16 = 256;
/// A function from a Function constructor without `"use strict"`: a nullish `this` binds
/// the global object and a primitive one its box, as in sloppy code.
pub const code_sloppy_this: u16 = 1024;
/// An arrow needs the enclosing method's home object.
pub const code_lexical_super: u16 = 2048;
/// A derived constructor shares its receiver box, or an arrow inherits its super call.
pub const code_shared_this: u16 = 4096;
pub const code_global_this: u16 = 8192;
pub const code_sloppy: u16 = 16384;
pub const code_eval: u16 = 32768;

/// A run that stopped on its fuel: a host call whose frames start above `floor` and whose
/// result goes to stack index `base`, or the job queue.
pub const Paused = struct { kind: enum(u8) { none, call, jobs } = .none, floor: u32 = 0, base: u32 = 0 };

pub const Frame = struct {
    closure: u32,
    code: u32,
    pc: u32,
    /// The stack index of slot 0.
    base: u32,
    /// Where the call's result goes when the frame returns.
    ret_sp: u32,
    this: Value,
    rest: Value,
    /// The async function's result promise, or 0.
    promise: u32,
    /// The promise a job's or a promise executor's completion settles, or 0.
    derived: u32,
    /// The handler count when the frame started.
    handlers: u32,
    /// The natives between this frame and its caller, which a stack trace lists, as `via`.
    via: u32 = 0,
    /// The `arguments` object of a function that reads it, until its prologue stores it.
    args: Value = .undefined,
    flags: u8,
    /// The constructor `new` named, for a frame that constructs, else undefined.
    new_target: Value = .undefined,
    /// Where the frame's bytecode and constants start in the heap, and the bytecode's length:
    /// a cache that `run.fast` fills on a call and reads on a return, so a return reads no
    /// code cell. It holds while `epoch` equals `Vm.collections`, since only a collection
    /// moves cells. A snapshot writes it empty.
    cached_code: u32 = 0,
    cached_len: u32 = 0,
    cached_consts: u32 = 0,
    epoch: u32 = no_epoch,
};

/// The `Frame.epoch` of a frame whose cache is empty.
pub const no_epoch = std.math.maxInt(u32);

pub const Handler = struct {
    kind: HandlerKind,
    pc: u32,
    sp: u32,
};

/// What a handler does with a completion that leaves its range. An `iter` handler closes the
/// user iterator whose record sits at its `sp`, and has no `pc`.
pub const HandlerKind = enum(u8) { catch_, finally, iter };

/// The object offsets of the realm's prototypes and constructors.
pub const Realm = struct {
    /// The primary realm uses zero as its function tag, including image functions.
    primary: u32 = 0,
    active: u32 = 0,
    symbols: u32 = 0,
    global: u32 = 0,
    /// The declarative part of the global environment, separate from object properties.
    lexical: u32 = 0,
    object: u32 = 0,
    function: u32 = 0,
    array: u32 = 0,
    string: u32 = 0,
    number: u32 = 0,
    boolean: u32 = 0,
    err: u32 = 0,
    type_error: u32 = 0,
    range_error: u32 = 0,
    syntax_error: u32 = 0,
    reference_error: u32 = 0,
    eval_error: u32 = 0,
    uri_error: u32 = 0,
    internal_error: u32 = 0,
    aggregate_error: u32 = 0,
    suppressed_error: u32 = 0,
    /// `DisposableStack.prototype` and `AsyncDisposableStack.prototype`.
    disposable: u32 = 0,
    async_disposable: u32 = 0,
    promise: u32 = 0,
    map: u32 = 0,
    set: u32 = 0,
    weakmap: u32 = 0,
    weakset: u32 = 0,
    weakref: u32 = 0,
    registry: u32 = 0,
    regexp: u32 = 0,
    regexp_static: u32 = 0,
    /// The native iterator prototypes inherit from `iterator_proto`.
    iterator: u32 = 0,
    map_iterator: u32 = 0,
    set_iterator: u32 = 0,
    /// %IteratorPrototype%: `Iterator.prototype`, which holds the iterator helpers.
    iterator_proto: u32 = 0,
    /// %AsyncGeneratorPrototype%, whose own prototype is `async_iterator`.
    async_generator: u32 = 0,
    /// %AsyncIteratorPrototype%.
    async_iterator: u32 = 0,
    /// The prototype of generator objects, whose own prototype is `iterator`.
    generator: u32 = 0,
    result_done: u32 = 0,
    result_value: u32 = 0,
    /// %GeneratorFunction.prototype%, %AsyncFunction.prototype%, and
    /// %AsyncGeneratorFunction.prototype%: the prototypes of those kinds of closure.
    generator_function: u32 = 0,
    async_function: u32 = 0,
    async_generator_function: u32 = 0,
    date: u32 = 0,
    /// %ThrowTypeError%, the accessor of `callee`, `caller`, and `arguments`.
    thrower: u32 = 0,
    /// Arguments objects retain %Array.prototype.values% across prototype changes.
    array_values: u32 = 0,
    /// The out-of-memory RangeError, allocated up front.
    oom: u32 = 0,
    /// The value `exit()` throws, which no handler catches.
    exit_mark: u32 = 0,
    /// The object of slow paths that `builtins.js` registers.
    js: u32 = 0,
    /// The primitives that pending instructions converted in JavaScript, as an array of
    /// `[frame count, pc, object, primitive]` groups, or 0 for none (`run.zig`, `NeedJs`).
    converted: u32 = 0,
    symbol: u32 = 0,
    /// `BigInt.prototype`.
    bigint: u32 = 0,
    /// The prototypes of ArrayBuffer, DataView, %TypedArray%, and each typed array kind
    /// (`src/typed.zig`).
    array_buffer: u32 = 0,
    data_view: u32 = 0,
    typed_array: u32 = 0,
    ta_int8: u32 = 0,
    ta_uint8: u32 = 0,
    ta_uint8c: u32 = 0,
    ta_int16: u32 = 0,
    ta_uint16: u32 = 0,
    ta_int32: u32 = 0,
    ta_uint32: u32 = 0,
    ta_float16: u32 = 0,
    ta_float32: u32 = 0,
    ta_float64: u32 = 0,
    ta_bigint64: u32 = 0,
    ta_biguint64: u32 = 0,
    /// The well-known symbols, as string cells flagged `symbol`.
    sym_iterator: u32 = 0,
    sym_async_iterator: u32 = 0,
    sym_has_instance: u32 = 0,
    sym_to_primitive: u32 = 0,
    sym_to_string_tag: u32 = 0,
    sym_species: u32 = 0,
    sym_is_concat_spreadable: u32 = 0,
    /// `Symbol.for`'s registry: a plain object from key to symbol.
    sym_registry: u32 = 0,
    /// The key `return`, made once so an unwind that closes an iterator allocates nothing.
    str_return: u32 = 0,
    /// The empty string.
    str_empty: u32 = 0,
    /// A value the host keeps in a realm image, such as a cell's compiled prelude, or 0.
    host: u32 = 0,
    /// `Error.stackTraceLimit` in its `value` and `Error.prepareStackTrace` in its own
    /// `prepare`, which no trace calls.
    error_state: u32 = 0,
    /// `performance`, whose `timeOrigin` the host sets when a run starts.
    performance: u32 = 0,
    /// `DOMException.prototype` is an Error object.
    dom_exception: u32 = 0,
    /// The function `modules.js` returns, which loads, evaluates, and reads modules, or 0
    /// before a host with modules enables them (`module.enable`).
    modules: u32 = 0,
    /// Compiled scripts that install fresh builtins in every realm of this image.
    initializers: u32 = 0,
};

pub const Source = struct { name: []const u8 = "", text: []const u8 = "" };

/// What `Vm.stackTrace` lists: the running native first, and where it starts.
pub const TraceOptions = struct { native: bool = false, after: u32 = 0 };

/// The length of `text`'s first `limit` lines.
fn lineCut(text: []const u8, limit: u32) usize {
    var lines: u32 = 0;
    for (text, 0..) |c, at| {
        if (c != '\n') continue;
        lines += 1;
        if (lines == limit) return at + 1;
    }
    assert(lines < limit);
    return text.len;
}

/// A host can park an agent at a fuel boundary. Its stack stays in the root set.
pub const Agent = struct {
    stack: []Value = &.{},
    frames: []Frame = &.{},
    handlers: []Handler = &.{},
    paused: Paused = .{},
    exception: Value = .undefined,
};

/// Time and randomness from the host, such as a replay journal. Each reader returns
/// milliseconds, or a number in [0, 1) for `number`. A value outside that range reads as 0.
/// A null reader keeps the system clock or the seeded generator.
pub const Sources = struct {
    context: ?*anyopaque = null,
    wall: ?Reader = null,
    monotonic: ?Reader = null,
    number: ?Reader = null,

    pub const Reader = *const fn (?*anyopaque) callconv(.c) f64;

    pub fn read(s: *const Sources, f: Reader) f64 {
        assert(@intFromPtr(f) != 0);
        const t = f(s.context);
        return if (std.math.isFinite(t) and t >= 0) t else 0;
    }
};

pub const Vm = struct {
    pub const collection_window = 896 << 10;

    heap: Heap,
    stack: []Value,
    sp: u32 = 0,
    frames: []Frame,
    fp: u32 = 0,
    handlers: []Handler,
    nh: u32 = 0,
    realm: Realm = .{},
    /// The job queue: a raw cell of `Value` triples, `job_head` of them done.
    jobs: u32 = 0,
    job_head: u32 = 0,
    job_len: u32 = 0,
    exception: Value = .undefined,
    fuel: u64 = std.math.maxInt(u64),
    /// Fuel a native that cannot stop midway, a regular expression match, may spend past
    /// `fuel`. A host that runs in slices sets it to the budget the slice leaves, so a match
    /// fails at the same step as an unsliced run.
    fuel_overdraft: u64 = 0,
    /// Fuel that natives which cannot stop midway spent, a match or a BigInt operation. A host
    /// reads it to tell that fuel from what its polled steps spent. A snapshot does not keep it.
    fuel_charged: u64 = 0,
    /// The host call or job run that stopped on its fuel, which `js.proceed` continues.
    paused: Paused = .{},
    agents: []Agent = &.{},
    transfer: ?u32 = null,
    entry: Value = .undefined,
    remaining: u64 = 0,
    /// The index where `findOwn` last found each key cell, by a hash of the cell. Objects that
    /// one literal or constructor makes hold a key at the same index, so the guess is checked
    /// against the object's props and needs no flush on a collection, a delete, or a thaw.
    own_cache: [own_cache_size]u32 = @splat(0),
    /// A contiguous run of numeric properties in a large plain object's insertion order.
    indices: struct { owner: u32 = 0, epoch: u32 = 0, first: u32 = 0, end: u32 = 0 } = .{},
    /// The last lookup of each method site, by a hash of its code and pc (`run.inherited`).
    sites: [site_count]Site = @splat(.{}),
    /// Collector scratch: the mark stack.
    marks: []u32,
    /// The backtrack stack of a regular expression match.
    regexp_scratch: []u8,
    /// The start test of the last program `strings.run` matched, by its cell, which holds while
    /// `epoch` equals `collections`. A global replace runs one program at every match.
    regexp_lead: struct { cell: u32 = 0, epoch: u32 = 0, lead: ?regexp.First = null } = .{},
    /// Weak offsets into this collection epoch. A thaw starts with no match spans.
    matches: [8]MatchSpans = @splat(.{}),
    next_match: u3 = 0,
    /// A repeated JSON source can reuse scalar tokens until the next collection.
    json_tokens: struct { epoch: u32 = 0, source: u32 = 0, cell: u32 = 0, count: u32 = 0 } = .{},
    /// Weak candidates for split. A mutation can change any part, so compare its bytes.
    joined: struct { epoch: u32 = 0, source: u32 = 0, array: u32 = 0 } = .{},
    /// Host time in milliseconds and a seed for `Math.random`, set by the host. With `clock`,
    /// `Date` reads the time from the host at each call instead. The engine reads no clock.
    now_ms: f64 = 0,
    clock: ?*const fn () f64 = null,
    /// The host rebinds these after restore. No guest value contains a host address. A reply
    /// length with `sync_blocked` set means the call waits on the host: the output holds the
    /// call to report, `{"tool":...,"input":...}`, in the low bits' bytes.
    sync_ctx: ?*anyopaque = null,
    sync_call: ?*const fn (?*anyopaque, [*]const u8, u32, [*]u8, u32) callconv(.c) u32 = null,
    /// The natives an image's own scripts call, which the host of that image binds: its
    /// deferred scripts (`%ImageScript%`) and the Intl formatter (`%Intl%`, `src/intl`).
    image_call: ?*const fn (*Vm, ImageCall, []const Value) Error!Value = null,
    /// The locale data the host's Intl formatter reads, opaque to the engine. The host rebinds
    /// it after restore, as it does `image_call`.
    intl_source: ?*const anyopaque = null,
    /// The host's monotonic clock in milliseconds, which `performance.now()` reads, and the
    /// reading `performance.timeOrigin` holds.
    monotonic: ?*const fn () f64 = null,
    time_origin: f64 = 0,
    random_state: u64 = 0x9E3779B97F4A7C15,
    /// Host sources that replace both clocks and `Math.random`, for replay from a journal. The
    /// host rebinds them after restore, as it does `sync_call`. Each reader takes `context`.
    journal: ?Sources = null,
    /// A deterministic cell reads `now_ms` as its only clock, which the host advances with
    /// each settled call and each reading of `journal.wall`, and draws `Math.random` and crypto
    /// bytes from `random_state`. The cell sets it after a thaw from its own snapshot header,
    /// so it is no snapshot scalar.
    deterministic: bool = false,
    /// Whether `exit()` ran.
    exited: bool = false,
    /// Stack depth of the last instruction's retry, to detect a second `NeedGc`.
    gc_retry: bool = false,
    /// Values the host keeps alive across collections, such as the module's promise.
    extra_roots: [4]Value = @splat(.undefined),
    mark_top: u32 = 0,
    collections: u32 = 0,
    /// Soft collection threshold in bytes above the pinned realm, independent of the hard cap.
    collect_after: u32 = collection_window,
    /// Whether the last collection kept more than four fifths of the heap.
    grew: bool = false,
    /// Largest successful projection of heap use above the realm for a large buffer.
    buffer_peak: u32 = 0,
    /// Aligned store size for a length constructor about to retry, or zero.
    buffer_request: u32 = 0,
    /// Start of one free byte cell. Each collection discards the previous offset.
    buffer_gap: u32 = 0,
    /// The top of the realm `js.restore` restored, or 0. A collection never moves a cell below
    /// it, so those pages stay equal to the realm image wherever the run left them alone.
    pinned: u32 = 0,
    /// The bytecode of code cell `code` as of collection `collections`, for dispatch.
    code_cache: struct { code: u32 = 0, collections: u32 = 0, bytes: []const u8 = &.{} } = .{},
    /// Check the heap's shape after each collection, in stress runs.
    verify_heap: bool = false,
    /// The derived promise the next job or executor frame takes, set just before `enter`.
    pending_derived: u32 = 0,
    /// The native function object running now.
    current_native: Value = .undefined,
    /// Natives that a call goes through before its frame starts, innermost in the low 16 bits,
    /// each as its builtin index plus 1: `call` and `apply`, and a generator's `next`. A stack
    /// trace lists them as native frames.
    via: u32 = 0,
    /// The JavaScript function a native asked to run in its place (`slowPath`), or undefined.
    redirect: Value = .undefined,
    /// The object an instruction that failed with `NeedJs` must convert, and the hint: 0 for
    /// number, 1 for string, 2 for ArraySetLength. Read before anything allocates.
    need_value: Value = .undefined,
    need_hint: u8 = 0,
    /// How many `joinArray` calls are converting arrays nested in each other.
    join_depth: u32 = 0,
    /// Whether a native runs now, so an error it throws includes `at name (native)`.
    in_native: bool = false,
    /// Whether the native running now was called with `new`.
    constructing: bool = false,
    /// Whether the native running now was called by `super(...)`, so `new.target` is a class
    /// that extends it, as an abstract class such as `Iterator` requires.
    from_super: bool = false,
    /// Each compiled source's name and text, for stack traces. A source with an empty name
    /// is the engine's own and its frames stay out of traces.
    sources: [4]Source = @splat(.{}),
    /// The allocator the compiler takes for its scratch when a Function constructor compiles
    /// at run time. The host sets it, and without it the constructors throw.
    compile_gpa: ?std.mem.Allocator = null,
    /// The host's `module.Loader` while a module load runs, in builds with modules.
    module_loader: ?*const anyopaque = null,

    /// Publish a result only after all fallible work on its operands succeeds.
    pub fn land(vm: *Vm, dst: u32, result: Value) void {
        assert(dst < vm.stack.len);
        vm.stack[dst] = result;
        vm.sp = dst + 1;
    }

    pub fn frame(vm: *Vm) *Frame {
        assert(vm.fp > 0);
        return &vm.frames[vm.fp - 1];
    }

    pub fn realmStorage(vm: *Vm) Error!u32 {
        return vm.heap.rawCell(.values, @typeInfo(Realm).@"struct".field_names.len * 8);
    }

    /// Inactive realms hold traced offsets, so a collection can move their intrinsics.
    pub fn saveRealm(vm: *Vm) void {
        const r = &vm.realm;
        const slots = vm.heap.rawMut(Value, if (r.active == 0) r.primary else r.active);
        inline for (@typeInfo(Realm).@"struct".field_names, 0..) |name, i| {
            const at = @field(r, name);
            slots[i] = if (at == 0) .undefined else Value.object(at);
        }
    }

    pub fn selectRealm(vm: *Vm, target: u32) void {
        if (vm.realm.active == target) return;
        vm.saveRealm();
        const slots = vm.heap.raw(Value, if (target == 0) vm.realm.primary else target);
        inline for (@typeInfo(Realm).@"struct".field_names, 0..) |name, i| {
            @field(vm.realm, name) = if (slots[i] == .undefined) 0 else slots[i].payload();
        }
        assert(vm.realm.active == target);
    }

    pub fn obj(vm: *Vm, v: Value) callconv(heap_mod.hot) *const Object {
        assert(v.isObject());
        return vm.heap.obj(v.payload());
    }

    /// Object `v`, for a write. Marks its realm pages for the next recycle.
    pub fn objMut(vm: *Vm, v: Value) callconv(heap_mod.hot) *Object {
        assert(v.isObject());
        return vm.heap.objMut(v.payload());
    }

    /// Asks for slow path `name` of `builtins.js` to run in place of the current native, with
    /// the same `this` and arguments. A native returns this before it changes anything, and
    /// does so when it would otherwise have to call JavaScript: a getter or a `toString`.
    pub fn slowPath(vm: *Vm, name: []const u8) Error!Value {
        assert(vm.realm.js != 0);
        const f = try getProp(vm, Value.object(vm.realm.js), try vm.key(name));
        assert(isCallable(vm, f));
        vm.redirect = f;
        return .hole;
    }

    /// Throws `value`. Natives return the error this returns.
    pub fn throwValue(vm: *Vm, value: Value) Error {
        vm.exception = value;
        assert(vm.fp <= vm.frames.len);
        return error.Throw;
    }

    /// Throws a new error of the class whose prototype is `proto` with `message`.
    pub fn throwError(vm: *Vm, proto: u32, message: []const u8) Error {
        const e = try vm.newError(proto, message);
        return vm.throwValue(e);
    }

    pub fn throwType(vm: *Vm, comptime fmt: []const u8, args: anytype) Error {
        var buf: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        return vm.throwError(vm.realm.type_error, message);
    }

    pub fn newError(vm: *Vm, proto: u32, message: []const u8) Error!Value {
        const msg = try vm.heap.utf8(message);
        const e = try vm.newObject(proto, .err);
        try setOwn(vm, e, try vm.key("message"), Value.string(msg), prop_hidden);
        const stack = try vm.stackTrace(.{ .native = true });
        vm.objMut(e).value = Value.string(stack);
        return e;
    }
    /// The string for an ASCII property name.
    pub fn key(vm: *Vm, name: []const u8) Error!u32 {
        return vm.heap.latin1(name);
    }

    pub fn newObject(vm: *Vm, proto: u32, class: Class) Error!Value {
        const at = try vm.heap.alloc(.object, @sizeOf(Object) - 16);
        const o = vm.heap.objMut(at);
        o.class = class;
        o.proto = proto;
        if (class == .closure or class == .native or class == .regexp) o.pad2 = vm.realm.active;
        o.value = .undefined;
        return Value.object(at);
    }

    /// A new plain object with an inline property table of `room` entries (`heap.inline_props`),
    /// or an ordinary one for no room.
    pub fn newPlainObject(vm: *Vm, proto: u32, room: u32) Error!Value {
        assert(room <= heap_mod.max_inline);
        if (room == 0) return vm.newObject(proto, .plain);
        // Every object cell holds a whole `Object`, so a table of one entry has room for two.
        const table = heap_mod.inline_props + room * @sizeOf(Prop);
        const payload = @max(@sizeOf(heap_mod.Object) - 16, table);
        const at = try vm.heap.alloc(.object, payload);
        const o = vm.heap.objMut(at);
        o.class = .plain;
        o.proto = proto;
        o.props = at + heap_mod.inline_props;
        assert(vm.heap.capacity(at) >= room);
        return Value.object(at);
    }

    /// A new array of `n` elements, each undefined.
    pub fn newArray(vm: *Vm, n: u32) Error!Value {
        // The same bound as `reserve`, so `cap * 8` fits in 32 bits.
        if (n > max_elements) return vm.throwError(vm.realm.range_error, "invalid array length");
        const cap = @max(n, 4);
        const elems = try vm.heap.valueBuffer(cap);
        @memset(vm.heap.rawMut(Value, elems)[0..cap], .undefined);
        const a = try vm.newObject(vm.realm.array, .array);
        const o = vm.objMut(a);
        o.a = elems;
        o.b = n;
        o.c = cap;
        return a;
    }

    pub fn elements(vm: *Vm, array: Value) []const Value {
        const o = vm.obj(array);
        assert(o.class == .array);
        return vm.heap.raw(Value, o.a)[0..o.buffered()];
    }

    /// The elements of `array`, for a write. Marks their realm pages for the next recycle.
    pub fn elementsMut(vm: *Vm, array: Value) []Value {
        const o = vm.obj(array);
        assert(o.class == .array);
        return vm.heap.rawMut(Value, o.a)[0..o.buffered()];
    }

    /// Makes room for array `a` to hold `n` elements. Allocates before it changes `a`.
    pub fn reserve(vm: *Vm, a: Value, n: u32) Error!void {
        const o = vm.obj(a);
        if (n <= o.c) return;
        if (n > max_elements) return vm.throwError(vm.realm.range_error, "invalid array length");
        // Doubling stops at the bound, where `cap * 8` is 2 GiB and still fits in 32 bits.
        const cap = @min(@max(n, o.c * 2), max_elements);
        assert(cap >= n);
        const elems = try vm.heap.valueBuffer(cap);
        const fresh = vm.objMut(a);
        const old = vm.elements(a);
        const into = vm.heap.rawMut(Value, elems);
        @memcpy(into[0..old.len], old);
        @memset(into[old.len..cap], .hole);
        fresh.a = elems;
        fresh.c = cap;
    }

    pub fn arrayPush(vm: *Vm, a: Value, v: Value) callconv(heap_mod.hot) Error!void {
        const n = vm.obj(a).b;
        if (n >= vm.obj(a).c) try vm.reserve(a, n + 1);
        const o = vm.objMut(a);
        vm.heap.rawMut(Value, o.a)[n] = v;
        o.b = n + 1;
    }

    /// Grows array `a` to length `n` with holes, as an assignment past its end or to its
    /// `length` does.
    pub fn setLength(vm: *Vm, a: Value, n: u32) void {
        const o = vm.objMut(a);
        assert(n > o.b);
        const elems = vm.heap.rawMut(Value, o.a);
        @memset(elems[o.buffered()..@min(n, o.c)], .hole);
        o.bits |= heap_mod.holey;
        o.b = n;
    }

    /// A text for the current call stack, one `    at name (<cell>:line:col)` line per frame,
    /// cut to `Error.stackTraceLimit` lines. With
    /// `native`, the native running now and the natives in `via` come first. With `after`, the
    /// text starts below the innermost frame of that closure, as `Error.captureStackTrace`'s
    /// filter does, and from the top when no frame runs it.
    pub fn stackTrace(vm: *Vm, options: TraceOptions) Error!u32 {
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const limit = vm.traceLimit();
        if (limit == 0) return vm.key("");
        if (options.native and vm.in_native) writeNative(&w, vm.obj(vm.current_native).a) catch {};
        if (options.native) writeVia(&w, vm.via) catch {};
        var i = vm.fp;
        if (options.after != 0) {
            var at = vm.fp;
            while (at > 0) : (at -= 1) if (vm.frames[at - 1].closure == options.after) break;
            if (at > 0) {
                i = at - 1;
                writeVia(&w, vm.frames[i].via) catch {};
            }
        }
        while (i > 0) {
            i -= 1;
            vm.writeFrameLine(&w, i) catch break;
        }
        const text = w.buffered();
        return vm.heap.utf8(text[0..lineCut(text, limit)]);
    }

    /// The name and text of the source `code` came from: one of `sources`, or for code
    /// compiled at run time, `<input>` and the text its bytes cell holds.
    pub fn codeSource(vm: *Vm, code: *const heap_mod.Code) Source {
        if (code.text == 0) return vm.sources[code.source % vm.sources.len];
        const bytes = vm.heap.raw(u8, code.text);
        assert(bytes.len >= vm.heap.header(code.text).len);
        return .{ .name = "<input>", .text = bytes[0..vm.heap.header(code.text).len] };
    }

    /// Writes frame `i`'s stack line and the natives it called through.
    fn writeFrameLine(vm: *Vm, w: *std.Io.Writer, i: u32) std.Io.Writer.Error!void {
        var f = vm.frames[i];
        if (f.code == 0) return;
        // The innermost frame's pc is still at the instruction that runs, and a caller's
        // is past its call.
        if (i + 1 == vm.fp) f.pc += 1;
        const code = vm.heap.code(f.code);
        const src = vm.codeSource(code);
        if (src.name.len == 0) {
            // A builtin written in JavaScript appears as a native function,
            // and its helpers stay hidden.
            if (code.flags & 8 == 0) return;
            try w.writeAll("    at ");
            vm.heap.writeUtf8(code.name, w) catch return error.WriteFailed;
            try w.writeAll(" (native)\n");
        } else vm.writeFrame(w, f, src) catch return error.WriteFailed;
        try writeVia(w, f.via);
    }

    /// The line count `Error.stackTraceLimit` allows: its number, floored, from 0 to 64. An
    /// object reads as NaN rather than calling its `valueOf`. So do a symbol and a bigint, since
    /// `toNumber` would throw an error whose own trace reads this limit again.
    fn traceLimit(vm: *Vm) u32 {
        if (vm.realm.error_state == 0) return 64;
        const v = vm.heap.obj(vm.realm.error_state).value;
        const converts = !v.isObject() and !v.isSymbol() and !v.isBigInt();
        const d = if (converts) toNumber(vm, v) catch unreachable else std.math.nan(f64);
        if (std.math.isNan(d) or d < 0) return 0;
        const n: u32 = if (d >= 64) 64 else @intFromFloat(d);
        assert(n <= 64);
        return n;
    }

    /// The time in milliseconds that `Date` reads. A deterministic cell reads its host's
    /// reader, which records or replays each reading, and keeps the latest in `now_ms`.
    pub fn now(vm: *Vm) f64 {
        if (vm.journal) |*s| {
            if (s.wall) |f| {
                const t = s.read(f);
                if (!vm.deterministic) return t;
                // The clock never runs backwards, even when the host's clock does.
                if (t > vm.now_ms) vm.now_ms = t;
                assert(vm.now_ms >= t);
                return vm.now_ms;
            }
        }
        const t = if (vm.clock) |c| c() else vm.now_ms;
        assert(!std.math.isNan(t));
        return t;
    }

    /// Pushes native `id` onto the pending `via` chain, as the innermost one.
    pub fn pushVia(vm: *Vm, id: u32) void {
        assert(id < 0xffff);
        vm.via = (vm.via << 16) | (id + 1);
    }

    fn writeFrame(vm: *Vm, w: *std.Io.Writer, f: Frame, src: Source) std.Io.Writer.Error!void {
        const code = vm.heap.code(f.code);
        try w.writeAll("    at ");
        // The engine names a frame by its function's `name` property, which a
        // method with a computed key holds as its own.
        var name = code.name;
        for (props(vm, f.closure)) |p| {
            if (p.flags & (prop_private | prop_accessor) != 0 or !vm.heap.strIs(p.key, "name")) continue;
            name = if (p.value.isString()) p.value.payload() else vm.realm.str_empty;
        }
        if (vm.heap.strLen(name) == 0) try w.writeAll("<anonymous>") else {
            try vm.heap.writeUtf8(name, w);
        }
        const at = vm.sourceAt(f);
        // The engine opens a class's field initializer at line 0, column 0. A
        // throw before its first location reports that, and one in an initializer with no
        // locations reports column 1, as the lookup's failure path does.
        if (at == no_pos) {
            const col: u32 = @intFromBool(vm.heap.header(code.lines).len == 0);
            return w.print(" ({s}:0:{d})\n", .{ src.name, col });
        }
        const pos = position(src.text, at);
        try w.print(" ({s}:{d}:{d})\n", .{ src.name, pos.line, pos.col });
    }

    /// The source offset of frame `f`'s current instruction, from its line table.
    fn sourceAt(vm: *Vm, f: Frame) u32 {
        const code = vm.heap.code(f.code);
        const table = vm.heap.raw(u32, code.lines)[0 .. vm.heap.header(code.lines).len / 4];
        // Before its first location a function reports where it starts, and a function with
        // no locations reports column 1 of that line.
        if (table.len == 0) {
            if (code.pos == no_pos) return no_pos;
            const src = vm.codeSource(code).text;
            const nl = std.mem.lastIndexOfScalar(u8, src[0..@min(code.pos, src.len)], '\n');
            return if (nl) |n| @intCast(n + 1) else 0;
        }
        var at: u32 = code.pos;
        var i: u32 = 0;
        // The pc points past the instruction, so the entry at or before pc - 1 covers it.
        while (i + 1 < table.len and table[i] < f.pc) : (i += 2) at = table[i + 1];
        return at;
    }

    pub fn position(src: []const u8, at: u32) struct { line: u32, col: u32 } {
        var line: u32 = 1;
        var col: u32 = 1;
        for (src[0..@min(at, src.len)]) |ch| {
            if (ch == '\n') {
                line += 1;
                col = 1;
            } else col += 1;
        }
        return .{ .line = line, .col = col };
    }
};

/// A `Code.pos` for a function without a source position, such as a class's field
/// initializer: the frame reports line 0, column 0 until its first location.
pub const no_pos: u32 = std.math.maxInt(u32);

/// Property flags: hidden from enumeration, read-only, an accessor whose value is an
/// `accessor` object, or a private name (`#x`) that only private operations reach.
pub const prop_hidden: u32 = 1;
pub const prop_readonly: u32 = 2;
pub const prop_accessor: u32 = 4;
pub const prop_private: u32 = 8;
pub const prop_nonconfig: u32 = 16;
/// A mapped arguments index holds the parameter's binding cell until it disconnects.
pub const prop_mapped: u32 = 32;

pub fn dataValue(vm: *Vm, p: Prop) Value {
    return if (p.flags & prop_mapped != 0) vm.obj(p.value).value else p.value;
}

/// The props raw cell of object `at`, its used part.
pub fn props(vm: *Vm, at: u32) []const Prop {
    const o = vm.heap.obj(at);
    if (o.props == 0) return &.{};
    assert(o.count <= vm.heap.capacity(at));
    // A props cell and an inline table both hold their entries 16 bytes past `props`.
    const base: [*]const Prop = @ptrCast(@alignCast(&vm.heap.bytes[o.props + 16]));
    return base[0..o.count];
}

/// The props of object `at`, for a write. Marks the table's realm pages for the next recycle.
pub fn propsMut(vm: *Vm, at: u32) []Prop {
    const o = vm.heap.obj(at);
    if (o.props == 0) return &.{};
    vm.heap.mark(o.props, 16 + vm.heap.capacity(at) * @sizeOf(Prop));
    return @constCast(props(vm, at));
}

const own_cache_size = 256;
pub const site_count = 256;

const MatchSpans = struct {
    epoch: u32 = 0,
    program: u32 = 0,
    subject: u32 = 0,
    spans: u32 = 0,
    used: u32 = 0,
    groups: u64 = 0,
    units: u64 = 0,
    steps: u64 = 0,
};

/// A method site's last lookup: the object its prototype walk started at, the object that held
/// the key, the key's index there, and the key cell. A collection moves offsets, so an entry
/// counts only in the collection epoch it was made in. A snapshot does not keep it.
pub const Site = struct {
    code: u32 = 0,
    pc: u32 = 0,
    start: u32 = 0,
    holder: u32 = 0,
    index: u32 = 0,
    key: u32 = 0,
    epoch: u32 = 0,
};

/// Separate layouts with different field counts. A hit still checks the key and flags.
pub inline fn ownSlot(k: u32, count: u32) u32 {
    return ((k +% count) *% 0x9E3779B1) >> 24;
}

/// The index of own property `k` of object `at`, not counting private names. Keys are unique
/// within an object, so a guessed index whose prop has key `k` is the only match.
pub fn findOwn(vm: *Vm, at: u32, k: u32) ?u32 {
    assert(at != 0);
    assert(k != 0);
    const all = props(vm, at);
    const slot = &vm.own_cache[ownSlot(k, @intCast(all.len))];
    if (slot.* < all.len) {
        const p = all[slot.*];
        if (p.flags & prop_private == 0 and vm.heap.strEql(p.key, k)) return slot.*;
    }
    // Global names survive a realm reset, but their string offsets and the number of
    // properties need not. Retain only index guesses in a single-threaded Wasm instance.
    // Each read checks the current key, including after deletion, thaw or a collision.
    const Hint = struct {
        var indices: [own_cache_size]u32 = @splat(0);
    };
    const hint = if (@import("builtin").cpu.arch.isWasm() and @import("builtin").single_threaded and
        @import("builtin").mode == .fast and at == vm.realm.global and !vm.heap.strWide(k))
    blk: {
        const key = vm.heap.narrow(k);
        if (key.len == 0) break :blk null;
        const n: u32 = @intCast(key.len);
        const h = n *% 65537 +% @as(u32, key[0]) * 257 +% key[n - 1];
        break :blk &Hint.indices[(h *% 0x9E3779B1) >> 24];
    } else null;
    if (hint) |guess| if (guess.* < all.len) {
        const p = all[guess.*];
        if (p.flags & prop_private == 0 and vm.heap.strEql(p.key, k)) {
            slot.* = guess.*;
            return guess.*;
        }
    };
    var scan = all;
    if (all.len >= 64 and vm.heap.obj(at).class == .plain) {
        if (arrayIndex(vm, k)) |index| {
            const start = indexStart(vm, at, all);
            if (index < all.len - start) {
                const i = start + index;
                if (all[i].flags & prop_private == 0) return i;
            }
            scan = all[0..start];
        }
    }
    for (scan, 0..) |p, i| {
        if (p.flags & prop_private != 0) continue;
        if (vm.heap.strEql(p.key, k)) {
            slot.* = @intCast(i);
            if (hint) |guess| guess.* = @intCast(i);
            return @intCast(i);
        }
    }
    return null;
}

/// A table grows by appending. In its suffix of 0, 1, ... each index names its slot.
/// A deletion shifts entries, and a collection can reuse the owner's offset.
fn indexStart(vm: *Vm, at: u32, all: []const Prop) u32 {
    const run = &vm.indices;
    if (run.owner != at or run.epoch != vm.collections) {
        run.* = .{ .owner = at, .epoch = vm.collections };
    }
    assert(run.first <= run.end);
    assert(run.end <= all.len);
    while (run.end < all.len) : (run.end += 1) {
        const key = all[run.end].key;
        if (arrayIndex(vm, key) != run.end - run.first) run.first = run.end + 1;
    }
    return run.first;
}

/// The index of private name `k` (with its `#`) on object `at`.
pub fn findPrivate(vm: *Vm, at: u32, k: u32) ?u32 {
    for (props(vm, at), 0..) |p, i| {
        if (p.flags & prop_private == 0) continue;
        if (vm.heap.strEql(p.key, k)) return @intCast(i);
    }
    return null;
}

/// Defines own accessor `k` of `target`, keeping the other half of an accessor already there.
pub fn defineAccessor(vm: *Vm, target: Value, k: u32, getter: ?Value, setter: ?Value, flags: u32) Error!void {
    assert(target.isObject());
    if (getter == null) assert(setter != null);
    var get: Value = getter orelse .undefined;
    var set: u32 = if (setter) |s| (if (s == .undefined) 0 else s.payload()) else 0;
    // A private accessor's other half is a private property, which `findOwn` skips.
    const is_private = flags & prop_private != 0;
    const existing = if (is_private) findPrivate(vm, target.payload(), k) else findOwn(vm, target.payload(), k);
    if (existing) |i| {
        const p = props(vm, target.payload())[i];
        if (p.flags & prop_accessor != 0) {
            const old = vm.obj(p.value);
            if (getter == null) get = old.value;
            if (setter == null) set = old.a;
        }
    }
    const acc = try vm.newObject(0, .accessor);
    vm.objMut(acc).value = get;
    vm.objMut(acc).a = set;
    if (is_private and existing != null) {
        const p = &propsMut(vm, target.payload())[existing.?];
        p.value = acc;
        p.flags = flags | prop_accessor;
    } else try setOwn(vm, target, k, acc, flags | prop_accessor);
    vm.objMut(target).bits |= heap_mod.has_accessor;
}

/// The accessor or proxy that handles a write. An inherited typed array returns undefined
/// for an absent numeric key: the write succeeds without a property on the receiver.
pub fn findSetter(vm: *Vm, base: Value, k: u32) ?Value {
    const first = if (base.isObject()) base.payload() else protoOf(vm, base) orelse return null;
    var at = first;
    var depth: u32 = 0;
    while (at != 0 and depth < 10_000) : (depth += 1) {
        const o = vm.heap.obj(at);
        // A proxy decides the assignment with its `set` trap, which the caller runs.
        if (o.class == .proxy) return Value.object(at);
        if (o.class == .typed) if (typed.numericKey(vm, k)) |x| {
            if (at != first and typed.validIndex(vm, Value.object(at), x) == null)
                return .undefined;
            return null;
        };
        // Array length and buffered elements are own data properties.
        if (o.class == .array) {
            if (vm.heap.strIs(k, "length")) return null;
            if (arrayIndex(vm, k)) |i| {
                if (i < o.buffered() and vm.heap.raw(Value, o.a)[i] != .hole) return null;
            }
        }
        if (o.bits & heap_mod.has_accessor != 0 or at == first) {
            if (findOwn(vm, at, k)) |i| {
                const p = props(vm, at)[i];
                return if (p.flags & prop_accessor != 0) p.value else null;
            }
        }
        at = o.proto;
    }
    assert(depth <= 10_000);
    return null;
}

/// Defines or overwrites own data property `k` of `target`.
pub fn setOwn(vm: *Vm, target: Value, k: u32, v: Value, flags: u32) Error!void {
    const at = target.payload();
    if (findOwn(vm, at, k)) |i| {
        const p = &propsMut(vm, at)[i];
        p.value = v;
        p.flags = flags;
        return;
    }
    const o = vm.heap.obj(at);
    const room = vm.heap.capacity(at);
    if (o.count == room) {
        const cap = @max(4, room * 2);
        const cell = try vm.heap.rawCell(.props, cap * @sizeOf(Prop));
        @memcpy(vm.heap.rawMut(Prop, cell)[0..o.count], props(vm, at));
        const fresh = vm.heap.objMut(at);
        // An inline table's bytes become `value` and `d` again, which a collection reads.
        if (fresh.props == at + heap_mod.inline_props) {
            fresh.value = .undefined;
            fresh.d = 0;
            fresh.pad2 = 0;
        }
        fresh.props = cell;
        fresh.cap = cap;
    }
    const fresh = vm.heap.objMut(at);
    if (at == vm.realm.object and arrayIndex(vm, k) != null) fresh.bits |= heap_mod.indexed;
    fresh.count += 1;
    assert(fresh.count <= vm.heap.capacity(at));
    propsMut(vm, at)[fresh.count - 1] = .{ .key = k, .flags = flags, .value = v };
}

/// Removes own property `k` of object `at`, keeping the order of the rest.
pub fn deleteOwn(vm: *Vm, at: u32, k: u32) void {
    const i = findOwn(vm, at, k) orelse return;
    const o = vm.heap.objMut(at);
    const all = propsMut(vm, at);
    std.mem.copyForwards(Prop, all[i .. all.len - 1], all[i + 1 ..]);
    o.count -= 1;
    if (vm.indices.owner == at) vm.indices.owner = 0;
}

/// The array index a canonical numeric string names, as "7" but not "07" or "-1".
pub fn arrayIndex(vm: *Vm, k: u32) ?u32 {
    if (vm.heap.isSym(k)) return null;
    const n = vm.heap.strLen(k);
    if (n == 0 or n > 10) return null;
    var x: u64 = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const u = vm.heap.unit(k, i);
        if (u < '0' or u > '9') return null;
        if (i == 0 and u == '0' and n > 1) return null;
        x = x * 10 + (u - '0');
    }
    if (x >= std.math.maxInt(u32)) return null;
    return @intCast(x);
}

/// The prototype that a primitive's properties come from.
fn protoOf(vm: *Vm, base: Value) ?u32 {
    if (base.isNumber()) return vm.realm.number;
    return switch (base.tag().?) {
        .string => vm.realm.string,
        .boolean => vm.realm.boolean,
        .symbol => vm.realm.symbol,
        .bigint => vm.realm.bigint,
        .object => vm.obj(base).proto,
        else => null,
    };
}

/// `base[k]` for a string key, through the prototype chain. A native cannot run a getter, so
/// one that reaches an accessor with a getter throws: natives that read arbitrary properties
/// check `has_accessor` first and take their JavaScript path.
pub fn getProp(vm: *Vm, base: Value, k: u32) Error!Value {
    return switch (try lookup(vm, base, k)) {
        .value => |v| v,
        .accessor => |a| {
            const g = vm.obj(a).value;
            if (g == .undefined) return .undefined;
            if (vm.obj(g).class == .native) return callGetter(vm, g, base);
            return vm.throwError(vm.realm.internal_error, "getter called from a native");
        },
        .proxy => vm.throwError(vm.realm.internal_error, "proxy read from a native"),
    };
}

/// Runs native getter `g` on `base` for a native that reads a property, and restores the
/// running native's state after it.
fn callGetter(vm: *Vm, g: Value, base: Value) Error!Value {
    const native = vm.current_native;
    const in_native = vm.in_native;
    const constructing = vm.constructing;
    const via = vm.via;
    defer {
        vm.current_native = native;
        vm.in_native = in_native;
        vm.constructing = constructing;
        vm.via = via;
    }
    vm.constructing = false;
    // The native that reads the property shows below the getter in a stack trace.
    if (in_native) vm.pushVia(vm.obj(native).a);
    const v = try @import("builtins.zig").invokeNative(vm, g, base, &.{});
    assert(vm.redirect == .undefined);
    assert(v != .hole);
    return v;
}

/// What a property lookup found: a value, an accessor object whose getter yields it, or a proxy
/// on the prototype chain, whose `get` trap only JavaScript runs (`builtins.js`, `proxyGet`).
pub const Found = union(enum) { value: Value, accessor: Value, proxy: Value };

/// The property key value of key cell `k`: a symbol or a string.
pub fn keyValue(vm: *Vm, k: u32) Value {
    return if (vm.heap.isSym(k)) Value.symbol(k) else Value.string(k);
}

/// The first proxy on `v`'s prototype chain, `v` itself included, or null.
pub fn chainProxy(vm: *Vm, v: Value) ?Value {
    if (!v.isObject()) return null;
    var at = v.payload();
    var depth: u32 = 0;
    while (at != 0 and depth < 10_000) : (depth += 1) {
        const o = vm.heap.obj(at);
        if (o.class == .proxy) return Value.object(at);
        at = o.proto;
    }
    assert(depth <= 10_000);
    return null;
}

pub fn isProxy(vm: *Vm, v: Value) bool {
    return v.isObject() and vm.obj(v).class == .proxy;
}

/// `base[k]` through the prototype chain, reporting an accessor instead of calling it.
pub fn lookup(vm: *Vm, base: Value, k: u32) Error!Found {
    if (base.isNullish()) {
        var buf: [128]u8 = undefined;
        return vm.throwType("cannot read property '{s}' of {s}", .{ keyText(vm, k, &buf), if (base == .null) "null" else "undefined" });
    }
    if (base.isString()) {
        if (vm.heap.strIs(k, "length")) {
            return .{ .value = Value.number(@floatFromInt(vm.heap.strLen(base.payload()))) };
        }
        if (arrayIndex(vm, k)) |i| return .{ .value = try stringAt(vm, base.payload(), i) };
    }
    var at: u32 = if (base.isObject()) base.payload() else protoOf(vm, base) orelse 0;
    // String.prototype is a String object for "", whose only special own property is `length`,
    // which a string base answered above.
    const skip_special: u32 = if (base.isString()) at else 0;
    var depth: u32 = 0;
    while (at != 0 and depth < 10_000) : (depth += 1) {
        if (vm.heap.obj(at).class == .proxy) return .{ .proxy = Value.object(at) };
        // A prototype's elements, `length`, and function names count as its own properties too.
        if (at != skip_special) if (try ownSpecial(vm, Value.object(at), k)) |v| return .{ .value = v };
        if (findOwn(vm, at, k)) |i| {
            const p = props(vm, at)[i];
            if (p.flags & prop_accessor != 0) return .{ .accessor = p.value };
            return .{ .value = dataValue(vm, p) };
        }
        at = vm.heap.obj(at).proto;
    }
    return .{ .value = .undefined };
}

/// Properties an object holds outside its property table: array elements and length, and a
/// function's name and length.
fn ownSpecial(vm: *Vm, base: Value, k: u32) Error!?Value {
    const o = vm.obj(base);
    switch (o.class) {
        .array => {
            if (arrayIndex(vm, k)) |i| {
                // A hole reads the property table, which holds attributed elements, and then
                // the prototype chain.
                if (i < o.buffered() and vm.heap.raw(Value, o.a)[i] != .hole) return vm.heap.raw(Value, o.a)[i];
                return null;
            }
            if (vm.heap.strIs(k, "length")) return Value.number(@floatFromInt(o.b));
        },
        // A numeric key of a typed array names an element or nothing, never a property.
        .typed => if (typed.numericKey(vm, k)) |x| return try typed.getNumeric(vm, base, x),
        .box => if (o.value.isString()) {
            const s = o.value.payload();
            if (vm.heap.strIs(k, "length")) return Value.number(@floatFromInt(vm.heap.strLen(s)));
            if (arrayIndex(vm, k)) |i| {
                if (i < vm.heap.strLen(s)) return try stringAt(vm, s, i);
            }
        },
        .closure => {
            if (findOwn(vm, base.payload(), k) != null or metaDeleted(vm, base, k)) return null;
            const code = vm.heap.code(o.a);
            if (code.flags & code_sloppy != 0 and code.flags & (code_arrow | code_method | code_generator | code_async) == 0 and
                (vm.heap.strIs(k, "caller") or vm.heap.strIs(k, "arguments")))
            {
                var i = vm.fp;
                while (i > 0) {
                    i -= 1;
                    if (vm.frames[i].closure != base.payload()) continue;
                    if (vm.heap.strIs(k, "arguments")) return vm.frames[i].args;
                    while (i > 0) {
                        i -= 1;
                        const caller = vm.frames[i];
                        const flags = vm.heap.code(caller.code).flags;
                        if (flags & code_eval != 0) continue;
                        if (flags & code_sloppy_this == 0 or flags & (code_global_this | code_async | code_generator) != 0) return .null;
                        return Value.object(caller.closure);
                    }
                }
                return .null;
            }
            if (vm.heap.strIs(k, "name")) return Value.string(code.name);
            if (vm.heap.strIs(k, "length")) return Value.number(@floatFromInt(code.length));
            if (vm.heap.strIs(k, "prototype") and hasPrototype(code.flags)) {
                return try makePrototype(vm, base, code.flags);
            }
        },
        .native => {
            if (findOwn(vm, base.payload(), k) != null or metaDeleted(vm, base, k)) return null;
            const table = @import("builtins.zig").table;
            if (o.a >= table.len) return null;
            const n = table[o.a];
            if (vm.heap.strIs(k, "length")) return Value.number(@floatFromInt(n.len));
            if (!vm.heap.strIs(k, "name")) return null;
            var buf: [64]u8 = undefined;
            return Value.string(try vm.key(nativeName(n.path, &buf)));
        },
        else => {},
    }
    return null;
}

/// The `heap_mod.*_deleted` bit of function `f` for key `k`, or 0 for another key.
pub fn metaBit(vm: *Vm, k: u32) u16 {
    if (vm.heap.strIs(k, "name")) return heap_mod.name_deleted;
    if (vm.heap.strIs(k, "length")) return heap_mod.length_deleted;
    return 0;
}

/// Whether function `f`'s virtual `name` or `length` named `k` was deleted.
pub fn metaDeleted(vm: *Vm, f: Value, k: u32) bool {
    const bit = metaBit(vm, k);
    assert(f.isObject());
    return bit != 0 and vm.obj(f).bits & bit != 0;
}

/// `Function.prototype.toString`: a closure's source text, or the form for a native
/// function and a builtin written in JavaScript.
pub fn functionText(vm: *Vm, f: Value) Error!u32 {
    const o = vm.obj(f);
    assert(isCallable(vm, f));
    var name: []const u8 = "";
    var buf: [128]u8 = undefined;
    if (o.class == .closure) {
        const code = vm.heap.code(o.a);
        const src = vm.codeSource(code);
        if (src.name.len > 0 and code.text_end > code.text_start and code.text_end <= src.text.len) {
            return vm.heap.utf8(src.text[code.text_start..code.text_end]);
        }
        name = keyText(vm, code.name, &buf);
        if (src.name.len == 0) {
            if (findOwn(vm, f.payload(), try vm.key("name"))) |i| {
                const display = props(vm, f.payload())[i].value;
                if (display.isString()) name = keyText(vm, display.payload(), &buf);
            }
        }
    } else if (o.class == .native and o.a < @import("builtins.zig").table.len) {
        name = nativeName(@import("builtins.zig").table[o.a].path, buf[0..64]);
    }
    var out: [192]u8 = undefined;
    const fallback = "function () {\n    [native code]\n}";
    const text = std.fmt.bufPrint(&out, "function {s}() {{\n    [native code]\n}}", .{name}) catch fallback;
    return vm.heap.utf8(text);
}

/// Whether converting object `v` to a primitive runs JavaScript: its `valueOf` or `toString`
/// is a closure or an accessor.
/// The object that boxes primitive `v`, as `Object(v)` returns it.
pub fn box(vm: *Vm, v: Value) Error!Value {
    assert(!v.isObject());
    assert(!v.isNullish());
    const proto = if (v.isNumber()) vm.realm.number else switch (v.tag().?) {
        .string => vm.realm.string,
        .symbol => vm.realm.symbol,
        .bigint => vm.realm.bigint,
        else => vm.realm.boolean,
    };
    const b = try vm.newObject(proto, .box);
    vm.objMut(b).value = v;
    return b;
}

/// Whether converting `v` to a primitive runs JavaScript: a `Symbol.toPrimitive`, `valueOf`,
/// or `toString` that is a JavaScript function, an accessor, or behind a proxy.
pub fn needsJs(vm: *Vm, v: Value) Error!bool {
    if (!try primitiveNeedsJs(vm, v)) {
        if (!v.isObject() or vm.obj(v).class != .err) return false;
        return try errorNeedsJs(vm, v);
    }
    return true;
}

/// Whether ToPrimitive on `v` runs JavaScript: a `Symbol.toPrimitive`, `valueOf`, or
/// `toString` written in JavaScript, an accessor, or a proxy on the way.
fn primitiveNeedsJs(vm: *Vm, v: Value) Error!bool {
    if (!v.isObject()) return false;
    // Any `Symbol.toPrimitive` but a native one goes to JavaScript, which also throws for one
    // that is not callable.
    switch (try lookup(vm, v, vm.realm.sym_to_primitive)) {
        .accessor, .proxy => return true,
        .value => |f| {
            // Without the exotic method a Symbol wrapper uses the hint's ordinary method order.
            if (f.isNullish()) {
                if (vm.obj(v).class == .date) return true;
                if (vm.obj(v).class == .box and vm.obj(v).value.isSymbol()) return true;
            } else if (!f.isObject() or vm.obj(f).class != .native) return true;
        },
    }
    const names = [_][]const u8{ "valueOf", "toString" };
    // With neither method callable, OrdinaryToPrimitive throws, which the run loop does.
    var callable = false;
    for (names) |name| {
        switch (try lookup(vm, v, try vm.key(name))) {
            .accessor, .proxy => return true,
            .value => |f| {
                if (f.isObject() and vm.obj(f).class == .closure) return true;
                if (f.isObject() and vm.obj(f).class == .native and
                    vm.obj(f).a == @import("builtins.zig").nativeId("Function.prototype.toString") and
                    !isCallable(vm, v)) return true;
                if (f.isObject() and vm.obj(f).class == .native and vm.obj(v).class != .box) {
                    const id = vm.obj(f).a;
                    const builtins = @import("builtins.zig");
                    if (id == builtins.nativeId("String.prototype.valueOf") or
                        id == builtins.nativeId("String.prototype.toString")) return true;
                }
                if (try tagNeedsJs(vm, v, f)) return true;
                callable = callable or isCallable(vm, f);
            },
        }
    }
    assert(v.isObject());
    return !callable;
}

/// Whether `f` is `Object.prototype.toString` and reading `v`'s `Symbol.toStringTag` runs
/// JavaScript, a getter written in it or a proxy on the chain.
fn tagNeedsJs(vm: *Vm, v: Value, f: Value) Error!bool {
    assert(v.isObject());
    if (!f.isObject() or vm.obj(f).class != .native) return false;
    if (vm.obj(f).a != @import("builtins.zig").nativeId("Object.prototype.toString")) return false;
    return switch (try lookup(vm, v, vm.realm.sym_to_string_tag)) {
        .value => false,
        .proxy => true,
        .accessor => |a| vm.obj(a).value.isObject() and vm.obj(vm.obj(a).value).class != .native,
    };
}

/// Sets the exception for a `NeedHost` where no run can stop, as when the host calls the
/// synchronous native directly. Only a run between two instructions can wait on the host.
pub fn hostCallError(vm: *Vm) void {
    vm.exception = vm.newError(vm.realm.type_error, "a synchronous host call cannot wait here") catch
        Value.object(vm.realm.oom);
    assert(vm.exception.isObject());
}

/// Sets the exception for a `NeedJs` that no instruction can run again, as when the host calls
/// a native directly: a TypeError, or the realm's out-of-memory error when it does not fit.
pub fn conversionError(vm: *Vm) void {
    assert(vm.need_value.isObject());
    vm.exception = vm.newError(vm.realm.type_error, "cannot convert an object to a primitive here") catch
        Value.object(vm.realm.oom);
    assert(vm.exception.isObject());
}

/// The primitive a pending instruction converted object `v` to, or `NeedJs` with `v` and
/// `hint` recorded, so the run loop converts it and runs the instruction again.
fn convertedOr(vm: *Vm, v: Value, hint: u8) Error!Value {
    var cursor: u32 = 0;
    return convertedNext(vm, v, hint, &cursor);
}

fn convertedNext(vm: *Vm, v: Value, hint: u8, cursor: *u32) Error!Value {
    assert(v.isObject());
    if (vm.realm.converted != 0) {
        const groups = vm.elements(Value.object(vm.realm.converted));
        var i = cursor.*;
        while (i + 4 <= groups.len) : (i += 4) {
            if (groups[i + 2] != v or groups[i].asNumber() != @as(f64, @floatFromInt(vm.fp))) continue;
            cursor.* = i + 4;
            return groups[i + 3];
        }
    }
    vm.need_value = v;
    vm.need_hint = hint;
    return error.NeedJs;
}

/// Whether `Error.prototype.toString` on `v` reads a `name` or `message` that a getter written
/// in JavaScript yields.
pub fn errorNeedsJs(vm: *Vm, v: Value) Error!bool {
    assert(v.isObject());
    const names = [_][]const u8{ "name", "message" };
    for (names) |name| switch (try lookup(vm, v, try vm.key(name))) {
        .accessor => |a| {
            const g = vm.obj(a).value;
            if (g != .undefined and vm.obj(g).class != .native) return true;
        },
        .proxy => return true,
        .value => {},
    };
    return false;
}

/// Whether a closure of code with `flags` constructs: not an arrow, method, or async function.
pub fn isConstructorCode(flags: u16) bool {
    return flags & (code_async | code_arrow | code_method | code_generator) == 0;
}

/// Whether a closure of code with `flags` has a `prototype`: a constructor or a generator.
pub fn hasPrototype(flags: u16) bool {
    return isConstructorCode(flags) or flags & code_generator != 0;
}

/// The `prototype` of an ordinary function, made on first read with its `constructor`. A
/// generator's inherits from the generator prototype and has no `constructor`.
fn makePrototype(vm: *Vm, f: Value, flags: u16) Error!Value {
    const previous = vm.realm.active;
    vm.selectRealm(vm.obj(f).pad2);
    defer vm.selectRealm(previous);
    const is_generator = flags & code_generator != 0;
    const parent = if (flags & code_async_gen != 0) vm.realm.async_generator else if (is_generator)
        vm.realm.generator
    else
        vm.realm.object;
    const proto = try vm.newObject(parent, .plain);
    if (!is_generator) try setOwn(vm, proto, try vm.key("constructor"), f, prop_hidden);
    assert(proto.isObject());
    try setOwn(vm, f, try vm.key("prototype"), proto, prop_hidden | prop_nonconfig);
    assert(vm.obj(f).count > 0);
    return proto;
}

pub fn stringAt(vm: *Vm, s: u32, i: u32) Error!Value {
    if (i >= vm.heap.strLen(s)) return .undefined;
    const u = vm.heap.unit(s, i);
    return Value.string(try vm.heap.utf16(&.{u}));
}

/// Writes key `k` as UTF-8 into `buf` for an error message.
pub fn keyText(vm: *Vm, k: u32, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    vm.heap.writeUtf8(k, &w) catch {};
    return w.buffered();
}

/// `base[k] = v` for a string key.
pub fn setProp(vm: *Vm, base: Value, k: u32, v: Value) Error!void {
    return writeProp(vm, base, k, v, true);
}

/// A sloppy assignment ignores a refused write, but still propagates conversion errors.
pub fn writeProp(vm: *Vm, base: Value, k: u32, v: Value, strict: bool) Error!void {
    if (!base.isObject()) {
        if (!strict and !base.isNullish()) return;
        return primitiveSetError(vm, base, k);
    }
    const o = vm.obj(base);
    if (o.class == .typed) if (typed.numericKey(vm, k)) |x| return typed.setNumeric(vm, base, x, v);
    if (o.class == .array) {
        // An attributed element lives in the property table, which the code below writes.
        const attributed = o.bits & heap_mod.indexed != 0 and findOwn(vm, base.payload(), k) != null;
        if (arrayIndex(vm, k)) |i| if (!attributed) {
            if (o.lock & heap_mod.lock_frozen != 0) {
                if (!strict) return;
                var buf: [128]u8 = undefined;
                return vm.throwType("'{s}' is read-only", .{keyText(vm, k, &buf)});
            }
            const present = i < o.buffered() and vm.heap.raw(Value, o.a)[i] != .hole;
            if (!present and o.lock & heap_mod.lock_closed != 0) {
                if (!strict) return;
                return vm.throwType("object is not extensible", .{});
            }
            if (!present and inheritedReadonly(vm, o.proto, k)) {
                if (!strict) return;
                var buf: [128]u8 = undefined;
                return vm.throwType("'{s}' is read-only", .{keyText(vm, k, &buf)});
            }
            if (i >= o.b and o.bits & heap_mod.length_readonly != 0) {
                if (!strict) return;
                return vm.throwType("'length' is read-only", .{});
            }
            return setIndex(vm, base, i, v);
        };
        if (vm.heap.strIs(k, "length")) {
            if (o.lock & heap_mod.lock_frozen != 0 or o.bits & heap_mod.length_readonly != 0) {
                if (!strict) return;
                return vm.throwType("'length' is read-only", .{});
            }
            return setArrayLength(vm, base, try arrayLength(vm, v), strict);
        }
    }
    // A boxed string's `length` and indices are read-only (ECMA-262 10.4.3, String exotic).
    if (o.class == .box and o.value.isString()) {
        const n = vm.heap.strLen(o.value.payload());
        const index = arrayIndex(vm, k);
        if (vm.heap.strIs(k, "length") or (index != null and index.? < n)) {
            if (!strict) return;
            var buf: [128]u8 = undefined;
            return vm.throwType("'{s}' is read-only", .{keyText(vm, k, &buf)});
        }
    }
    // A function's own `name` and `length` are read-only until redefined or deleted.
    const is_fn = o.class == .closure or o.class == .native;
    if (is_fn and metaBit(vm, k) != 0 and !metaDeleted(vm, base, k) and findOwn(vm, base.payload(), k) == null) {
        if (!strict) return;
        var buf: [128]u8 = undefined;
        return vm.throwType("'{s}' is read-only", .{keyText(vm, k, &buf)});
    }
    if (findOwn(vm, base.payload(), k)) |i| {
        const p = &propsMut(vm, base.payload())[i];
        if (p.flags & prop_readonly != 0) {
            if (!strict) return;
            var buf: [128]u8 = undefined;
            return vm.throwType("'{s}' is read-only", .{keyText(vm, k, &buf)});
        }
        // The interpreter calls setters itself (`ops.zig`). A native never reaches one.
        if (p.flags & prop_accessor != 0) {
            return vm.throwError(vm.realm.internal_error, "setter called from a native");
        }
        if (p.flags & prop_mapped != 0) vm.objMut(p.value).value = v else p.value = v;
        return;
    }
    // A lazy own prototype shadows GeneratorFunction.prototype's read-only property.
    if (o.class == .closure and vm.heap.strIs(k, "prototype") and hasPrototype(vm.heap.code(o.a).flags)) {
        return setOwn(vm, base, k, v, prop_hidden | prop_nonconfig);
    }
    if (inheritedReadonly(vm, o.proto, k)) {
        if (!strict) return;
        var buf: [128]u8 = undefined;
        return vm.throwType("'{s}' is read-only", .{keyText(vm, k, &buf)});
    }
    if (vm.obj(base).lock & heap_mod.lock_closed != 0) {
        if (!strict) return;
        return vm.throwType("object is not extensible", .{});
    }
    try setOwn(vm, base, k, v, 0);
}

/// Whether the first property `k` on the chain from object `start` is a read-only data
/// property, which an assignment may not shadow with an own one. A proxy decides for itself.
fn inheritedReadonly(vm: *Vm, start: u32, k: u32) bool {
    var at = start;
    var depth: u32 = 0;
    while (at != 0 and depth < 10_000) : (depth += 1) {
        const o = vm.heap.obj(at);
        if (o.class == .proxy) return false;
        if (o.class == .array) if (arrayIndex(vm, k)) |i| {
            if (i < o.buffered() and vm.heap.raw(Value, o.a)[i] != .hole) return o.lock & heap_mod.lock_frozen != 0;
        };
        if (findOwn(vm, at, k)) |i| return props(vm, at)[i].flags & prop_readonly != 0;
        if ((o.class == .closure or o.class == .native) and metaBit(vm, k) != 0 and
            !metaDeleted(vm, Value.object(at), k)) return true;
        at = o.proto;
    }
    assert(depth <= 10_000);
    return false;
}

/// Writes element `i` of array `a`, growing it with holes past its end. The caller checked
/// that no attributed element in the property table holds index `i`.
pub fn setIndex(vm: *Vm, a: Value, i: u32, v: Value) Error!void {
    assert(v != .hole);
    const o = vm.objMut(a);
    assert(i < std.math.maxInt(u32));
    // A distant write costs one property, never a buffer proportional to the gap. Publish
    // the new length only after the property fits, since a collection retries the write.
    if (i >= o.c) {
        if (i >= o.c * 2 or i >= max_elements or sparseBuffer(vm, a)) {
            const key = try numberString(vm, @floatFromInt(i));
            try setOwn(vm, a, key, v, 0);
            o.bits |= heap_mod.indexed;
            if (i >= o.b) vm.setLength(a, i + 1);
            return;
        }
        try vm.reserve(a, i + 1);
    }
    if (i < o.b) {
        const elems = vm.elementsMut(a);
        const filled_last = elems[i] == .hole and i == o.b - 1;
        elems[i] = v;
        // A loop that fills `new Array(n)` ends at its last slot, so one scan there returns the
        // array to the dense fast paths. A slot turns from hole to value once per hole, which
        // bounds the scans.
        if (filled_last) settleHoles(vm, a);
        return;
    }
    // An append leaves no gap to clear and preserves the existing hole flag.
    if (i > o.b) vm.setLength(a, i);
    vm.heap.rawMut(Value, o.a)[i] = v;
    o.b = i + 1;
    assert(o.b <= o.c);
}

/// A write at each power of two would double the buffer on every write. Grow only
/// when at least a quarter of the old capacity holds values.
fn sparseBuffer(vm: *Vm, a: Value) bool {
    const o = vm.obj(a);
    assert(o.c >= 4);
    if (o.bits & heap_mod.holey == 0) return o.b < o.c / 4;
    const slots = vm.elements(a);
    return slots.len - std.mem.countScalar(Value, slots, .hole) < o.c / 4;
}

/// Clears array `a`'s `holey` bit when no slot below its length holds a hole any more.
pub fn settleHoles(vm: *Vm, a: Value) void {
    const o = vm.objMut(a);
    assert(o.class == .array);
    if (o.bits & heap_mod.holey == 0 or o.b > o.c) return;
    const elems = vm.elements(a);
    if (std.mem.indexOfScalar(Value, elems, .hole) == null) o.bits &= ~heap_mod.holey;
    if (o.bits & heap_mod.holey != 0) assert(o.b > 0);
}

/// ArraySetLength converts objects twice before it reads the current length descriptor.
pub fn arrayLength(vm: *Vm, v: Value) Error!u32 {
    const n = try toNumber(vm, if (v.isObject()) try convertedOr(vm, v, 2) else v);
    if (n < 0 or n != @trunc(n) or n > 4294967295) {
        return vm.throwError(vm.realm.range_error, "invalid array length");
    }
    return @intFromFloat(n);
}

/// ArraySetLength (ECMA-262 10.4.2.4) for a valid length `n`: growing adds holes, and
/// shrinking deletes elements from the end until one refuses, which keeps the length above it
/// and throws.
pub fn setArrayLength(vm: *Vm, a: Value, n: u32, strict: bool) Error!void {
    const o = vm.obj(a);
    assert(o.class == .array);
    if (o.lock & heap_mod.lock_frozen != 0 or o.bits & heap_mod.length_readonly != 0) {
        return vm.throwType("'length' is read-only", .{});
    }
    if (n == o.b) return;
    if (n > o.b) return vm.setLength(a, n);
    const keep = lastFixedElement(vm, a, n);
    try deleteIndexedFrom(vm, a, keep);
    vm.objMut(a).b = keep;
    assert(vm.obj(a).b >= n);
    if (keep > n and strict) return vm.throwType("could not delete property", .{});
}

/// The length array `a` keeps when it shrinks toward `n`: one past its last element at or above
/// `n` that is not configurable, or `n`.
fn lastFixedElement(vm: *Vm, a: Value, n: u32) u32 {
    const o = vm.obj(a);
    var keep = n;
    if (o.lock & heap_mod.lock_sealed != 0) {
        const elems = vm.elements(a);
        var i: u32 = o.buffered();
        while (i > n) : (i -= 1) if (elems[i - 1] != .hole) {
            keep = i;
            break;
        };
    }
    if (o.bits & heap_mod.indexed == 0) return keep;
    for (props(vm, a.payload())) |p| {
        const i = arrayIndex(vm, p.key) orelse continue;
        if (i >= keep and p.flags & prop_nonconfig != 0) keep = i + 1;
    }
    assert(keep <= o.b);
    return keep;
}

/// Deletes the attributed elements of array `a` at index `from` and above.
fn deleteIndexedFrom(vm: *Vm, a: Value, from: u32) Error!void {
    if (vm.obj(a).bits & heap_mod.indexed == 0) return;
    var j: u32 = @intCast(props(vm, a.payload()).len);
    while (j > 0) {
        j -= 1;
        const p = props(vm, a.payload())[j];
        const i = arrayIndex(vm, p.key) orelse continue;
        if (i >= from) deleteOwn(vm, a.payload(), p.key);
    }
    assert(j == 0);
}

/// An append can invoke an inherited setter even on a dense array. Object.prototype keeps
/// the indexed flag after deletion, which only sends subsequent writes to ordinary lookup.
pub fn plainAppend(vm: *Vm) callconv(heap_mod.hot) bool {
    const a = vm.heap.obj(vm.realm.array);
    const o = vm.heap.obj(vm.realm.object);
    return a.proto == vm.realm.object and o.proto == 0 and a.b == 0 and
        (a.bits | o.bits) & heap_mod.indexed == 0;
}

/// Whether `v` is an array whose elements all sit in its element buffer as writable,
/// enumerable, configurable data, with a writable length: the arrays natives read directly.
pub fn denseArray(vm: *Vm, v: Value) bool {
    if (!v.isObject()) return false;
    const o = vm.obj(v);
    return o.class == .array and o.bits & heap_mod.not_dense == 0;
}

/// Element `i` of array `a`, below its length: the slot, or for a hole the property table's
/// attributed element or the prototype chain's value.
pub fn readElement(vm: *Vm, a: Value, i: u32) Error!Value {
    const o = vm.obj(a);
    assert(o.class == .array);
    assert(i < o.b);
    const v = if (i < o.c) vm.heap.raw(Value, o.a)[i] else Value.hole;
    if (v != .hole) return v;
    return getProp(vm, a, try numberString(vm, @floatFromInt(i)));
}

/// `base[key]` for any key value.
pub fn getElem(vm: *Vm, base: Value, k: Value) Error!Value {
    if (k.isNumber() and base.isObject() and vm.obj(base).class == .array) {
        const x = k.asNumber();
        const o = vm.obj(base);
        if (x >= 0 and x == @trunc(x) and x < @as(f64, @floatFromInt(o.buffered()))) {
            const v = vm.heap.raw(Value, o.a)[@intFromFloat(x)];
            if (v != .hole) return v;
        }
    }
    if (k.isNumber() and base.isString()) {
        const x = k.asNumber();
        if (x >= 0 and x == @trunc(x) and x < 4294967295) return stringAt(vm, base.payload(), @intFromFloat(x));
    }
    // A number names an element of a typed array as its canonical string does.
    if (k.isNumber() and typed.isTyped(vm, base)) return typed.getNumeric(vm, base, k.asNumber() + 0.0);
    return getProp(vm, base, try toKey(vm, k));
}

pub fn setElem(vm: *Vm, base: Value, k: Value, v: Value) Error!void {
    if (k.isNumber() and base.isObject() and vm.obj(base).class == .array and vm.obj(base).lock == 0) {
        const x = k.asNumber();
        const o = vm.obj(base);
        // Only a present element can skip the inherited property checks.
        if (x >= 0 and x == @trunc(x) and x < @as(f64, @floatFromInt(o.buffered()))) {
            const i: u32 = @intFromFloat(x);
            if (vm.heap.raw(Value, o.a)[i] != .hole) return setIndex(vm, base, i, v);
        }
    }
    if (k.isNumber() and typed.isTyped(vm, base)) {
        // Adding zero turns -0 into the 0 that its key string names.
        return typed.setNumeric(vm, base, k.asNumber() + 0.0, v);
    }
    return writeProp(vm, base, try toKey(vm, k), v, vm.heap.code(vm.frame().code).flags & code_sloppy == 0);
}

/// ToPropertyKey preserves symbols, including those returned by a conversion hook.
pub fn toKey(vm: *Vm, k: Value) Error!u32 {
    if (!k.isObject()) return if (k.isSymbol()) k.payload() else toStr(vm, k);
    if (!try primitiveNeedsJs(vm, k)) {
        const o = vm.obj(k);
        if (o.class == .box and o.value.isSymbol()) return o.value.payload();
        return objectString(vm, k);
    }
    const key = try convertedOr(vm, k, 1);
    return if (key.isSymbol()) key.payload() else toStr(vm, key);
}

pub fn typeName(vm: *Vm, v: Value) []const u8 {
    _ = vm;
    if (v.isNumber()) return "number";
    return switch (v.tag().?) {
        .undefined => "undefined",
        .null => "null",
        .boolean => "boolean",
        .string => "string",
        else => "object",
    };
}

/// Whether `v` is a function: a closure, a native, or a proxy whose target was one when it was
/// made, which keeps its `c` set.
pub fn isCallable(vm: *Vm, v: Value) bool {
    if (!v.isObject()) return false;
    const o = vm.obj(v);
    return o.class == .closure or o.class == .native or (o.class == .proxy and o.c != 0);
}

// Annex B.3.6 applies only to the host exotic, never to a proxy around it.
fn isHtmlDda(vm: *Vm, v: Value) bool {
    return v.isObject() and vm.obj(v).class == .native and
        vm.obj(v).a == @import("builtins.zig").nativeId("%IsHTMLDDA");
}

pub fn typeOf(vm: *Vm, v: Value) []const u8 {
    if (v.isNumber()) return "number";
    if (isHtmlDda(vm, v)) return "undefined";
    return switch (v.tag().?) {
        .undefined, .hole => "undefined",
        .null => "object",
        .boolean => "boolean",
        .string => "string",
        .symbol => "symbol",
        .bigint => "bigint",
        .object => if (isCallable(vm, v)) "function" else "object",
    };
}

pub fn toBool(vm: *Vm, v: Value) bool {
    if (v.isNumber()) {
        const x = v.asNumber();
        return !(x == 0 or std.math.isNan(x));
    }
    return switch (v.tag().?) {
        .undefined, .null, .hole => false,
        .boolean => v == .true,
        .string => vm.heap.strLen(v.payload()) > 0,
        .bigint => !bigint.isZero(vm, v),
        .object => !isHtmlDda(vm, v),
        .symbol => true,
    };
}

pub fn toNumber(vm: *Vm, value: Value) Error!f64 {
    // An object whose conversion runs JavaScript converts through the run loop (`NeedJs`).
    const prim = if (try primitiveNeedsJs(vm, value)) try convertedOr(vm, value, 0) else value;
    // A boxed primitive converts as its primitive does.
    const v = if (prim.isObject() and vm.obj(prim).class == .box) vm.obj(prim).value else prim;
    if (v.isObject()) assert(vm.obj(v).class != .box);
    if (v.isNumber()) return v.asNumber();
    return switch (v.tag().?) {
        .undefined, .hole => std.math.nan(f64),
        .null => 0,
        .boolean => if (v == .true) 1 else 0,
        .string => number.fromString(input(vm, v.payload())),
        .symbol => vm.throwType("cannot convert symbol to number", .{}),
        .bigint => vm.throwType("cannot convert BigInt to number", .{}),
        .object => blk: {
            const o = vm.obj(v);
            if (o.class == .date) break :blk o.value.asNumber();
            const s = try toStr(vm, v);
            break :blk number.fromString(input(vm, s));
        },
    };
}

pub fn input(vm: *Vm, s: u32) number.Input {
    if (vm.heap.strWide(s)) return .{ .wide = vm.heap.wideUnits(s) };
    return .{ .narrow = vm.heap.narrow(s) };
}

pub fn numberString(vm: *Vm, x: f64) Error!u32 {
    var buf: [40]u8 = undefined;
    return vm.heap.latin1(number.toString(x, &buf));
}

/// ToString on a single operand.
pub fn toStr(vm: *Vm, value: Value) Error!u32 {
    var cursor: u32 = 0;
    return toStrNext(vm, value, &cursor);
}

/// Convert an argument list in order. Two positions may call the same object's method twice.
pub fn toStrNext(vm: *Vm, value: Value, cursor: *u32) Error!u32 {
    if (value.isString()) return value.payload();
    // An object whose conversion runs JavaScript converts through the run loop (`NeedJs`).
    const v = if (try primitiveNeedsJs(vm, value)) try convertedNext(vm, value, 1, cursor) else value;
    if (v.isNumber()) return numberString(vm, v.asNumber());
    return switch (v.tag().?) {
        .undefined, .hole => vm.key("undefined"),
        .null => vm.key("null"),
        .boolean => vm.key(if (v == .true) "true" else "false"),
        .string => v.payload(),
        .symbol => vm.throwType("cannot convert symbol to string", .{}),
        .bigint => bigint.toString(vm, v, 10),
        .object => objectString(vm, v),
    };
}

fn objectString(vm: *Vm, v: Value) Error!u32 {
    const o = vm.obj(v);
    switch (o.class) {
        .array => return joinArray(vm, v, try vm.key(",")),
        .typed => return typed.joinText(vm, v, try vm.key(",")),
        .err => return errorStringVia(vm, v),
        .closure, .native => return functionText(vm, v),
        else => {},
    }
    if (o.class == .date) {
        var buf: [64]u8 = undefined;
        return vm.heap.latin1(@import("date.zig").toString(o.value.asNumber(), &buf));
    }
    if (o.class == .regexp or v.payload() == vm.realm.regexp) {
        const source = try toStr(vm, try getProp(vm, v, try vm.key("source")));
        const flags = try toStr(vm, try getProp(vm, v, try vm.key("flags")));
        const slash = try vm.key("/");
        return vm.heap.concat(try vm.heap.concat(try vm.heap.concat(slash, source), slash), flags);
    }
    // A String subclass keeps its StringData even with a distinct prototype.
    if (o.class == .box and o.value.isString()) return o.value.payload();
    const r = vm.realm;
    const boxed_proto = v.payload() == r.number or v.payload() == r.string or v.payload() == r.boolean;
    if (boxed_proto or o.proto == r.number or o.proto == r.string or o.proto == r.boolean or
        o.proto == r.symbol or o.proto == r.bigint)
    {
        if (o.class == .box) {
            if (o.value.isSymbol()) return vm.throwType("cannot convert symbol to string", .{});
            assert(!o.value.isObject());
            return toStr(vm, o.value);
        }
    }
    if (vm.realm.err != 0 and protoChainHas(vm, v, vm.realm.err)) return errorStringVia(vm, v);
    return (try objectTag(vm, v)) orelse classTag(vm, v);
}

/// `errorString` converts through `Error.prototype.toString`, which
/// a getter's stack trace lists above the native that converts.
fn errorStringVia(vm: *Vm, v: Value) Error!u32 {
    const via = vm.via;
    const in_native = vm.in_native;
    defer {
        vm.via = via;
        vm.in_native = in_native;
    }
    if (in_native) vm.pushVia(vm.obj(vm.current_native).a);
    vm.in_native = false;
    vm.pushVia(@import("builtins.zig").nativeId("Error.prototype.toString"));
    return errorString(vm, v);
}

/// `Object.prototype.toString` of object `v`: `[object T]` for its `Symbol.toStringTag` when
/// that is a string, and otherwise for its class. Null when reading the tag runs JavaScript, a
/// getter written in it or a proxy on the chain, which `builtins.js` then reads.
pub fn objectTag(vm: *Vm, v: Value) Error!?u32 {
    assert(v.isObject());
    const found = try lookup(vm, v, vm.realm.sym_to_string_tag);
    // A native getter, such as %TypedArray%.prototype's, yields its tag here.
    const tag: Value = switch (found) {
        .value => |t| t,
        .accessor => |a| blk: {
            const g = vm.obj(a).value;
            if (!g.isObject()) break :blk .undefined;
            if (vm.obj(g).class != .native) return null;
            break :blk try callGetter(vm, g, v);
        },
        .proxy => return null,
    };
    if (tag.isString()) {
        const tagged = try vm.heap.concat(try vm.key("[object "), tag.payload());
        return try vm.heap.concat(tagged, try vm.key("]"));
    }
    return try classTag(vm, v);
}

/// The `builtinTag` of `Object.prototype.toString` for object `v`, as `[object T]`.
pub fn classTag(vm: *Vm, v: Value) Error!u32 {
    assert(v.isObject());
    if (vm.obj(v).bits & heap_mod.is_arguments != 0) return vm.key("[object Arguments]");
    // A proxy of an array takes `Array.isArray` in `builtins.js` first.
    if (vm.obj(v).class == .proxy) {
        return vm.key(if (isCallable(vm, v)) "[object Function]" else "[object Object]");
    }
    return vm.key(switch (vm.obj(v).class) {
        .array => "[object Array]",
        .closure, .native => "[object Function]",
        .err => "[object Error]",
        .regexp => "[object RegExp]",
        .date => "[object Date]",
        .box => switch (vm.obj(v).value.tag() orelse return vm.key("[object Number]")) {
            .string => "[object String]",
            .boolean => "[object Boolean]",
            else => "[object Object]",
        },
        else => "[object Object]",
    });
}

/// The `name` of the native at `path`: its last part, `[Symbol.x]` for `@@x`, and empty for
/// an internal one written `%Name%`, such as `%ThrowTypeError%`.
pub fn nativeName(path: []const u8, buf: *[64]u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.');
    const name = if (dot) |d| path[d + 1 ..] else path;
    // `%Name%` is an anonymous intrinsic, and `%Name` a named one that no global holds.
    if (std.mem.startsWith(u8, name, "%")) return if (std.mem.endsWith(u8, name, "%")) "" else name[1..];
    // A symbol-keyed getter, `get @@x`, is named `get [Symbol.x]`.
    if (std.mem.startsWith(u8, name, "get @@")) {
        return std.fmt.bufPrint(buf, "get [Symbol.{s}]", .{name[6..]}) catch name;
    }
    if (!std.mem.startsWith(u8, name, "@@")) return name;
    const out = std.fmt.bufPrint(buf, "[Symbol.{s}]", .{name[2..]}) catch return name;
    assert(out.len > name.len);
    return out;
}

/// `    at name (native)` for builtin `id`.
fn writeNative(w: *std.Io.Writer, id: u32) std.Io.Writer.Error!void {
    const table = @import("builtins.zig").table;
    assert(id < table.len);
    const path = table[id].path;
    // An intrinsic of `builtins.js` stays hidden as its helpers do. The bare `__intrinsics.`
    // is `%ThrowTypeError%`, an anonymous native.
    if (std.mem.startsWith(u8, path, "__intrinsics.") and path.len > "__intrinsics.".len) return;
    var buf: [64]u8 = undefined;
    const name = nativeName(path, &buf);
    try w.print("    at {s} (native)\n", .{if (name.len == 0) "<anonymous>" else name});
}

fn writeVia(w: *std.Io.Writer, via: u32) std.Io.Writer.Error!void {
    var rest = via;
    var guard: u32 = 0;
    while (rest != 0 and guard < 2) : (guard += 1) {
        try writeNative(w, (rest & 0xffff) - 1);
        rest >>= 16;
    }
    assert(guard <= 2);
}

pub fn protoChainHas(vm: *Vm, v: Value, proto: u32) bool {
    var at = vm.obj(v).proto;
    var depth: u32 = 0;
    while (at != 0 and depth < 10_000) : (depth += 1) {
        if (at == proto) return true;
        at = vm.heap.obj(at).proto;
    }
    return false;
}

/// `Error.prototype.toString`: "name: message", or the one of them that is not empty.
pub fn errorString(vm: *Vm, v: Value) Error!u32 {
    const name_v = try getProp(vm, v, try vm.key("name"));
    const msg_v = try getProp(vm, v, try vm.key("message"));
    const name = if (name_v == .undefined) try vm.key("Error") else try toStr(vm, name_v);
    const msg = if (msg_v == .undefined) try vm.key("") else try toStr(vm, msg_v);
    if (vm.heap.strLen(name) == 0) return msg;
    if (vm.heap.strLen(msg) == 0) return name;
    return vm.heap.concat(try vm.heap.concat(name, try vm.key(": ")), msg);
}

/// How deep `joinArray` nests arrays inside arrays before it throws.
pub const max_join_depth = 256;

/// Joins array `a`'s elements with `sep`, with null and undefined as empty strings. An array
/// that holds itself prints it as empty. A longer cycle nests until the depth cap throws
/// to protect the native stack.
pub fn joinArray(vm: *Vm, a: Value, sep: u32) Error!u32 {
    if (vm.join_depth == max_join_depth) return vm.throwError(vm.realm.range_error, "Maximum call stack size exceeded");
    vm.join_depth += 1;
    defer vm.join_depth -= 1;
    const n = vm.obj(a).b;
    if (n == 0) return vm.key("");
    if (n > max_elements) return vm.throwError(vm.realm.range_error, "invalid string length");
    if (n <= vm.obj(a).c) if (try joinNarrow(vm, a, sep)) |s| return s;
    // Each element's string first, then one result string: joining by concatenation copied
    // every prefix, and a native cannot collect, so 20,000 short strings needed gigabytes.
    // No collection runs inside a native, so the offsets stay valid until the copy.
    const parts_cell = try vm.heap.rawCell(.bytes, n * 4);
    var total: u64 = @as(u64, n - 1) * vm.heap.strLen(sep);
    var is_wide = vm.heap.strWide(sep);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        // A hole reads its attributed element or the prototype chain, which is absent most often.
        const e = try readElement(vm, a, i);
        const part = if (e.isNullish() or e == a) try vm.key("") else try toStr(vm, e);
        vm.heap.rawMut(u32, parts_cell)[i] = part;
        total += vm.heap.strLen(part);
        is_wide = is_wide or vm.heap.strWide(part);
    }
    if (total > (1 << 30) - 1) return vm.throwError(vm.realm.range_error, "invalid string length");
    const out = try vm.heap.newString(@intCast(total), is_wide);
    var at: u32 = 0;
    for (vm.heap.raw(u32, parts_cell)[0..n], 0..) |part, k| {
        if (k > 0) {
            vm.heap.copyUnits(out, at, sep, 0, vm.heap.strLen(sep));
            at += vm.heap.strLen(sep);
        }
        vm.heap.copyUnits(out, at, part, 0, vm.heap.strLen(part));
        at += vm.heap.strLen(part);
    }
    assert(at == total);
    assert(vm.join_depth >= 1);
    return out;
}

/// The join of array `a` when its elements and `sep` are all narrow strings, read through each
/// header once, or null for any other element. Nothing runs between the two passes, so the
/// elements stay as the first pass read them.
fn joinNarrow(vm: *Vm, a: Value, sep: u32) Error!?u32 {
    const sh = vm.heap.header(sep);
    if (sh.flags & (heap_mod.wide | heap_mod.symbol_flag) != 0) return null;
    const n = vm.obj(a).b;
    assert(n > 0);
    var total: u64 = @as(u64, n - 1) * sh.len;
    for (vm.elements(a)) |e| {
        if (!e.isString()) return null;
        const h = vm.heap.header(e.payload());
        if (h.flags & (heap_mod.wide | heap_mod.symbol_flag) != 0) return null;
        total += h.len;
    }
    if (total > (1 << 30) - 1) return vm.throwError(vm.realm.range_error, "invalid string length");
    const out = try vm.heap.stringBuffer(@intCast(total), false);
    const dst = vm.heap.narrowMut(out);
    const sep_bytes = vm.heap.narrow(sep);
    var at: u32 = 0;
    for (vm.elements(a), 0..) |e, i| {
        if (i > 0) {
            @memcpy(dst[at..][0..sep_bytes.len], sep_bytes);
            at += @intCast(sep_bytes.len);
        }
        const s = e.payload();
        const len = vm.heap.header(s).len;
        @memcpy(dst[at..][0..len], vm.heap.region(s)[s + 16 ..][0..len]);
        at += len;
    }
    assert(at == total);
    assert(at == dst.len);
    vm.joined = .{ .epoch = vm.collections, .source = out, .array = a.payload() };
    return out;
}

pub fn strictEquals(vm: *Vm, a: Value, b: Value) bool {
    if (a.isNumber() and b.isNumber()) return a.asNumber() == b.asNumber();
    if (a.isString() and b.isString()) return vm.heap.strEql(a.payload(), b.payload());
    if (a.isBigInt() and b.isBigInt()) return bigint.eql(vm, a, b);
    return a == b;
}

/// IsLooselyEqual with a BigInt on either side, after objects became primitives: a string
/// converts with StringToBigInt, and a boolean or number compares by its mathematical value.
fn looseBigInt(vm: *Vm, x: Value, y: Value) Error!bool {
    const big = if (x.isBigInt()) x else y;
    const other = if (x.isBigInt()) y else x;
    if (other.isBigInt()) return bigint.eql(vm, big, other);
    if (other.isString()) {
        const s = other.payload();
        const units = try stringUnits(vm, s);
        const parsed = try bigint.parse(vm, units) orelse return false;
        return bigint.eql(vm, big, parsed);
    }
    const n = try toNumber(vm, other);
    return bigint.orderNumber(vm, big, n) == .eq;
}

/// The code units of string `s`, wide strings as they lie and narrow ones widened into the VM's
/// scratch.
pub fn stringUnits(vm: *Vm, s: u32) Error![]const u16 {
    if (vm.heap.strWide(s)) return vm.heap.wideUnits(s);
    const bytes = vm.heap.narrow(s);
    const cell = try vm.heap.rawCell(.bytes, @intCast(@max(bytes.len, 1) * 2));
    const out = vm.heap.rawMut(u16, cell)[0..bytes.len];
    // A narrow string's bytes stay where they were, since an allocation moves no cell.
    for (vm.heap.narrow(s), out) |b, *u| u.* = b;
    return out;
}

/// SameValue: NaN equals NaN, and +0 differs from -0.
pub fn sameValue(vm: *Vm, a: Value, b: Value) bool {
    if (a.isNumber() and b.isNumber()) {
        const x = a.asNumber();
        const y = b.asNumber();
        if (std.math.isNan(x) or std.math.isNan(y)) return std.math.isNan(x) and std.math.isNan(y);
        return @as(u64, @bitCast(x)) == @as(u64, @bitCast(y));
    }
    return strictEquals(vm, a, b);
}

pub fn sameValueZero(vm: *Vm, a: Value, b: Value) bool {
    if (a.isNumber() and b.isNumber()) {
        const x = a.asNumber();
        const y = b.asNumber();
        return x == y or (std.math.isNan(x) and std.math.isNan(y));
    }
    return strictEquals(vm, a, b);
}

pub fn looseEquals(vm: *Vm, left: Value, right: Value) Error!bool {
    if (left.isNullish() and right.isNullish()) return true;
    if (left.isNullish()) return isHtmlDda(vm, right);
    if (right.isNullish()) return isHtmlDda(vm, left);
    if (left.isObject() and right.isObject()) return left == right;
    // ToPrimitive of a boxed primitive is the primitive.
    const a = if (left.isObject() and vm.obj(left).class == .box) vm.obj(left).value else left;
    const b = if (right.isObject() and vm.obj(right).class == .box) vm.obj(right).value else right;
    // A symbol equals only itself: it converts to neither a string nor a number.
    if (a.isSymbol() or b.isSymbol()) return a == b;
    const x = if (a.isObject()) Value.string(try toStr(vm, a)) else a;
    const y = if (b.isObject()) Value.string(try toStr(vm, b)) else b;
    assert(!x.isObject());
    assert(!y.isObject());
    if (x.isString() and y.isString()) return vm.heap.strEql(x.payload(), y.payload());
    if (x.isBigInt() or y.isBigInt()) return looseBigInt(vm, x, y);
    return try toNumber(vm, x) == try toNumber(vm, y);
}

fn primitiveSetError(vm: *Vm, base: Value, k: u32) Error {
    assert(!base.isObject());
    var buf: [128]u8 = undefined;
    const name = keyText(vm, k, &buf);
    if (base.isNullish()) {
        const kind = if (base == .null) "null" else "undefined";
        return vm.throwType("cannot set property '{s}' of {s}", .{ name, kind });
    }
    return vm.throwType("cannot create property '{s}' on {s}", .{ name, typeName(vm, base) });
}
