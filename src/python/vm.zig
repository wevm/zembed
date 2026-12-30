//! The machine: frames on the heap, a run loop that charges one unit of fuel per instruction,
//! and the unwinding of exceptions through runtime handler blocks.
//!
//! An instruction allocates first and mutates last. When an allocation returns
//! `error.NeedGc`, the loop collects and runs the same instruction again, so an instruction
//! that failed changed nothing. A native that needs Python code, such as a user `__eq__`,
//! returns `error.TailCall` with the callee in `tail`, and the instruction calls it instead.
const std = @import("std");
const assert = std.debug.assert;
const heap_mod = @import("heap.zig");
const code = @import("code.zig");
const object = @import("object.zig");
const call_mod = @import("call.zig");
const ops = @import("ops.zig");
const gc = @import("gc.zig");
const builtins = @import("builtins.zig");
const text = @import("text.zig");
const coll = @import("coll.zig");
const imports = @import("imports.zig");
const num_fast = @import("num_fast.zig");
const num = @import("num.zig");
const natives = @import("natives.zig");
const seq_mod = @import("seq.zig");
const capi = @import("capi/capi.zig");

pub const Value = heap_mod.Value;
pub const Heap = heap_mod.Heap;
const Op = code.Op;

pub const Err = error{ NeedGc, Raise, TailCall, Limit, Entered };

/// Builtin classes, which natives create and raise without a lookup.
pub const Cls = enum(u8) {
    object,
    type,
    int,
    bool,
    float,
    complex,
    str,
    bytes,
    bytearray,
    list,
    tuple,
    dict,
    set,
    frozenset,
    none_type,
    not_implemented_type,
    ellipsis,
    function,
    builtin_function,
    method,
    module,
    code,
    cell,
    frame,
    generator,
    coroutine,
    async_generator,
    async_gen_wrapped,
    range,
    slice,
    property,
    staticmethod,
    classmethod,
    super,
    iterator,
    dict_keys,
    dict_values,
    dict_items,
    traceback,
    memoryview,
    list_iterator,
    tuple_iterator,
    str_iterator,
    bytes_iterator,
    range_iterator,
    dict_keyiterator,
    dict_valueiterator,
    dict_itemiterator,
    set_iterator,
    list_reverseiterator,
    enumerate,
    method_descriptor,
    member_descriptor,
    getset_descriptor,
    // Exceptions, in the order `builtins.zig` declares their bases.
    BaseException,
    BaseExceptionGroup,
    GeneratorExit,
    KeyboardInterrupt,
    SystemExit,
    Exception,
    ArithmeticError,
    FloatingPointError,
    OverflowError,
    ZeroDivisionError,
    AssertionError,
    AttributeError,
    BufferError,
    EOFError,
    ExceptionGroup,
    ImportError,
    ModuleNotFoundError,
    ImportCycleError,
    LookupError,
    IndexError,
    KeyError,
    MemoryError,
    NameError,
    UnboundLocalError,
    OSError,
    FileExistsError,
    FileNotFoundError,
    IsADirectoryError,
    NotADirectoryError,
    PermissionError,
    TimeoutError,
    BlockingIOError,
    ChildProcessError,
    InterruptedError,
    ProcessLookupError,
    ConnectionError,
    BrokenPipeError,
    ConnectionAbortedError,
    ConnectionRefusedError,
    ConnectionResetError,
    ReferenceError,
    RuntimeError,
    NotImplementedError,
    RecursionError,
    PythonFinalizationError,
    StopAsyncIteration,
    StopIteration,
    SyntaxError,
    IndentationError,
    TabError,
    _IncompleteInputError,
    SystemError,
    TypeError,
    ValueError,
    UnicodeError,
    UnicodeDecodeError,
    UnicodeEncodeError,
    UnicodeTranslateError,
    Warning,
    BytesWarning,
    DeprecationWarning,
    EncodingWarning,
    FutureWarning,
    ImportWarning,
    PendingDeprecationWarning,
    ResourceWarning,
    RuntimeWarning,
    SyntaxWarning,
    UnicodeWarning,
    UserWarning,
};

pub const class_count = @typeInfo(Cls).@"enum".field_names.len;

/// Frame fields, then handler blocks, locals, cells and the value stack.
/// The traced line of a frame that has not run its first line.
pub const at_resume: u32 = 0x3FFF_FFFF;

pub const F = struct {
    pub const code_ = 0;
    pub const globals = 1;
    /// The names dict of a module or class body, or None.
    pub const locals = 2;
    pub const back = 3;
    pub const pc = 4;
    pub const sp = 5;
    pub const bp = 6;
    /// What the caller does with the frame's result (`Mode`).
    pub const mode = 7;
    pub const arg = 8;
    pub const extra = 9;
    /// The generator that owns the frame, or None.
    pub const gen = 10;
    /// The line and program counter of the last instruction tracing saw in the frame. The line
    /// is `at_resume` until the frame runs its first line, so `f_lineno` reports the `def`.
    pub const tline = 11;
    pub const tpc = 12;
    pub const head = 13;
};

pub const Mode = enum(u8) {
    /// Push the result.
    call,
    /// Drop the result.
    discard,
    /// The result must be None. Push `extra`, the new instance.
    init,
    /// Push the result and run the instruction at `arg` again.
    redo,
    /// A `__next__` call from `for_iter`: StopIteration jumps to `arg` and pops the iterator.
    iternext,
    /// A `send` into an iterator: a return jumps to `arg` with the value.
    send,
    /// A generator resumed by `next()` or `send()`: a return raises StopIteration.
    gen_call,
    /// The run's first frame: its return ends the run.
    top,
    /// A module body: push `extra`, the module, instead of None.
    import,
    /// Printing an uncaught exception: the run then ends with status 1.
    report,
    /// A `load_method` attribute: push the result and an empty receiver.
    method,
    /// A `not in` test: push the negation of the boolean result.
    negate,
    /// A trace function that reports an event at one instruction: drop the result and
    /// continue at `arg`.
    jump,
    /// The first dunder a binary operator or comparison calls, entered with no prelude frame
    /// between. The caller keeps both operands on its stack. A result other than
    /// NotImplemented replaces them, and NotImplemented resumes the protocol in the prelude's
    /// `_binary` or `_compare` after the stage `arg` names (`ops.firstArg`). The operator
    /// charges its own fuel and the method its instructions, with no helper's instructions
    /// between, whether `quickDunder` or `exec` enters the frame.
    first,
    /// A `__hash__` call from the prelude's `_hash`: push the hash of the result. The call
    /// charges one unit as a native and the method its instructions.
    hash,
    /// A frame that C called through the C API (law X5): its return or exception stops the
    /// nested run that waits on it, and the caller is C.
    capi,
};

/// Code object fields.
pub const C = struct {
    pub const bytecode = 0;
    pub const consts = 1;
    pub const names = 2;
    pub const varnames = 3;
    pub const cellvars = 4;
    pub const freevars = 5;
    pub const name = 6;
    pub const qualname = 7;
    pub const filename = 8;
    pub const first_line = 9;
    pub const lines = 10;
    pub const flags = 11;
    pub const argcount = 12;
    pub const posonly = 13;
    pub const kwonly = 14;
    pub const nlocals = 15;
    pub const stacksize = 16;
    pub const blocksize = 17;
    pub const cell_params = 18;
    /// A raw cell holding the code's `code.Layout`.
    pub const layout = 19;
    pub const count = 20;
};

/// Function fields.
pub const Fn = struct {
    pub const code_ = 0;
    pub const globals = 1;
    pub const defaults = 2;
    pub const kwdefaults = 3;
    pub const closure = 4;
    pub const name = 5;
    pub const qualname = 6;
    pub const dict = 7;
    pub const annotations = 8;
    pub const module = 9;
    pub const doc = 10;
    /// The `__annotate__` function that builds `annotations` on first read (PEP 649).
    pub const annotate = 11;
    pub const count = 12;
};

/// Class fields.
pub const K = struct {
    pub const name = 0;
    pub const qualname = 1;
    pub const bases = 2;
    pub const mro = 3;
    pub const dict = 4;
    /// The layout kind of instances, `heap.Kind`, and flag bits above it.
    pub const layout = 5;
    pub const module = 6;
    /// A list of weak cells of the classes that name this one as a base, or None.
    pub const subclasses = 7;
    /// The shared keys of instances that keep attributes inline: a list of interned names
    /// that only grows, or None before the first. Key `i` names inline value `i`.
    pub const keys = 8;
    /// The inline values a new instance reserves, or None before the first instance.
    pub const inline_cap = 9;
    pub const count = 10;
};

/// Class layout bits above the kind byte.
pub const builtin_class: i64 = 1 << 8;
pub const instance_dict: i64 = 1 << 9;
/// The class or a base defines `__eq__` or `__hash__` in Python.
pub const custom_eq: i64 = 1 << 10;
pub const abstract_class: i64 = 1 << 11;
/// No subclass may derive from it, as `bool` refuses.
pub const final_class: i64 = 1 << 12;
/// Its instances accept weak references.
pub const weakrefable: i64 = 1 << 13;
/// Its own attributes refuse assignment, as a C module's types do. Subclasses do not inherit it.
pub const immutable_class: i64 = 1 << 14;
/// Its name field holds a C type's dotted `tp_name`, which messages print, and `__name__`
/// reads the part after the last dot, as CPython keeps both. Subclasses do not inherit it.
pub const dotted_name: i64 = 1 << 15;
/// The number of slot cells after the dict cell of an instance, above this bit.
pub const slot_shift = 16;

/// Interned names natives look up often.
pub const Name = enum(u8) {
    __init__,
    __new__,
    __name__,
    __qualname__,
    __module__,
    __doc__,
    __dict__,
    __class__,
    __call__,
    __repr__,
    __str__,
    __hash__,
    __eq__,
    __ne__,
    __lt__,
    __le__,
    __gt__,
    __ge__,
    __iter__,
    __next__,
    __len__,
    __bool__,
    __getitem__,
    __setitem__,
    __delitem__,
    __contains__,
    __getattr__,
    __getattribute__,
    __setattr__,
    __delattr__,
    __get__,
    __set__,
    __delete__,
    __enter__,
    __exit__,
    __aenter__,
    __aexit__,
    __await__,
    __aiter__,
    __anext__,
    __index__,
    __int__,
    __float__,
    __complex__,
    __format__,
    __main__,
    __builtins__,
    __file__,
    __classcell__,
    __annotations__,
    __init_subclass__,
    __set_name__,
    __mro_entries__,
    __prepare__,
    __slots__,
    __missing__,
    __reversed__,
    __abs__,
    __neg__,
    __pos__,
    __invert__,
    __round__,
    __trunc__,
    __floor__,
    __ceil__,
    __class_getitem__,
    __instancecheck__,
    __subclasscheck__,
    __match_args__,
    __path__,
    __all__,
    __package__,
    __spec__,
    __loader__,
    __firstlineno__,
    __static_attributes__,
    __bytes__,
    __buffer__,
    __length_hint__,
    __weakref__,
    __objclass__,
    __self__,
    __func__,
    __wrapped__,
    __isabstractmethod__,
    __abstractmethods__,
    __orig_bases__,
    __type_params__,
    args,
    value,
    name,
    keys,
    items,
    send,
    throw,
    close,
    write,
    flush,
    __debug__,
    __sizeof__,
    __del__,
    __import__,
    __build_class__,
    /// The fast state list of a text file, and the Python `__next__` that a native
    /// `__next__` falls back on (`nat_io.zig`).
    _fast,
    _next_slow,
};

pub const name_count = @typeInfo(Name).@"enum".field_names.len;

pub const max_depth = 1000;

/// Print every native raise, for debugging the machine.
const debug_raise = @import("builtin").mode == .debug and false;

/// The heap offsets the collector treats as roots.
pub const Roots = struct {
    frame: u32 = 0,
    builtins: u32 = 0,
    modules: u32 = 0,
    /// The `_native` module, which only library modules import.
    native: Value = .none,
    interned: u32 = 0,
    /// The exception being raised while frames unwind, or None.
    exc: Value = .none,
    /// The exception the innermost handler is handling, or None.
    handled: Value = .none,
    /// A native's tail call: its callee, a tuple of arguments and a dict of keywords or None.
    tail_callee: Value = .none,
    tail_args: Value = .none,
    tail_kwargs: Value = .none,
    /// A thread switch a native requested: the records of the thread that stops and the one
    /// that runs next, as `_thread` keeps them.
    switch_save: Value = .none,
    switch_load: Value = .none,
    /// The function a preemption calls, and the module dict whose code it never interrupts.
    preempt_fn: Value = .none,
    preempt_globals: Value = .none,
    /// The function the fuel alarm calls.
    alarm_fn: Value = .none,
    /// The prelude module's dict, whose helpers natives call.
    prelude: u32 = 0,
    memory_error: Value = .none,
    recursion_error: Value = .none,
    /// The empty tuple, shared as CPython shares it.
    empty_tuple: u32 = 0,
    /// Pending writes to stdout, as sys.stdout buffers them.
    sys: u32 = 0,
    classes: [class_count]u32 = @splat(0),
    names: [name_count]u32 = @splat(0),
    /// The shared one-character ASCII strings and the empty string.
    chars: [128]u32 = @splat(0),
    empty_str: u32 = 0,
    /// Integers -5 to 256 need no cell. This is a scratch slot for natives.
    scratch: [4]Value = @splat(.none),
};

/// Where the run ended.
pub const Result = struct { status: u8, limited: ?Limit = null };
pub const Limit = enum { fuel, memory };

/// The bytes a native passes over for one unit of fuel, and the most that it passes over for
/// its instruction alone.
const pass_unit = 256;
pub const free_pass = 4096;

/// The host's file system, as a runtime volume answers it. Paths are absolute.
pub const Files = struct {
    context: *anyopaque,
    /// Read a whole file into `out`, or report why not.
    read: *const fn (context: *anyopaque, path: []const u8, out: *std.ArrayList(u8), gpa: std.mem.Allocator) FileError!void,
    write: *const fn (context: *anyopaque, path: []const u8, data: []const u8, append: bool) FileError!void,
    stat: *const fn (context: *anyopaque, path: []const u8) FileError!Stat,
    /// Append the names in a directory to `out`, each allocated with `gpa`, which the caller frees.
    list: *const fn (context: *anyopaque, path: []const u8, out: *std.ArrayList([]const u8), gpa: std.mem.Allocator) FileError!void,
    remove: *const fn (context: *anyopaque, path: []const u8, directory: bool) FileError!void,
    mkdir: *const fn (context: *anyopaque, path: []const u8) FileError!void,
    rename: *const fn (context: *anyopaque, from: []const u8, to: []const u8) FileError!void,
    /// Set a path's access and modification times in nanoseconds. A host without it keeps
    /// the times its writes set.
    utime: ?*const fn (context: *anyopaque, path: []const u8, atime_ns: i64, mtime_ns: i64) FileError!void = null,
    /// Append at most `len` bytes of a file from byte `start` to `out`. A host without it
    /// serves a descriptor's reads from whole-file reads.
    read_range: ?*const fn (context: *anyopaque, path: []const u8, start: u64, len: u64, out: *std.ArrayList(u8), gpa: std.mem.Allocator) FileError!void = null,
    /// Write `data` over a file from byte `start`, past its end too. A host without it
    /// serves such a descriptor write by rewriting the whole file.
    write_at: ?*const fn (context: *anyopaque, path: []const u8, start: u64, data: []const u8) FileError!void = null,
    /// Describe a final symbolic link itself. A host without links leaves it null, and
    /// `lstat` then reads as `stat`.
    lstat: ?*const fn (context: *anyopaque, path: []const u8) FileError!Stat = null,
    /// Set a path's permission bits. A host without it refuses `chmod` with EPERM.
    chmod: ?*const fn (context: *anyopaque, path: []const u8, mode: u32) FileError!void = null,
    /// Set a path's owner and group. A host without it refuses a change with EPERM.
    chown: ?*const fn (context: *anyopaque, path: []const u8, uid: u32, gid: u32) FileError!void = null,
    /// Create the symbolic link `path` that points to `target`.
    symlink: ?*const fn (context: *anyopaque, target: []const u8, path: []const u8) FileError!void = null,
    /// Append a symbolic link's target to `out`.
    readlink: ?*const fn (context: *anyopaque, path: []const u8, out: *std.ArrayList(u8), gpa: std.mem.Allocator) FileError!void = null,
    /// Create the hard link `to` of the file `from`.
    link: ?*const fn (context: *anyopaque, from: []const u8, to: []const u8) FileError!void = null,
};

/// One entry's metadata. Fields a host cannot report keep their defaults: an access or
/// change time of null reads as the modification time, and an inode of 0 as a hash of the path.
pub const Stat = struct {
    directory: bool,
    size: u64,
    mtime_ns: i64 = 0,
    mode: u32 = 0o644,
    /// Whether the entry is a symbolic link, which only `lstat` reports.
    link: bool = false,
    atime_ns: ?i64 = null,
    ctime_ns: ?i64 = null,
    nlink: u32 = 1,
    uid: u32 = 0,
    gid: u32 = 0,
    ino: u64 = 0,
};

/// The clocks `time` reads.
pub const Clock = enum(u8) { realtime, monotonic, process, thread };

/// The host's clocks and entropy. The machine reads neither on its own.
pub const Host = struct {
    context: *anyopaque,
    /// Nanoseconds on `clock`: since the Unix epoch for `realtime`, else from any fixed start.
    clock: *const fn (context: *anyopaque, clock: Clock) i64,
    /// Fill `out` with random bytes, or return false when the host has none.
    entropy: *const fn (context: *anyopaque, out: []u8) bool,
};
pub const FileError = error{ NotFound, Exists, Denied, IsDirectory, NotDirectory, NotEmpty, NoSpace, OutOfMemory, Invalid, NotPermitted, Loop, CrossDevice, NameTooLong };

/// The host's tools. `call` takes a name and the JSON input, empty when the call has no
/// argument. It returns the JSON result or, with the flag set, a failure's message. A null
/// answer ends this pass before the next instruction, unless `waiting` is set: the machine
/// then pauses, and the next `run` asks again with the same call.
pub const Tools = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, []const u8, []const u8, *bool) ?[]const u8,
    waiting: ?*const bool = null,

    /// An answer whose instruction has not finished, since a collection can rerun it.
    pub const Answer = struct { text: []const u8, failed: bool };
};

pub const Options = struct {
    /// The heap arena. It bounds the machine's memory.
    memory: []align(8) u8,
    /// Mark stack for the collector.
    marks: []u32,
    /// Scratch for the compiler, which frees it after each source.
    gpa: std.mem.Allocator,
    fuel: u64 = 10_000_000,
    files: ?Files = null,
    tools: ?Tools = null,
    /// Without a host, the wall clock reads 0, the other clocks advance 1 µs per read, and
    /// there is no entropy, so a run stays deterministic.
    host: ?Host = null,
    argv: []const []const u8 = &.{""},
    stdin: []const u8 = "",
    /// The directory a relative path starts from.
    cwd: []const u8 = "/",
    /// The `NAME=VALUE` strings `os.environ` holds.
    env: []const []const u8 = &.{},
    /// The C heap of a core built with the C API, which bounds what C extensions allocate.
    /// Empty, the machine loads no extension.
    c_heap: if (capi.enabled) []align(16) u8 else void = if (capi.enabled) &.{} else {},
};

pub const Stop = union(enum) { paused, done: Result };

/// The attribute cache's entries, a power of two.
pub const attr_cache_len = 1024;

/// One cached class attribute lookup: `value` is `.empty` when the class has no such name.
pub const AttrEntry = struct {
    epoch: u64 = 0,
    cls: u32 = 0,
    name: u32 = 0,
    value: Value = .empty,
};

pub const global_cache_len = 512;

/// Where a `load_global` instruction found its name: an entry of the globals, or of the
/// builtins when `at` is `in_builtins`. A hit rereads the entry and checks its key.
pub const GlobalEntry = struct {
    epoch: u64 = 0,
    code: u32 = 0,
    pc: u32 = 0,
    /// The instruction's name, which never changes for one code and program counter.
    key: Value = .empty,
    globals: u32 = 0,
    entries: u32 = 0,
    at: u32 = 0,
    /// For a builtin: the globals' entry count, which a new global would raise.
    count: u32 = 0,
    /// For a builtin: the entry of `__builtins__` in the globals and the dict it names.
    builtins_at: u32 = 0,
    builtins: u32 = 0,
    builtins_entries: u32 = 0,
    builtin_at: u32 = 0,
};

/// The slot of the pair `a`, `b` in a cache of `len` entries, for 8-byte aligned offsets
/// such as a code object and a program counter. The pair's two parts mix before a
/// multiplication, whose top bits spread consecutive program counters of one code over
/// distinct slots.
pub inline fn cacheSlot(a: u32, b: u32, comptime len: u32) u32 {
    comptime assert(std.math.isPowerOfTwo(len));
    const x = (((a >> 3) *% 0x9E3779B1) ^ (b >> 3)) *% 0x85EBCA77;
    const shift: u5 = comptime @intCast(@as(u32, 32) - std.math.log2_int(u32, len));
    return x >> shift;
}

/// The way of a two-way site cache that holds the site at `c` and `pc`, or else the second
/// way of its set, which the caller's own check of the code and program counter rejects.
/// The first way holds the newest site, so a hit there costs one comparison.
inline fn findWay(table: anytype, c: u32, pc: u32) *@TypeOf(table[0]) {
    const i = cacheSlot(c, pc, table.len / 2) * 2;
    if (table[i].code == c and table[i].pc == pc) return &table[i];
    return &table[i + 1];
}

/// The way to record the site at `c` and `pc` in: the way that holds it, or else the first
/// way after its entry moves to the second, so the two most recent sites of a set stay.
inline fn claimWay(table: anytype, c: u32, pc: u32) *@TypeOf(table[0]) {
    const i = cacheSlot(c, pc, table.len / 2) * 2;
    if (table[i].code == c and table[i].pc == pc) return &table[i];
    if (table[i + 1].code == c and table[i + 1].pc == pc) return &table[i + 1];
    table[i + 1] = table[i];
    return &table[i];
}

/// The ways of the polymorphic site caches: one set holds a site's entries for up to four
/// receiver classes, as a polymorphic inline cache does.
pub const site_ways = 4;

/// The set of `site_ways` entries of a polymorphic site cache that may hold the site at `c`
/// and `pc`, newest first.
inline fn siteSet(table: anytype, c: u32, pc: u32) *[site_ways]@TypeOf(table[0]) {
    const i = cacheSlot(c, pc, table.len / site_ways) * site_ways;
    return table[i..][0..site_ways];
}

/// The entry to record the site at `c` and `pc` for the receiver class or owner `owner` in:
/// the entry that holds that pair, or else the newest after the others age by one, which
/// drops the oldest of the set.
inline fn claimSite(table: anytype, c: u32, pc: u32, owner: u32) *@TypeOf(table[0]) {
    const set = siteSet(table, c, pc);
    for (set) |*e| if (e.code == c and e.pc == pc and siteOwner(e) == owner) return e;
    var i: usize = site_ways - 1;
    while (i > 0) : (i -= 1) set[i] = set[i - 1];
    return &set[0];
}

/// The class or owner an entry of a polymorphic site cache records.
inline fn siteOwner(e: anytype) u32 {
    return if (@hasField(@TypeOf(e.*), "owner")) e.owner else e.cls;
}

pub const in_builtins = std.math.maxInt(u32);

/// The static key cache's entries, a power of two.
pub const static_key_len = 64;

/// The class call sites `quickNew` remembers, a power of two.
pub const new_site_len = 64;

/// A class call site that `quickNew` ran: the class, which a quick call may instantiate with
/// `object.__new__`, and its `__init__`, a Python function. An entry holds while its epoch
/// equals `attr_epoch`, which class dict changes and collections advance, so a hit skips the
/// class's lookups.
pub const NewSite = struct {
    epoch: u64 = 0,
    code: u32 = 0,
    pc: u32 = 0,
    cls: u32 = 0,
    init: Value = .empty,
};

/// The classes `callBuiltinClass` remembers, a power of two.
pub const class_site_len = 32;

/// A class whose call runs its native `__new__` and `__init__`, which `callBuiltinClass`
/// found.
pub const ClassSite = struct {
    epoch: u64 = 0,
    cls: u32 = 0,
    new: Value = .empty,
    /// The native `__init__`, or `empty` for `object.__init__`.
    init: Value = .empty,
};

/// The interned string of a key with static storage, such as a prelude helper's name, found
/// by the key's address, and where the prelude dict holds that name, or `unknown_at`. An
/// entry holds while its epoch equals `move_epoch`, since collections move both cells.
pub const StaticKey = struct {
    epoch: u64 = 0,
    ptr: u64 = 0,
    len: u32 = 0,
    name: Value = .empty,
    entries: u32 = 0,
    at: u32 = unknown_at,

    pub const unknown_at = std.math.maxInt(u32);
};

pub const attr_site_len = 512;

/// Where a `load_attr` or `store_attr` instruction last found an instance attribute: the
/// object's class and the attribute's place, as `object.Plain` describes it. Instances of
/// one class share places, so one entry serves them all.
pub const AttrSite = struct {
    epoch: u64 = 0,
    code: u32 = 0,
    pc: u32 = 0,
    key: Value = .empty,
    cls: u32 = 0,
    at: u32 = 0,
    base: u32 = 0,
    where: object.Where = .dict,
};

pub const method_site_len = 512;

/// Where a `load_method` instruction last found its attribute: an entry of a module's dict,
/// or a method of an instance's class that the instance's inline attributes did not shadow. An entry
/// holds while its epoch equals `attr_epoch`, which class dict changes and collections
/// advance, so its offsets name the same cells.
pub const MethodSite = struct {
    epoch: u64 = 0,
    code: u32 = 0,
    pc: u32 = 0,
    key: Value = .empty,
    /// The module's dict, or the instance's class.
    owner: u32 = 0,
    /// For a module: the dict's entries array and the entry's position in it. For a class:
    /// how many inline attributes leave the method unshadowed.
    entries: u32 = 0,
    at: u32 = 0,
    /// For a class: the method, or `empty` for a module's entry.
    method: Value = .empty,
};

/// The most containers a native comparison or hash enters at once.
const max_nested = 1000;

pub const Vm = struct {
    heap: Heap,
    marks: []u32,
    gpa: std.mem.Allocator,
    roots: Roots = .{},
    fuel: u64,
    files: ?Files,
    tools: ?Tools = null,
    /// A tool call that waits for the host. Its instruction reruns before any other runs.
    asking: bool = false,
    answer: ?Tools.Answer = null,
    host: ?Host = null,
    /// The clock a run without a host reads, in nanoseconds.
    ticks: i64 = 0,
    stdin: []const u8,
    stdin_pos: u32 = 0,
    cwd: []const u8,
    argv: []const []const u8,
    /// The environment of a nested run, as `KEY=VALUE` strings, and how deep it nests.
    env: []const []const u8 = &.{},
    nest: u8 = 0,
    /// The run's level in the runtime's call tree, which its nested runs extend. The tree
    /// holds at most 16 levels below its root across JavaScript, the shell and Python.
    level: u8 = 0,
    /// A nested run's stderr goes to its stdout, as `stderr=STDOUT` asks.
    stderr_to_stdout: bool = false,
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    /// The decomposition table `unicodedata` parses on first use, from `vm.gpa`.
    ucd_table: ?@import("nat_ucd.zig").Table = null,
    max_output: u32 = 16 << 20,
    depth: u32 = 0,
    /// The exception is unwinding: the loop runs `unwind` instead of an instruction.
    unwinding: bool = false,
    /// The exception came from a reraise, so it adds no traceback entry.
    reraise: bool = false,
    /// The exception came from a RERAISE opcode, which reports no 'exception' trace event.
    reraise_op: bool = false,
    done: ?Result = null,
    /// Collections since init, for the simulation and the tests.
    collections: u32 = 0,
    /// Class attribute lookups by class and interned name. An entry holds while its epoch
    /// equals `attr_epoch`, which a change to any class dict and every collection advance.
    attr_cache: [attr_cache_len]AttrEntry = @splat(.{}),
    attr_epoch: u64 = 1,
    /// Global lookups by code and program counter. An entry holds while its epoch equals
    /// `move_epoch`, which every collection advances, since collections move cells.
    global_cache: [global_cache_len]GlobalEntry = @splat(.{}),
    /// Instance attribute reads by code and program counter. An entry holds while its epoch
    /// equals `attr_epoch`.
    attr_sites: [attr_site_len]AttrSite = @splat(.{}),
    /// Method loads by code and program counter, which hold while their epoch equals
    /// `attr_epoch`.
    method_sites: [method_site_len]MethodSite = @splat(.{}),
    /// Interned static keys by address, which hold while their epoch equals `move_epoch`.
    static_keys: [static_key_len]StaticKey = @splat(.{}),
    /// Class calls by code and program counter, which hold while their epoch equals
    /// `attr_epoch`.
    new_sites: [new_site_len]NewSite = @splat(.{}),
    /// Builtin class calls by class, which hold while their epoch equals `attr_epoch`.
    class_sites: [class_site_len]ClassSite = @splat(.{}),
    move_epoch: u64 = 1,
    /// Force a collection before every Nth allocation retry, for the simulation.
    gc_stress: u32 = 0,
    /// A frame a native prepared for its caller to enter, with `error.TailCall`.
    tail_frame: u32 = 0,
    /// Values the embedder keeps alive across collections, which update them in place.
    extra_roots: []Value = &.{},
    /// Scratch for building file paths.
    path_buf: [1024]u8 = undefined,
    /// An exception a generator's `throw` raises in the frame it enters next.
    throw_into: Value = .none,
    /// The prelude's `_gen_throw_yf` generator that delivers `throw_into` to a delegate that
    /// is not a suspended generator, which the innermost delegating frame runs in its place.
    throw_via: Value = .none,
    /// How `object.__new__` treats arguments: a class call that keeps `object.__init__`
    /// refuses them, another class call accepts them, and a direct call checks the class.
    new_mode: enum { direct, lenient, strict } = .direct,
    /// Containers that a native comparison or hash is inside of, which `enterNested` bounds.
    nested: u32 = 0,
    /// Containers whose repr is running, for `[...]` on recursion.
    repr_stack: [64]u32 = undefined,
    repr_depth: u32 = 0,
    retry_after_gc: bool = false,
    /// `gc.collect()` asked for a collection, which runs when its call returns `NeedGc`.
    gc_requested: bool = false,
    report_status: u8 = 1,
    /// The run's exit hooks started, so the next end of a `report` frame ends the run.
    exit_hooks_ran: bool = false,
    /// A dict probe met a key with the probe's hash whose `__eq__` is Python, so a miss is not
    /// final and the caller takes its Python path.
    eq_deferred: bool = false,
    /// `sys.settrace` or `sys.setprofile` set a function, so the loop reports events.
    trace_set: bool = false,
    /// A lazy import ran (PEP 810), so a cached read of a global that holds an instance goes
    /// to the slow path, which imports a `lazy_import` it finds.
    lazy_imports: bool = false,
    /// The depth of Python frames a call may not reach, which `sys.setrecursionlimit` lowers
    /// below `max_depth`, the machine's own bound.
    recursion_limit: u32 = max_depth,
    /// Trace functions are running, which report no events of their own.
    trace_paused: u32 = 0,
    /// The event of the trace function that runs, which decides whether it may jump.
    trace_event: []const u8 = "",
    /// `thread_switch` returned, so the loop swaps threads before the next instruction.
    switch_pending: bool = false,
    /// The key that signs the code objects `marshal` writes, once drawn from the host.
    code_key: ?[32]u8 = null,
    /// With more than one thread, a preemption runs every `preempt_slice` units of fuel,
    /// when the fuel falls to `preempt_at`. Zero turns preemption off.
    preempt_slice: u64 = 0,
    preempt_at: u64 = 0,
    /// The fuel alarm calls its function once when the fuel falls to `alarm_at`. Zero is off.
    alarm_at: u64 = 0,
    /// After it rings, the alarm rings again every `alarm_every` units, or never when zero.
    alarm_every: u64 = 0,
    /// Unreachable objects a collection kept alive to finalize: instances whose class defines
    /// `__del__` and generators suspended in a `try` block. The loop runs their finalizers
    /// between instructions, and each object is finalized once.
    final_queue: [256]u32 = undefined,
    final_len: u32 = 0,
    /// The last collection found more of them than the queue holds and kept the rest alive
    /// unqueued, so a later collection finalizes them and `gc.collect` runs another.
    final_deferred: bool = false,
    /// The prelude's `_finalize` runs, so finalizers a collection queues meanwhile wait for
    /// its loop instead of nesting inside the finalizer that runs.
    finalizing: bool = false,

    pub fn h(vm: *Vm) *Heap {
        return &vm.heap;
    }

    pub fn class(vm: *const Vm, c: Cls) u32 {
        const off = vm.roots.classes[@backingInt(c)];
        assert(off != 0);
        return off;
    }

    pub fn name(vm: *const Vm, n: Name) Value {
        const off = vm.roots.names[@backingInt(n)];
        assert(off != 0);
        return .ref(off);
    }

    pub fn charge(vm: *Vm, amount: u64) Err!void {
        if (amount > vm.fuel) {
            vm.fuel = 0;
            return error.Limit;
        }
        vm.fuel -= amount;
    }

    /// Charges a native's pass over `len` bytes or values that allocates none of them. A short
    /// pass costs nothing more than its instruction.
    pub fn chargePass(vm: *Vm, len: usize) Err!void {
        if (len < free_pass) return;
        try vm.charge(len / pass_unit);
    }

    /// Charges a native's pass over `count` values, as `chargePass` charges bytes.
    pub fn chargeItems(vm: *Vm, count: usize) Err!void {
        return vm.chargePass(count * @sizeOf(Value));
    }

    /// Charges the values a native's loop passed before `i`, once for each 1,024 of them.
    pub inline fn chargeStep(vm: *Vm, i: usize) Err!void {
        if (i % 1024 == 1023) try vm.chargeItems(1024);
    }

    /// Charges the bytes an instruction allocated since `Heap.written` was `from`, which some
    /// native had to write. A collection inside the instruction runs it again from its start.
    fn chargeGrowth(vm: *Vm, from: u64) void {
        vm.fuel -|= growthCost(vm.heap.written() -| from);
    }

    /// The fuel of an instruction for the bytes it allocated.
    fn growthCost(bytes: u64) u64 {
        return if (bytes < free_pass) 0 else bytes / pass_unit;
    }

    /// Enters a container that a native comparison or hash recurses into, and charges for it,
    /// so shared items that a comparison visits again and again use up the fuel. The caller
    /// defers `leaveNested`. The bound is CPython's default recursion limit, which fits the native
    /// stack of every host with less than 256 KB.
    pub fn enterNested(vm: *Vm) Err!void {
        assert(vm.nested <= max_nested);
        try vm.charge(1);
        if (vm.nested == max_nested) {
            return vm.raiseMsg(.RecursionError, "maximum recursion depth exceeded in comparison");
        }
        vm.nested += 1;
    }

    pub fn leaveNested(vm: *Vm) void {
        assert(vm.nested > 0);
        vm.nested -= 1;
        assert(vm.nested < max_nested);
    }

    // Frame access. Offsets move at a collection, so these read the heap each time. Every
    // instruction reads its frame and code through them, so they read cells by word.

    pub inline fn frameValues(vm: *const Vm, frame: u32) []Value {
        assert(vm.cellHeader(frame).kind == .frame);
        return vm.cellValues(frame);
    }

    pub inline fn codeOf(vm: *const Vm, frame: u32) u32 {
        return refOf(vm.frameValues(frame)[F.code_]);
    }

    pub fn codeInt(vm: *const Vm, c: u32, field: u32) u32 {
        assert(vm.cellHeader(c).kind == .code);
        return @intCast(num_fast.smallOf(vm.cellValues(c)[field]).?);
    }

    pub inline fn layoutOf(vm: *const Vm, c: u32) *const code.Layout {
        assert(vm.cellHeader(c).kind == .code);
        return vm.codeLayout(vm.cellValues(c));
    }

    pub inline fn localsBase(vm: *const Vm, c: u32) u32 {
        return vm.layoutOf(c).locals_base;
    }

    pub inline fn cellsBase(vm: *const Vm, c: u32) u32 {
        return vm.layoutOf(c).cells_base;
    }

    pub inline fn stackBase(vm: *const Vm, c: u32) u32 {
        return vm.layoutOf(c).stack_base;
    }

    pub inline fn frameInt(vm: *const Vm, frame: u32, field: u32) u32 {
        return @intCast(num_fast.smallOf(vm.frameValues(frame)[field]).?);
    }

    pub inline fn setFrameInt(vm: *Vm, frame: u32, field: u32, value: u32) void {
        vm.frameValues(frame)[field] = num_fast.makeSmall(value).?;
    }

    /// The line the frame runs, for tracebacks.
    pub fn lineOf(vm: *const Vm, frame: u32) u32 {
        const c = vm.codeOf(frame);
        const pc = vm.frameInt(frame, F.pc);
        const table = vm.heap.field(c, C.lines).asRef();
        const bytes = vm.heap.data(table);
        var line: u32 = vm.codeInt(c, C.first_line);
        var i: u32 = 0;
        while (i + 8 <= bytes.len) : (i += 8) {
            const at = std.mem.readInt(u32, bytes[i..][0..4], .little);
            if (at > pc) break;
            line = std.mem.readInt(u32, bytes[i + 4 ..][0..4], .little);
        }
        return line;
    }

    // The run loop.

    pub fn run(vm: *Vm, slice: u64) Stop {
        const floor = vm.fuel -| slice;
        while (true) {
            // A switch that Python inside C asked for waits until the instruction that called
            // C commits its stored result. Another thread would spend fuel, so the rerun's key
            // would miss the result and call C again (law X4).
            if (vm.switch_pending and !(capi.enabled and capi.awaitsRerun(vm))) vm.switchThreads();
            if (vm.done) |result| return .{ .done = result };
            if (vm.fuel == 0) return vm.limit(.fuel);
            if (vm.fuel <= floor) return .paused;
            // An answered call reruns first, or the code that ran between would take its answer.
            const rerun = vm.asking;
            vm.asking = false;
            if (!rerun and vm.preempt_slice != 0 and vm.fuel <= vm.preempt_at) vm.preempt();
            if (!rerun and vm.alarm_at != 0 and vm.fuel <= vm.alarm_at) vm.alarm();
            // A C call that grew the C heap collects between instructions, where C holds
            // nothing on its stack, and its finalizers run next.
            if (capi.enabled and !capi.awaitsRerun(vm) and capi.takePress(vm)) {
                gc.collect(vm);
                vm.collections += 1;
            }
            if (vm.final_len != 0 and !vm.unwinding and !rerun and
                !(capi.enabled and capi.awaitsRerun(vm))) vm.finalize();
            const outcome = if (vm.unwinding) blk: {
                const before = vm.fuel;
                vm.fuel -= 1;
                break :blk vm.unwind() catch |err| refund(vm, err, before);
            } else if (vm.tracing()) vm.traceStep() else blk: {
                // An alarm that could not ring yet retries after one instruction.
                const stop = @max(floor, @max(vm.preempt_at, vm.alarm_at));
                break :blk vm.hot(if (stop < vm.fuel) stop else vm.fuel - 1);
            };
            outcome catch |err| switch (err) {
                error.NeedGc => if (blk: {
                    vm.tail_frame = 0;
                    vm.throw_into = .none;
                    vm.throw_via = .none;
                    vm.repr_depth = 0;
                    // A C call that collected stored its result, so its instruction reruns.
                    if (capi.enabled and capi.rerun(vm)) break :blk false;
                    if (vm.asking) return .paused;
                    break :blk !vm.collect();
                }) {
                    // An unwind of the MemoryError that cannot allocate would raise it again
                    // at the same step with its fuel refunded, so the run would never end.
                    if (vm.unwinding and vm.roots.exc == vm.roots.memory_error) {
                        return vm.limit(.memory);
                    }
                    if (!vm.raiseMemory()) return vm.limit(.memory);
                },
                error.Raise => vm.beginUnwind(),
                error.TailCall => unreachable,
                error.Entered => {},
                error.Limit => return vm.limit(.fuel),
            };
        }
    }

    /// Swap the running thread for the one `thread_switch` named. A record is a list of four:
    /// the thread's innermost frame, its handled exception, its frame depth, and whether it
    /// ever ran. The stopping thread's call of `thread_switch` already pushed its None, so it
    /// resumes at the next instruction. A thread that never ran starts its prepared frame.
    /// No frame switches inside an instruction, so each thread keeps its own frame chain.
    fn switchThreads(vm: *Vm) void {
        vm.switch_pending = false;
        const save = coll.listItems(vm, vm.roots.switch_save.asRef());
        const load = coll.listItems(vm, vm.roots.switch_load.asRef());
        vm.roots.switch_save = .none;
        vm.roots.switch_load = .none;
        assert(save.len == 4);
        assert(load.len == 4);
        if (vm.unwinding or vm.done != null) return;
        save[0] = if (vm.roots.frame != 0) .ref(vm.roots.frame) else .none;
        if (vm.roots.frame != 0) vm.heap.header(vm.roots.frame).flags |= heap_mod.parked;
        save[1] = vm.roots.handled;
        save[2] = Value.small(vm.depth).?;
        save[3] = .true;
        const frame = load[0].asRef();
        assert(vm.heap.kind(frame) == .frame);
        vm.heap.header(frame).flags &= ~heap_mod.parked;
        vm.roots.frame = frame;
        vm.roots.handled = load[1];
        // The chain's own length, since a guest can write another depth into the record.
        vm.depth = 1;
        var back = vm.heap.field(frame, F.back).*;
        while (back != .none) : (back = vm.heap.field(back.asRef(), F.back).*) vm.depth += 1;
        assert(vm.depth <= max_depth);
        load[0] = .none;
        load[1] = .none;
    }

    /// Call the preemption function between two instructions, as a frame that drops its
    /// result, so the interrupted frame resumes where it stopped. Code of `_thread` itself
    /// runs uninterrupted, which keeps its locks atomic. A preemption that cannot allocate
    /// its frame waits for the next slice.
    fn preempt(vm: *Vm) void {
        vm.preempt_at = vm.fuel -| vm.preempt_slice;
        assert(vm.preempt_at < vm.fuel);
        if (vm.unwinding or vm.throw_into != .none or vm.roots.frame == 0) return;
        if (vm.depth + 2 >= max_depth) return;
        if (vm.heap.field(vm.roots.frame, F.globals).* == vm.roots.preempt_globals) return;
        _ = vm.interrupt(vm.roots.preempt_fn);
    }

    /// Call the alarm's function once, between two instructions, as a signal handler runs.
    /// An exception it raises unwinds through the interrupted frame. An alarm that cannot
    /// allocate its frame rings at the next instruction.
    fn alarm(vm: *Vm) void {
        if (vm.unwinding or vm.throw_into != .none or vm.roots.frame == 0) return;
        if (vm.depth + 2 >= max_depth) return;
        if (vm.interrupt(vm.roots.alarm_fn)) {
            vm.alarm_at = if (vm.alarm_every == 0) 0 else vm.fuel -| vm.alarm_every;
            if (vm.alarm_at == 0) vm.roots.alarm_fn = .none;
        }
    }

    /// Call the prelude's `_finalize`, which takes the queue and runs each finalizer, between
    /// two instructions. A call that cannot start waits for the next instruction.
    fn finalize(vm: *Vm) void {
        if (vm.finalizing or vm.throw_into != .none or vm.roots.frame == 0) return;
        if (vm.depth + 4 >= max_depth) return;
        const f = vm.preludeValue("_finalize") catch return;
        vm.finalizing = vm.interrupt(f);
    }

    /// Enter a call of `function()` that drops its result, and report whether it started.
    fn interrupt(vm: *Vm, function: Value) bool {
        const outcome = call_mod.prepare(vm, function, .empty, &.{}, .none) catch {
            // A tail call that never runs leaves no frame for a later one to enter.
            vm.tail_frame = 0;
            return false;
        };
        switch (outcome) {
            .frame => |f| vm.enter(f, .discard, 0),
            else => {},
        }
        return true;
    }

    fn limit(vm: *Vm, which: Limit) Stop {
        vm.done = .{ .status = 1, .limited = which };
        return .{ .done = vm.done.? };
    }

    /// Return `err` from an instruction that started with `before` units of fuel. An
    /// instruction that needs a collection runs again from its start, so it gets back the
    /// fuel it charged: fuel then counts the program's work alone, the same whatever the heap
    /// size and wherever collections fall.
    fn refund(vm: *Vm, err: Err, before: u64) Err {
        assert(vm.fuel <= before);
        if (err == error.NeedGc) vm.fuel = before;
        assert(vm.fuel <= before);
        return err;
    }

    /// Collect, and report whether the next attempt can succeed.
    fn collect(vm: *Vm) bool {
        const before = vm.heap.free();
        const before_limit = vm.heap.limit;
        const after_minor = vm.heap.minor;
        gc.collectFor(vm, vm.retry_after_gc or vm.gc_requested);
        vm.collections += 1;
        const after = vm.heap.free();
        // A retry that failed after a minor collection gets a full one at the same limit.
        if (vm.retry_after_gc and !after_minor) {
            // A retry that failed right after a collection needs more than the heap holds.
            if (after <= before + 64 or before_limit == vm.heap.bytes.len) {
                vm.retry_after_gc = false;
                return false;
            }
            // The retry freed its own partial result, so double the limit it failed at. Each
            // retry of one instruction then has twice the room, which bounds the retries.
            const doubled: u64 = @min(vm.heap.bytes.len, @as(u64, before_limit) * 2);
            vm.heap.limit = @intCast(@max(vm.heap.limit, doubled));
            assert(vm.heap.limit > before_limit);
            assert(vm.heap.limit <= vm.heap.bytes.len);
        }
        vm.retry_after_gc = true;
        return true;
    }

    fn raiseMemory(vm: *Vm) bool {
        if (vm.roots.memory_error == .none) return false;
        vm.retry_after_gc = false;
        vm.roots.exc = vm.roots.memory_error;
        vm.reraise = false;
        vm.beginUnwind();
        return true;
    }

    fn beginUnwind(vm: *Vm) void {
        vm.unwinding = true;
        vm.retry_after_gc = false;
    }

    /// The current frame's state in registers: its bytecode, values, constants and locals,
    /// with its program counter and stack pointer.
    /// The arena as 8-byte words. A cell offset is a multiple of 8, so `off >> 3` indexes the
    /// cell's first word. The hot loop reads cells through the accessors below instead of
    /// `Heap.values`, whose consistency assertions reload the heap's bounds after every store.
    /// They rely on the heap's invariant that a live reference names a whole cell in the arena.
    inline fn words(vm: *const Vm) [*]u64 {
        return @ptrCast(vm.heap.bytes.ptr);
    }

    /// The offset a reference names, for a value its field's invariant makes a reference.
    inline fn refOf(v: Value) u32 {
        return @truncate(@backingInt(v));
    }

    /// The header of the cell at `off`, an offset read from a live reference.
    inline fn cellHeader(vm: *const Vm, off: u32) *const heap_mod.Header {
        return @ptrCast(&vm.words()[off >> 3]);
    }

    /// The values of the traced cell at `off`. Indexing the slice checks its bounds.
    inline fn cellValues(vm: *const Vm, off: u32) []Value {
        const w = vm.words() + (off >> 3);
        const hd: *const heap_mod.Header = @ptrCast(w);
        const base: [*]Value = @ptrCast(w + @sizeOf(heap_mod.Header) / 8);
        return base[0 .. (hd.size >> 3) - @sizeOf(heap_mod.Header) / 8];
    }

    /// The items of the exact list at `off`, as `coll.listItems` reads them.
    inline fn listValues(vm: *const Vm, off: u32) []Value {
        const lv = vm.cellValues(off);
        const n: usize = @intCast(lv[coll.L.len].asSmall());
        if (n == 0) return &.{};
        return vm.cellValues(refOf(lv[coll.L.items]))[0..n];
    }

    /// The bytes of the raw cell at `off`.
    inline fn cellBytes(vm: *const Vm, off: u32) []const u8 {
        const w = vm.words() + (off >> 3);
        const r: *const heap_mod.Raw = @ptrCast(w);
        const base: [*]const u8 = @ptrCast(w + @sizeOf(heap_mod.Raw) / 8);
        return base[0..r.len];
    }

    /// The layout of a code object whose values are `cv`.
    inline fn codeLayout(vm: *const Vm, cv: []const Value) *const code.Layout {
        const w = vm.words() + (refOf(cv[C.layout]) >> 3);
        return @ptrCast(w + @sizeOf(heap_mod.Raw) / 8);
    }

    comptime {
        assert(@sizeOf(heap_mod.Header) % 8 == 0);
        assert(@sizeOf(heap_mod.Raw) % 8 == 0);
        assert(@alignOf(code.Layout) <= 8);
    }

    /// The registers of the frame that runs, `roots.frame`. They hold no offsets, since a
    /// local variable instruction indexes `vals` directly, so the loop keeps fewer values live.
    const Regs = struct {
        bytes: []const u8,
        vals: []Value,
        consts: []const Value,
        pc: u32,
        s: u32,

        inline fn load(vm: *Vm) Regs {
            const frame = vm.roots.frame;
            assert(frame != 0);
            const vals = vm.cellValues(frame);
            const cv = vm.cellValues(refOf(vals[F.code_]));
            var r = of(vm, cv, vals);
            r.pc = @intCast(vals[F.pc].asSmall());
            r.s = @intCast(vals[F.sp].asSmall());
            return r;
        }

        /// The registers of a frame that has not run, whose code has the values `cv`.
        inline fn of(vm: *Vm, cv: []const Value, vals: []Value) Regs {
            assert(cv.len == C.count);
            const lay = vm.codeLayout(cv);
            assert(lay.frame_size <= vals.len);
            return .{
                .bytes = vm.cellBytes(refOf(cv[C.bytecode])),
                .vals = vals,
                .consts = vm.cellValues(refOf(cv[C.consts])),
                .pc = 0,
                .s = lay.stack_base,
            };
        }

        /// The frame's code object.
        inline fn codeOff(r: *const Regs) u32 {
            return refOf(r.vals[F.code_]);
        }

        inline fn save(r: *const Regs, vm: *Vm) void {
            _ = vm;
            r.vals[F.pc] = Value.small(r.pc).?;
            r.vals[F.sp] = Value.small(r.s).?;
        }
    };

    /// Run instructions with the current frame's state in registers until the slice ends, the
    /// run ends, or an instruction fails. Instructions that touch only the frame run here.
    /// The rest run through `exec`, with the registers saved before and reloaded after when
    /// the frame changed. Each instruction charges the fuel `step` charges, so slices pause at
    /// the same instruction. Dispatch is threaded: every handler ends in its own jump to the
    /// next instruction's handler, which the labeled `switch` generates.
    fn hot(vm: *Vm, slice_floor: u64) Err!void {
        assert(vm.fuel > slice_floor);
        if (vm.throw_into != .none) return vm.step1();
        // A retry after a collection runs alone, so its success clears the retry flag.
        const retrying = vm.retry_after_gc;
        const floor = if (retrying) @max(slice_floor, vm.fuel - 1) else slice_floor;
        // The registers and the fuel stay in locals, which the compiler keeps in machine
        // registers. Each goes back to the Vm before an instruction runs through `exec` and
        // when the loop ends, so the slow path and the caller see the same state.
        // Above `fast_floor` the fuel covers the cost of any instruction, so a quick one needs
        // no check of its own. The last unit, when the slice may spend it, goes to `exec`,
        // which charges what a quick instruction charges.
        const fast_floor = @max(floor, max_cost - 1);
        var r = Regs.load(vm);
        var fuel = vm.fuel;
        while (true) {
            // The threaded loop runs quick instructions, and calls nothing on its own, so the
            // registers stay in machine registers. It leaves for `exec` and the slice's end.
            var arg: u32 = 0;
            const exit: u8 = sw: switch (fetch(&r, fuel, fast_floor, &arg)) {
                stop_code, slow_code => |o| break :sw o,
                inline else => |o| {
                    if (comptime o >= op_count) unreachable;
                    const op: Op = comptime @fromBackingInt(o);
                    if (comptime !hasQuick(op)) break :sw slow_code;
                    const charged = vm.quick(op, &r, arg);
                    if (charged == 0) break :sw if (comptime dunders(op)) dunder_code else slow_code;
                    assert(charged <= max_cost);
                    fuel -= charged;
                    if (comptime threaded) continue :sw fetch(&r, fuel, fast_floor, &arg);
                    break :sw next_code;
                },
            };
            if (exit == next_code) continue;
            if (exit == stop_code and fuel <= floor) break;
            const w = word(r.bytes, r.pc);
            const op: Op = @fromBackingInt(@as(u8, @truncate(w)));
            // The quick handlers stay small, so an operator's dunder entry, which a handler
            // that found no number leaves, and the frame entries of `quickFrame` run here, out
            // of line. Each charges what its handler would.
            const framed = exit == dunder_code or (exit == slow_code and frames(op));
            if (framed and @call(.never_inline, quickExit, .{ vm, &r, exit, w })) {
                fuel -= costOf(op);
                continue;
            }
            // A slice fused with the next instruction runs here too, which keeps a handler out
            // of the threaded loop. It runs only when the fuel covers both instructions, so
            // the slice ends where it ends when each runs alone. A `slow_code` exit leaves
            // more fuel than `fast_floor`.
            if (exit == slow_code and op == .build_slice and fuel > fast_floor + fused_slice_cost - 1) {
                const charged = vm.quickSlice(&r, @truncate(w >> 32));
                if (charged != 0) {
                    fuel -|= charged;
                    continue;
                }
            }
            // A `super()` call and the `load_method` after it run fused as well, under the
            // same rule.
            if (exit == slow_code and op == .call and fuel > fast_floor + fused_super_cost - 1) {
                if (vm.quickSuper(&r, @truncate(w >> 32))) {
                    fuel -= fused_super_cost;
                    continue;
                }
            }
            const frame = vm.roots.frame;
            r.save(vm);
            vm.fuel = fuel - 1;
            const written = vm.heap.written();
            vm.exec(frame, r.codeOff(), op, @truncate(w >> 32), r.pc, r.pc + code.inst_size) catch |err| {
                return refund(vm, err, fuel);
            };
            vm.chargeGrowth(written);
            fuel = vm.fuel;
            vm.retry_after_gc = false;
            if (vm.done != null or vm.unwinding or vm.throw_into != .none) return;
            if (vm.switch_pending or vm.trace_set) return;
            if (capi.enabled and capi.stopping(vm)) return;
            if (capi.enabled and capi.pressed(vm)) return;
            if (vm.roots.frame == frame) {
                r.pc = vm.frameInt(frame, F.pc);
                r.s = vm.frameInt(frame, F.sp);
            } else r = Regs.load(vm);
        }
        vm.fuel = fuel;
        r.save(vm);
        if (retrying) vm.retry_after_gc = false;
    }

    /// The dispatch codes beyond the opcodes: the slice ended, or the next instruction takes
    /// the slow path.
    const stop_code: u8 = 0xFF;
    const slow_code: u8 = 0xFE;
    /// The quick instruction finished and the loop dispatches the next from its top, as
    /// WebAssembly builds do instead of threading.
    const next_code: u8 = 0xFD;
    /// A binary operator or comparison found no numbers, so `quickDunderOf` tries it next.
    const dunder_code: u8 = 0xFC;

    /// Whether an instruction that `quick` declines may enter a Python class's method.
    fn dunders(op: Op) bool {
        return op == .binary_op or op == .inplace_op or op == .compare_op;
    }

    /// Run the instruction word `w` that left the threaded loop with `exit`: an operator's
    /// dunder entry or one of `quickFrame`. Returns false and changes nothing otherwise.
    fn quickExit(vm: *Vm, r: *Regs, exit: u8, w: u64) bool {
        assert(exit == dunder_code or exit == slow_code);
        const op: Op = @fromBackingInt(@as(u8, @truncate(w)));
        const arg: u32 = @truncate(w >> 32);
        if (exit == dunder_code) return vm.quickDunderOf(r, op, arg);
        return vm.quickFrame(r, op, arg);
    }

    /// `quickDunder` for the instruction `op` with operand `arg` at the program counter.
    fn quickDunderOf(vm: *Vm, r: *Regs, op: Op, arg: u32) bool {
        assert(dunders(op));
        const next = r.pc + code.inst_size;
        return switch (op) {
            .binary_op => vm.quickDunder(r, .binary_op, arg, next),
            .inplace_op => vm.quickDunder(r, .inplace_op, arg, next),
            .compare_op => vm.quickDunder(r, .compare_op, arg, next),
            else => unreachable,
        };
    }

    /// Whether each handler dispatches the next instruction itself. Threading suits native
    /// branch predictors, while in WebAssembly every dispatch site is a 256-entry `br_table`,
    /// so a Wasm build dispatches from one site, which keeps its module small.
    const threaded = !@import("builtin").cpu.arch.isWasm();

    /// How a quick handler calls its larger helpers: inlined where dispatch is threaded, and
    /// called once from each handler in WebAssembly, where the handlers' copies cost bytes.
    const hot_call: std.builtin.CallModifier = if (threaded) .always_inline else .auto;
    const op_count = @typeInfo(Op).@"enum".field_names.len;

    comptime {
        assert(op_count < dunder_code);
    }

    /// The instruction word at `pc`.
    inline fn word(bytes: []const u8, pc: u32) u64 {
        assert(pc % code.inst_size == 0);
        return std.mem.readInt(u64, bytes[pc..][0..code.inst_size], .little);
    }

    /// The dispatch code of the instruction at the program counter, with its operand in `arg`,
    /// or `stop_code` when the fuel fell to `floor`.
    inline fn fetch(r: *const Regs, fuel: u64, floor: u64, arg: *u32) u8 {
        if (fuel <= floor) return stop_code;
        const w = word(r.bytes, r.pc);
        arg.* = @truncate(w >> 32);
        return @truncate(w);
    }

    /// The fuel an instruction charges when it runs in the loop.
    fn costOf(op: Op) u64 {
        return switch (op) {
            .binary_op, .inplace_op, .compare_op, .for_iter, .binary_subscr, .store_subscr, .load_attr, .store_attr => 2,
            // The slow path charges one unit in the loop and one in `ops.unary` or
            // `ops.contains`.
            .unary_op, .contains_op => 2,
            else => 1,
        };
    }

    /// The most fuel any instruction charges in the loop.
    const max_cost: u64 = blk: {
        var most: u64 = 0;
        for (std.enums.values(Op)) |op| most = @max(most, costOf(op));
        break :blk most;
    };

    /// Whether `quick` handles some cases of the instruction.
    fn hasQuick(op: Op) bool {
        return switch (op) {
            .nop, .pop_top, .copy, .swap, .load_const, .load_fast, .store_fast, .load_deref, .store_deref, .jump, .store_attr, .load_attr, .load_name, .store_name, .store_global, .load_global, .pop_jump_if_false, .pop_jump_if_true, .pop_jump_if_none, .pop_jump_if_not_none, .is_op, .contains_op, .binary_op, .inplace_op, .compare_op, .unary_op, .binary_subscr, .store_subscr, .build_tuple, .unpack_sequence, .for_iter, .list_append, .call, .call_method, .return_value, .return_const, .load_method => true,
            else => false,
        };
    }

    /// Run one instruction that `hasQuick` names and return the fuel it charges, or return 0
    /// and change nothing, which leaves it to `exec`. A call and a return move the registers
    /// to the other frame.
    inline fn quick(vm: *Vm, comptime op: Op, r: *Regs, arg: u32) u8 {
        const next = r.pc + code.inst_size;
        const cost: u8 = comptime @intCast(costOf(op));
        switch (op) {
            .call, .call_method => return vm.quickCall(r, arg, op == .call_method, next),
            .return_value => return if (vm.quickReturn(r, r.vals[r.s - 1])) cost else 0,
            .return_const => return if (vm.quickReturn(r, r.consts[arg])) cost else 0,
            .load_method => {
                const charged = @call(hot_call, quickMethod, .{ vm, r });
                if (charged != 0) r.pc = next;
                return charged;
            },
            else => {
                r.pc = vm.quickOp(r, op, arg, next) orelse return 0;
                return cost;
            },
        }
    }

    /// One instruction that touches only the current frame, or null to leave it to `exec`.
    /// Returns the next program counter.
    inline fn quickOp(vm: *Vm, r: *Regs, comptime op: Op, arg: u32, next: u32) ?u32 {
        const vals = r.vals;
        switch (op) {
            .nop => {},
            .pop_top => r.s -= 1,
            .copy => {
                vals[r.s] = vals[r.s - arg];
                r.s += 1;
            },
            .swap => std.mem.swap(Value, &vals[r.s - 1], &vals[r.s - arg]),
            .list_append => if (!vm.quickAppend(r, arg)) return null,
            .load_const => {
                vals[r.s] = r.consts[arg];
                r.s += 1;
            },
            .load_deref => {
                const cell = vals[arg];
                if (!cell.isRef()) return null;
                const v = vm.cellValues(refOf(cell))[0];
                if (v == .empty) return null;
                vals[r.s] = v;
                r.s += 1;
            },
            .store_deref => {
                const cell = vals[arg];
                if (!cell.isRef()) return null;
                r.s -= 1;
                vm.cellValues(refOf(cell))[0] = vals[r.s];
            },
            .load_fast => {
                const v = vals[arg];
                if (v == .empty) return null;
                vals[r.s] = v;
                r.s += 1;
            },
            .store_fast => {
                r.s -= 1;
                vals[arg] = vals[r.s];
            },
            .jump => return arg,
            .store_attr => {
                const slot = @call(hot_call, cachedStore, .{ vm, vals[r.s - 1], r.codeOff(), r.pc }) orelse return null;
                slot.* = vals[r.s - 2];
                r.s -= 2;
            },
            .load_attr => {
                const v = @call(hot_call, cachedAttr, .{ vm, vals[r.s - 1], r.codeOff(), r.pc }) orelse return null;
                vals[r.s - 1] = v;
            },
            .load_name => {
                if (!namesAreGlobalsIn(vals)) return null;
                vals[r.s] = @call(hot_call, cachedGlobal, .{ vm, refOf(vals[F.globals]), r.codeOff(), r.pc }) orelse return null;
                r.s += 1;
            },
            .store_name, .store_global => {
                if (op == .store_name and !namesAreGlobalsIn(vals)) return null;
                const slot = @call(hot_call, cachedSlot, .{ vm, refOf(vals[F.globals]), r.codeOff(), r.pc }) orelse return null;
                r.s -= 1;
                slot.* = vals[r.s];
            },
            .load_global => {
                vals[r.s] = @call(hot_call, cachedGlobal, .{ vm, refOf(vals[F.globals]), r.codeOff(), r.pc }) orelse return null;
                r.s += 1;
            },
            .pop_jump_if_false, .pop_jump_if_true => {
                const truth = num_fast.truth(vals[r.s - 1]) orelse return null;
                r.s -= 1;
                if (truth == (op == .pop_jump_if_true)) return arg;
            },
            .pop_jump_if_none => {
                r.s -= 1;
                if (vals[r.s] == .none) return arg;
            },
            .pop_jump_if_not_none => {
                r.s -= 1;
                if (vals[r.s] != .none) return arg;
            },
            .is_op => {
                const a = vals[r.s - 2];
                const b = vals[r.s - 1];
                if (!quickIdentity(a) or !quickIdentity(b)) return null;
                r.s -= 1;
                vals[r.s - 1] = .boolean((a == b) != (arg == 1));
            },
            .binary_op, .inplace_op => {
                const o: code.BinOp = @fromBackingInt(@as(u8, @intCast(arg)));
                const v = @call(hot_call, num_fast.binary, .{ o, vals[r.s - 2], vals[r.s - 1] }) orelse return null;
                r.s -= 1;
                vals[r.s - 1] = v;
            },
            .compare_op => {
                const o: code.CmpOp = @fromBackingInt(@as(u8, @intCast(arg)));
                const v = @call(hot_call, num_fast.compare, .{ o, vals[r.s - 2], vals[r.s - 1] }) orelse return null;
                r.s -= 1;
                vals[r.s - 1] = v;
            },
            .unary_op => {
                const o: code.UnaryOp = @fromBackingInt(@as(u8, @intCast(arg)));
                vals[r.s - 1] = @call(hot_call, num_fast.unary, .{ o, vals[r.s - 1] }) orelse return null;
            },
            .contains_op => {
                const found = vm.quickContains(vals[r.s - 1], vals[r.s - 2]) orelse return null;
                r.s -= 1;
                vals[r.s - 1] = .boolean(found != (arg == 1));
            },
            .binary_subscr => {
                const o = vals[r.s - 2];
                const k = vals[r.s - 1];
                const v = if (vm.quickItems(o, true)) |items| blk: {
                    const at = quickIndex(k, items.len) orelse return null;
                    break :blk items[at];
                } else (vm.quickDictSlot(o, k, false) orelse return null).*;
                r.s -= 1;
                vals[r.s - 1] = v;
            },
            .store_subscr => {
                const o = vals[r.s - 2];
                const k = vals[r.s - 1];
                const slot = if (vm.quickItems(o, false)) |items| blk: {
                    const at = quickIndex(k, items.len) orelse return null;
                    break :blk &items[at];
                } else vm.quickDictSlot(o, k, true) orelse return null;
                slot.* = vals[r.s - 3];
                r.s -= 3;
            },
            .build_tuple => {
                if (arg == 0) return null;
                const size: u32 = @sizeOf(heap_mod.Header) + arg * 8;
                if (size >= free_pass) return null;
                const t = vm.heap.tryBump(.tuple, vm.class(.tuple), size) orelse return null;
                copyValues(vm.cellValues(t), vals[r.s - arg .. r.s]);
                r.s -= arg - 1;
                vals[r.s - 1] = makeRef(t);
            },
            .unpack_sequence => {
                // The items replace the sequence, the first on top, as `unpack` pushes them.
                const items = vm.quickItems(vals[r.s - 1], true) orelse return null;
                if (items.len != arg) return null;
                r.s -= 1;
                for (0..arg) |i| vals[r.s + i] = items[arg - 1 - i];
                r.s += arg;
            },
            .for_iter => {
                const v = vm.quickNext(vals[r.s - 1]) orelse return null;
                if (v == .empty) {
                    r.s -= 1;
                    return arg;
                }
                vals[r.s] = v;
                r.s += 1;
            },
            else => return null,
        }
        return next;
    }

    /// Whether a set or dict finds `k` with no Python and no charge for its length: a small int
    /// or a str below the length from which `ops.hashOf` and `ops.eqNative` charge.
    inline fn isQuickKey(vm: *const Vm, k: Value) bool {
        if (k.isSmall()) return true;
        if (!k.isRef() or vm.cellHeader(refOf(k)).kind != .str) return false;
        return vm.heap.str(refOf(k)).len < free_pass;
    }

    /// Whether an exact set, frozenset or dict holds `item`, a small int or an exact str, as
    /// `seq.nativeContains` probes it, or null for the slow path: another container or item,
    /// a set with keys that compare in Python, or a dict probe that met such a key. Neither
    /// item's hash runs Python, so a probe that fails changed nothing the slow path reads.
    fn quickContains(vm: *Vm, container: Value, item: Value) ?bool {
        if (!container.isRef()) return null;
        if (!vm.isQuickKey(item)) return null;
        const off = refOf(container);
        const cls = vm.cellHeader(off).cls;
        const is_set = cls == vm.class(.set) or cls == vm.class(.frozenset);
        if (!is_set and cls != vm.class(.dict)) return null;
        const hash = (ops.hashOf(vm, item) catch return null).?;
        if (is_set) {
            if (coll.setPythonKeys(vm, off)) return null;
            return (coll.setFind(vm, off, item, hash) catch return null) != null;
        }
        vm.eq_deferred = false;
        const found = (coll.dictGetHashed(vm, off, item, hash) catch return null) != null;
        if (!found and vm.eq_deferred) return null;
        return found;
    }

    /// The value slot of the key `k`, a small int or an exact str, in the exact dict `d`, as
    /// `seq.nativeGetItem` and `seq.nativeSetItem` find it, or null for the slow path: another
    /// object or key, a missing key, or for a store a class's dict, whose changes the class
    /// lookups track.
    fn quickDictSlot(vm: *Vm, d: Value, k: Value, store: bool) ?*Value {
        if (!d.isRef()) return null;
        if (!vm.isQuickKey(k)) return null;
        const off = refOf(d);
        const hd = vm.cellHeader(off);
        if (hd.cls != vm.class(.dict)) return null;
        if (store and hd.flags & heap_mod.class_dict != 0) return null;
        const hash = (ops.hashOf(vm, k) catch return null).?;
        return coll.dictValueSlot(vm, off, k, hash);
    }

    /// The items of an exact list, or of an exact tuple when `tuples` holds, for a subscript
    /// that needs no `__getitem__` or `__setitem__` lookup. Subclasses take the slow path.
    fn quickItems(vm: *Vm, o: Value, tuples: bool) ?[]Value {
        if (!o.isRef()) return null;
        const off = refOf(o);
        const cls = vm.cellHeader(off).cls;
        if (cls == vm.class(.list)) return vm.listValues(off);
        if (tuples and cls == vm.class(.tuple)) return vm.cellValues(off);
        return null;
    }

    /// A small int index into `n` items, counted from the end when negative, or null when it
    /// is out of range or not a small int, which leaves the IndexError to the slow path.
    fn quickIndex(k: Value, n: usize) ?usize {
        if (!k.isSmall()) return null;
        const i = k.asSmall();
        const len: i64 = @intCast(n);
        const at = if (i < 0) i + len else i;
        if (at < 0 or at >= len) return null;
        assert(at < len);
        return @intCast(at);
    }

    /// A `list_append` whose list has room for the item, run as `coll.listAppend` runs it
    /// without growing, or false to leave it to `exec`. The compiler emits it only on a list
    /// that `build_list` made, for a comprehension, a display or call arguments, which lies
    /// `arg` values below the item.
    fn quickAppend(vm: *Vm, r: *Regs, arg: u32) bool {
        assert(r.s >= arg + 2);
        const lv = vm.cellValues(refOf(r.vals[r.s - 1 - arg]));
        const items = lv[coll.L.items];
        if (items == .none) return false;
        const arr = vm.cellValues(refOf(items));
        const n: u32 = @intCast(lv[coll.L.len].asSmall());
        if (n >= arr.len) return false;
        arr[n] = r.vals[r.s - 1];
        lv[coll.L.len] = num_fast.makeSmall(n + 1).?;
        r.s -= 1;
        return true;
    }

    /// The fuel of a `build_slice` that `quickSlice` runs with the subscript after it: one
    /// unit for the slice, and two for the subscript, as `exec` and `ops` charge them.
    const fused_slice_cost: u8 = 3;

    /// The fuel of a zero-argument `super()` call, one unit in the loop and one for each of
    /// `super.__new__` and `super.__init__`, and of the `load_method` after it, one unit in
    /// the loop and the one `loadMethod` charges for a super method.
    const fused_super_cost: u8 = 5;

    /// A zero-argument `super()` call whose next instruction is a `load_method` of a method
    /// function, run as both instructions with no super object: the function and the frame's
    /// first argument replace the call, as `loadMethod` pushes them through `superMethod`.
    /// It finds the class and the receiver as `super.__new__` does, and the function as
    /// `superFind` does. Returns false and changes nothing for anything else, such as a first
    /// argument in a cell, a class receiver, or an attribute that is not a method function.
    fn quickSuper(vm: *Vm, r: *Regs, argc: u32) bool {
        if (argc != 0 or r.vals[r.s - 1] != makeRef(vm.class(.super))) return false;
        const w = word(r.bytes, r.pc + code.inst_size);
        if (@as(u8, @truncate(w)) != @backingInt(Op.load_method)) return false;
        const c = r.codeOff();
        const cv = vm.cellValues(c);
        const lay = vm.codeLayout(cv);
        if (lay.argcount == 0 or lay.ncells != 0) return false;
        const obj = r.vals[lay.locals_base];
        if (obj == .empty or object.isClass(vm, obj)) return false;
        const free = vm.tupleValues(refOf(cv[C.freevars]));
        const class_value = for (free, 0..) |name_value, i| {
            if (!std.mem.eql(u8, text.slice(vm, name_value), "__class__")) continue;
            const cell = r.vals[lay.cells_base + i];
            if (!cell.isRef()) return false;
            break vm.cellValues(refOf(cell))[0];
        } else return false;
        if (!object.isClass(vm, class_value) or !object.isInstance(vm, obj, refOf(class_value))) return false;
        const key = vm.nameAt(c, @truncate(w >> 32));
        if (std.mem.eql(u8, text.slice(vm, key), "__class__")) return false;
        const order = object.mro(vm, object.classOf(vm, obj));
        const at = std.mem.indexOfScalar(Value, order, class_value) orelse order.len;
        const found = for (order[@min(at + 1, order.len)..]) |base| {
            const d = vm.cellValues(refOf(base))[K.dict];
            if (coll.dictGet(vm, refOf(d), key) catch return false) |v| break v;
        } else return false;
        if (!found.isRef() or vm.cellHeader(refOf(found)).kind != .function) return false;
        if (vm.cellHeader(refOf(found)).flags & heap_mod.unbound != 0) return false;
        r.vals[r.s - 1] = found;
        r.vals[r.s] = obj;
        r.s += 1;
        r.pc += 2 * code.inst_size;
        return true;
    }

    /// A `build_slice` whose next instruction reads a slice of an exact list or tuple, or
    /// assigns an exact list or tuple to a slice of an exact list, run as both instructions
    /// with no slice object. Returns the fuel both charge, with the bytes that `exec` allocates
    /// for them, or 0 to leave both to `exec`, which also takes bounds other than small ints
    /// and None, a zero step, aliasing and growth.
    fn quickSlice(vm: *Vm, r: *Regs, argc: u32) u64 {
        assert(argc == 2 or argc == 3);
        const after = r.pc + code.inst_size;
        if (after + code.inst_size > r.bytes.len) return 0;
        const next_op = r.bytes[after];
        const parts = r.vals[r.s - argc .. r.s];
        const bounds = quickBounds(parts) orelse return 0;
        var allocated: u64 = 0;
        if (next_op == @backingInt(Op.binary_subscr)) {
            const written = vm.heap.written();
            const out = vm.quickSliceGet(r.vals[r.s - argc - 1], bounds) orelse return 0;
            allocated = vm.heap.written() - written;
            r.s -= argc;
            r.vals[r.s - 1] = out;
        } else if (next_op == @backingInt(Op.store_subscr)) {
            const target = r.vals[r.s - argc - 1];
            const count = vm.quickSliceSet(target, r.vals[r.s - argc - 2], bounds) orelse return 0;
            // `seq.listSetSlice` copies the items to a tuple first.
            if (count != 0) allocated = @sizeOf(heap_mod.Header) + @as(u64, count) * @sizeOf(Value);
            r.s -= argc + 2;
        } else return 0;
        r.pc = after + code.inst_size;
        return fused_slice_cost + growthCost(allocated);
    }

    /// The bounds of a slice whose start, stop and step are small ints or None.
    const SliceBounds = struct { start: ?i64, stop: ?i64, step: i64 };

    /// The bounds `parts` hold, or null when one is neither a small int nor None, or the step
    /// is 0. A small int lies within the range `seq.sliceBound` clamps to, so it needs no clamp.
    fn quickBounds(parts: []const Value) ?SliceBounds {
        assert(parts.len >= 2);
        assert(parts.len <= 3);
        var out: [3]?i64 = .{ null, null, null };
        for (parts, 0..) |p, i| {
            if (p == .none) continue;
            if (!p.isSmall()) return null;
            out[i] = p.asSmall();
        }
        const by = out[2] orelse 1;
        if (by == 0) return null;
        return .{ .start = out[0], .stop = out[1], .step = by };
    }

    /// `o[slice]` for an exact list or tuple, as `seq.nativeGetItem` builds it, or null for
    /// another receiver or a heap that needs a collection.
    fn quickSliceGet(vm: *Vm, o: Value, b: SliceBounds) ?Value {
        if (!o.isRef()) return null;
        const off = refOf(o);
        const cls = vm.cellHeader(off).cls;
        const is_list = cls == vm.class(.list);
        if (!is_list and cls != vm.class(.tuple)) return null;
        const src = if (is_list) vm.listValues(off) else vm.tupleValues(off);
        const range = seq_mod.adjustIndices(b.start, b.stop, b.step, src.len);
        const n: u32 = @intCast(range.len);
        if (!is_list) {
            // A whole exact tuple is itself, and an empty one is shared, as the slow path has it.
            if (range.step == 1 and range.len == src.len) return o;
            if (n == 0) return null;
        }
        const saved_top = vm.heap.top;
        const kind: heap_mod.Kind = if (is_list) .array else .tuple;
        // A list's array takes the room `seq.sliceSeq` reserves, so a later append fits as
        // it fits there.
        const capacity = if (is_list) coll.grownCapacity(n) else n;
        if (capacity < n) return null;
        const items: Value = if (n == 0) .none else blk: {
            const a = vm.heap.allocValues(kind, if (is_list) 0 else cls, capacity, .none) catch return null;
            break :blk makeRef(a);
        };
        if (n != 0) {
            const dst = vm.cellValues(refOf(items));
            var at = range.start;
            for (dst[0..n]) |*d| {
                d.* = src[@intCast(at)];
                at += range.step;
            }
        }
        if (!is_list) return items;
        const l = vm.heap.allocValues(.list, cls, 2, .none) catch {
            vm.heap.top = saved_top;
            return null;
        };
        const lv = vm.cellValues(l);
        lv[coll.L.len] = num_fast.makeSmall(n).?;
        lv[coll.L.items] = items;
        return makeRef(l);
    }

    /// `l[slice] = v` for an exact list `l` and an exact list or tuple `v` that is not `l`,
    /// as `seq.listSetSlice` assigns it, when the list's array holds the result. Returns the
    /// count of items in `v`, or null and changes nothing otherwise, which leaves growth and
    /// errors to the slow path.
    fn quickSliceSet(vm: *Vm, l: Value, v: Value, b: SliceBounds) ?u32 {
        if (!l.isRef() or !v.isRef() or l == v) return null;
        const lo = refOf(l);
        if (vm.cellHeader(lo).cls != vm.class(.list)) return null;
        const vo = refOf(v);
        const vcls = vm.cellHeader(vo).cls;
        if (vcls != vm.class(.list) and vcls != vm.class(.tuple)) return null;
        const src = if (vcls == vm.class(.list)) vm.listValues(vo) else vm.tupleValues(vo);
        const lv = vm.cellValues(lo);
        const n: u32 = @intCast(lv[coll.L.len].asSmall());
        const range = seq_mod.adjustIndices(b.start, b.stop, b.step, n);
        const m: u32 = @intCast(src.len);
        if (m == 0 and n == 0) return m;
        if (lv[coll.L.items] == .none) return null;
        const arr = vm.cellValues(refOf(lv[coll.L.items]));
        // Two lists never share an array, so `src` and `arr` do not overlap.
        assert(src.len == 0 or src.ptr != arr.ptr);
        if (range.step != 1) {
            if (m != range.len) return null;
            var at = range.start;
            for (src) |x| {
                arr[@intCast(at)] = x;
                at += range.step;
            }
            return m;
        }
        const lo_at: u32 = @intCast(range.start);
        const hi_at: u32 = @intCast(@max(range.start, range.stop));
        const new_len = n - (hi_at - lo_at) + m;
        if (new_len > arr.len) return null;
        if (m > hi_at - lo_at) {
            std.mem.copyBackwards(Value, arr[lo_at + m .. new_len], arr[hi_at..n]);
        } else if (m < hi_at - lo_at) @memmove(arr[lo_at + m .. new_len], arr[hi_at..n]);
        @memcpy(arr[lo_at .. lo_at + m], src);
        if (new_len < n) @memset(arr[new_len..n], .none);
        lv[coll.L.len] = num_fast.makeSmall(new_len).?;
        return m;
    }

    /// Enter a plain function called with at most its positional parameters, or a plain
    /// class, or return 0 and change nothing. `call_method` keeps the receiver beside the
    /// arguments, so both forms pass one contiguous slice. Returns the fuel charged.
    fn quickCall(vm: *Vm, r: *Regs, argc: u32, method: bool, next: u32) u8 {
        const base = r.s - argc - 1 - @intFromBool(method);
        const callee = r.vals[base];
        if (!callee.isRef() or vm.depth >= vm.recursion_limit) return 0;
        const first = if (method and r.vals[base + 1] == .empty) base + 2 else base + 1;
        switch (vm.cellHeader(refOf(callee)).kind) {
            .function => {
                const site: CallSite = .{ .base = base, .next = next, .args = r.vals[first..r.s] };
                return if (vm.quickEnter(r, refOf(callee), site)) 1 else 0;
            },
            .class => {
                if (method) return 0;
                // `type(x)` pushes the class of `x`, as `call.callClassInner` answers it
                // before any lookup, and charges the instruction's unit alone.
                if (argc == 1 and refOf(callee) == vm.class(.type)) {
                    r.vals[base] = makeRef(object.classOf(vm, r.vals[base + 1]));
                    r.s = base + 1;
                    r.pc = next;
                    return 1;
                }
                return vm.quickNew(r, base, next);
            },
            .native => {
                // `len(x)` of a builtin container pushes its length, as the native computes
                // it, and charges the instruction's unit and the native's.
                if (argc != 1 or first + 1 != r.s) return 0;
                const nv = vm.cellValues(refOf(callee));
                if (nv[1] != .empty or !natives.isLen(@intCast(num_fast.smallOf(nv[0]).?))) return 0;
                const n = ops.len(vm, r.vals[first]) orelse return 0;
                r.vals[base] = Value.small(n) orelse return 0;
                r.s = base + 1;
                r.pc = next;
                return 2;
            },
            else => return 0,
        }
    }

    /// A call of a plain class whose `__new__` is `object.__new__` and whose `__init__` is a
    /// Python function, as `call.callClassInner` runs it: the new instance replaces the class
    /// on the stack, so it and the arguments form `__init__`'s positional arguments. Returns
    /// 2, one unit for the call and one for `object.__new__`, as the slow path's
    /// `natives.call` charges, or 0 to leave the call to `exec`.
    fn quickNew(vm: *Vm, r: *Regs, base: u32, next: u32) u8 {
        const cls = refOf(r.vals[base]);
        const c = r.codeOff();
        const site = vm.newSite(c, r.pc);
        const hit = site.epoch == vm.attr_epoch and site.code == c and site.pc == r.pc;
        const cached: ?Value = if (hit and site.cls == cls) site.init else null;
        const init = cached orelse vm.newInit(cls, c, r.pc) orelse return 0;
        assert(init.isRef());
        // A class's own class changes without a class dict change, so a hit checks it again.
        if (vm.cellHeader(cls).cls != vm.class(.type)) return 0;
        const saved_top = vm.heap.top;
        const instance = object.newInstance(vm, cls) catch return 0;
        r.vals[base] = instance;
        const small = vm.cellValues(refOf(instance)).len <= quick_values;
        const at: CallSite = .{ .base = base, .next = next, .args = r.vals[base..r.s] };
        if (!small or !vm.quickEnter(r, refOf(init), at)) {
            vm.heap.top = saved_top;
            r.vals[base] = .ref(cls);
            return 0;
        }
        // The frame returns its instance, as `call.callClassInner` marks an `__init__` frame.
        r.vals[F.mode] = comptime Value.small(@backingInt(Mode.init)).?;
        r.vals[F.extra] = instance;
        return 2;
    }

    fn newSite(vm: *Vm, c: u32, pc: u32) *NewSite {
        return findWay(&vm.new_sites, c, pc);
    }

    /// The `__init__` of `cls` when `quickNew` may call the class: a plain class of `type`
    /// with instance layout, `object.__new__` and a Python `__init__`. Remembers the class
    /// for the call site at `pc`. The lookups run no Python, so the epoch read first holds.
    fn newInit(vm: *Vm, cls: u32, c: u32, pc: u32) ?Value {
        const epoch = vm.attr_epoch;
        if (cls == vm.class(.type) or vm.cellHeader(cls).cls != vm.class(.type)) return null;
        const lay = object.layout(vm, cls);
        if (object.layoutKind(vm, cls) != .instance or lay & abstract_class != 0) return null;
        const new0 = object.lookupClass(vm, cls, vm.name(.__new__)) catch return null;
        const new1 = new0 orelse return null;
        if (!new1.isRef()) return null;
        const static = vm.cellHeader(refOf(new1)).kind == .staticmethod;
        const new = if (static) vm.cellValues(refOf(new1))[0] else new1;
        if (!new.isRef() or vm.cellHeader(refOf(new)).kind != .native) return null;
        const index = num_fast.smallOf(vm.cellValues(refOf(new))[0]) orelse return null;
        if (!natives.isObjectNew(@intCast(index))) return null;
        const init0 = object.lookupClass(vm, cls, vm.name(.__init__)) catch return null;
        const init = init0 orelse return null;
        if (!init.isRef() or vm.cellHeader(refOf(init)).kind != .function) return null;
        if (vm.attr_epoch != epoch) return init;
        claimWay(&vm.new_sites, c, pc).* = .{ .epoch = epoch, .code = c, .pc = pc, .cls = cls, .init = init };
        return init;
    }

    /// A quick call: the caller's stack drops to `base`, the callee takes `args`, which lie
    /// above `base` or outside the stack, and the caller resumes at `next`.
    const CallSite = struct { base: u32, next: u32, args: []const Value };

    /// Enter function `func` with the arguments of `site`, which leaves the caller's stack at
    /// `site.base`, or return false and change nothing.
    fn quickEnter(vm: *Vm, r: *Regs, func: u32, site: CallSite) bool {
        assert(site.base <= r.s);
        const args = site.args;
        const nargs: u32 = @intCast(args.len);
        const fv = vm.cellValues(func);
        // A `__code__` assignment stores any value, so the kind of the code is checked.
        const code_value = fv[Fn.code_];
        if (!code_value.isRef() or vm.cellHeader(refOf(code_value)).kind != .code) return false;
        const c = refOf(code_value);
        const cv = vm.cellValues(c);
        const lay = vm.codeLayout(cv);
        if (lay.frame_size > quick_values) return false;
        const slow = code.flags.varargs | code.flags.varkeywords | code.flags.generator |
            code.flags.coroutine | code.flags.async_generator;
        if (lay.flags & slow != 0 or lay.kwonly != 0 or nargs > lay.argcount) return false;
        const defaults = vm.quickDefaults(fv[Fn.defaults], lay.argcount - nargs) orelse return false;
        // Cells come first, so a failed frame allocation drops them with it.
        const saved_top = vm.heap.top;
        var cells: [max_quick_cells]u32 = undefined;
        if (lay.ncells > cells.len) return false;
        for (cells[0..lay.ncells]) |*cell| cell.* = vm.heap.allocValues(.cell, vm.class(.cell), 1, .empty) catch {
            vm.heap.top = saved_top;
            return false;
        };
        const frame = vm.pushFrame(c, lay, fv[Fn.globals], args, defaults) orelse {
            vm.heap.top = saved_top;
            return false;
        };
        const v = vm.cellValues(frame);
        if (lay.ncells != 0) vm.quickCells(cv, v, lay, cells[0..lay.ncells]);
        const closure = fv[Fn.closure];
        if (closure != .none) {
            const free = vm.tupleValues(refOf(closure));
            @memcpy(v[lay.cells_base + lay.ncells ..][0..free.len], free);
        }
        r.pc = site.next;
        r.s = site.base;
        r.save(vm);
        // As `enter` links a call frame, with no generator exception to deliver.
        assert(vm.throw_into == .none);
        v[F.back] = makeRef(vm.roots.frame);
        vm.roots.frame = frame;
        vm.depth += 1;
        r.* = Regs.of(vm, cv, v);
        return true;
    }

    /// A binary operator, inplace operator or comparison on two instances of one Python
    /// class, entered as `ops.binaryFirst` and `ops.compareFirst` enter it when the method
    /// they call first is a plain function: the method's own frame in mode `first`, above the
    /// operands it leaves on the stack. Returns false and changes nothing otherwise.
    fn quickDunder(vm: *Vm, r: *Regs, comptime op: Op, arg: u32, next: u32) bool {
        assert(op == .binary_op or op == .inplace_op or op == .compare_op);
        const a = r.vals[r.s - 2];
        const b = r.vals[r.s - 1];
        if (!a.isRef() or !b.isRef() or vm.depth >= max_depth) return false;
        const cls = vm.cellHeader(refOf(a)).cls;
        if (vm.cellHeader(refOf(a)).kind != .instance or vm.cellHeader(refOf(b)).cls != cls) return false;
        if (object.isBuiltinClass(vm, cls)) return false;
        const o: u8 = @intCast(arg);
        const f, const first = if (op == .compare_op) blk: {
            const names = ops.cmp_names[o];
            const f = vm.plainMethod(cls, vm.name(names[0])) orelse return false;
            break :blk .{ f, ops.firstArg(true, o, false, 2) };
        } else blk: {
            const names = ops.bin_names[o];
            // An inplace method comes first, and a class without one takes stage 3 as well.
            const fi = if (op == .inplace_op) vm.classAttr(cls, names[2]) orelse return false else Value.none;
            if (fi != .none) {
                if (!fi.isRef() or vm.cellHeader(refOf(fi)).kind != .function) return false;
                break :blk .{ fi, ops.firstArg(false, o, true, 1) };
            }
            const key = vm.staticName(names[0]) catch return false;
            const f = vm.plainMethod(cls, key) orelse return false;
            break :blk .{ f, ops.firstArg(false, o, op == .inplace_op, 3) };
        };
        const args = [2]Value{ a, b };
        const site: CallSite = .{ .base = r.s, .next = next, .args = &args };
        if (!vm.quickEnter(r, refOf(f), site)) return false;
        r.vals[F.mode] = comptime Value.small(@backingInt(Mode.first)).?;
        r.vals[F.arg] = Value.small(first).?;
        return true;
    }

    /// The class attribute `name` of `cls`, `.none` when the class lacks it or holds None, as
    /// `ops.usable` reads it, or null when the lookup fails.
    fn classAttr(vm: *Vm, cls: u32, name_text: []const u8) ?Value {
        const key = vm.staticName(name_text) catch return null;
        const found = object.lookupClass(vm, cls, key) catch return null;
        return found orelse .none;
    }

    /// The class attribute `key` of `cls` when it is a plain function, else null.
    fn plainMethod(vm: *Vm, cls: u32, key: Value) ?Value {
        const f = (object.lookupClass(vm, cls, key) catch return null) orelse return null;
        if (!f.isRef() or vm.cellHeader(refOf(f)).kind != .function) return null;
        assert(f != .none);
        return f;
    }

    /// The most cell variables a quick call creates. A function with more takes `call`.
    const max_quick_cells = 8;
    /// The most values in a frame or an instance that a quick call creates, so that a call
    /// whose bytes cost fuel takes `exec`, which charges for them.
    const quick_values = 192;

    comptime {
        const cell = @sizeOf(heap_mod.Header) + 8;
        const most = @sizeOf(heap_mod.Header) + quick_values * 8;
        assert(2 * most + max_quick_cells * cell < free_pass);
    }

    /// The last `missing` defaults of a function, or null when it has fewer.
    inline fn quickDefaults(vm: *const Vm, defaults: Value, missing: u32) ?[]const Value {
        if (missing == 0) return &.{};
        // A `__defaults__` assignment may store any value, so its kind is checked.
        if (!defaults.isRef() or vm.cellHeader(refOf(defaults)).kind != .tuple) return null;
        const items = vm.tupleValues(refOf(defaults));
        if (items.len < missing) return null;
        return items[items.len - missing ..];
    }

    /// The items of the tuple at `off`, without the dict slot of a tuple subclass instance.
    inline fn tupleValues(vm: *const Vm, off: u32) []Value {
        const hd = vm.cellHeader(off);
        assert(hd.kind == .tuple);
        const all = vm.cellValues(off);
        return all[0 .. all.len - @intFromBool(hd.flags & heap_mod.has_dict != 0)];
    }

    /// Stores the new `cells` in the frame `v` and moves each parameter that is a cell
    /// variable into its cell, as `call.fillCells` does.
    fn quickCells(vm: *Vm, cv: []const Value, v: []Value, lay: *const code.Layout, cells: []const u32) void {
        assert(cells.len == lay.ncells);
        const params = cv[C.cell_params];
        const starts = if (params == .none) &.{} else vm.cellBytes(refOf(params));
        for (cells, 0..) |cell, i| {
            if (starts.len >= (i + 1) * 4) {
                const at = std.mem.readInt(i32, starts[i * 4 ..][0..4], .little);
                if (at >= 0) vm.cellValues(cell)[0] = v[lay.locals_base + @as(u32, @intCast(at))];
            }
            v[lay.cells_base + i] = makeRef(cell);
        }
    }

    /// A frame for a quick call with its parameters bound to `args` and then `defaults`, as
    /// `call.newFrame` and `call.bind` build it with mode `call`, or null when the heap needs
    /// a collection, which the slow path then runs.
    inline fn pushFrame(vm: *Vm, c: u32, lay: *const code.Layout, globals: Value, args: []const Value, defaults: []const Value) ?u32 {
        const hp = &vm.heap;
        const end = hp.limit;
        const count = lay.frame_size;
        const size: u32 = @sizeOf(heap_mod.Header) + count * 8;
        const cls = vm.roots.classes[@backingInt(Cls.frame)];
        const at = hp.takeFrame(size, cls) orelse blk: {
            const bumped = hp.top;
            if (bumped > end or size > end - bumped) return null;
            hp.top = bumped + size;
            const hd: *heap_mod.Header = @ptrCast(vm.words() + (bumped >> 3));
            hd.* = .{ .kind = .frame, .mark = 0, .flags = 0, .size = size, .cls = cls, .forward = 0, .id = 0, .link = 0 };
            break :blk bumped;
        };
        assert(at % 8 == 0);
        const w = vm.words() + (at >> 3);
        const v: [*]Value = @ptrCast(w + @sizeOf(heap_mod.Header) / 8);
        assert(lay.stack_base <= count);
        v[0..F.head].* = .{
            makeRef(c),
            globals,
            .none,
            .none,
            comptime Value.small(0).?,
            num_fast.makeSmall(lay.stack_base).?,
            comptime Value.small(0).?,
            comptime Value.small(@backingInt(Mode.call)).?,
            comptime Value.small(0).?,
            .none,
            .none,
            comptime Value.small(at_resume).?,
            comptime Value.small(0).?,
        };
        // The parameters take the arguments and then the defaults, and every other value
        // below the stack starts empty.
        const filled = lay.locals_base + args.len + defaults.len;
        assert(F.head <= lay.locals_base);
        assert(filled <= lay.stack_base);
        fillEmpty(v[F.head..lay.locals_base]);
        copyValues(v[lay.locals_base..][0..args.len], args);
        copyValues(v[lay.locals_base + args.len ..][0..defaults.len], defaults);
        fillEmpty(v[filled..lay.stack_base]);
        return at;
    }

    /// `@memcpy` of a few values, which a call makes for each frame, with the common lengths
    /// copied inline instead of through the library routine.
    inline fn copyValues(dst: []Value, src: []const Value) void {
        assert(dst.len == src.len);
        switch (src.len) {
            inline 0...4 => |n| dst[0..n].* = src[0..n].*,
            else => @memcpy(dst, src),
        }
    }

    /// `@memset` of a few values to `empty`, as `copyValues` copies them.
    inline fn fillEmpty(dst: []Value) void {
        switch (dst.len) {
            inline 0...4 => |n| dst[0..n].* = @splat(.empty),
            else => @memset(dst, .empty),
        }
    }

    /// The reference to the cell at `off`, as `Value.ref` builds it.
    inline fn makeRef(off: u32) Value {
        return @fromBackingInt(ref_bits | off);
    }

    const ref_bits: u64 = @backingInt(Value.ref(8)) - 8;

    /// `reclaim` for a frame whose values the caller holds.
    inline fn reclaimTop(vm: *Vm, frame: u32, v: []const Value) void {
        const size: u32 = @intCast(@sizeOf(heap_mod.Header) + v.len * 8);
        if (vm.tail_frame != 0) return;
        const hd: *const heap_mod.Header = @ptrCast(@alignCast(vm.heap.bytes[frame..][0..@sizeOf(heap_mod.Header)]));
        assert(hd.kind == .frame);
        if (hd.flags & heap_mod.escaped != 0 or hd.id != 0) return;
        assert(v[F.gen] == .none);
        if (frame + size == vm.heap.top) {
            vm.heap.top = frame;
        } else vm.heap.keepFrame(frame);
    }

    /// Return to a caller that pushes the result, or return false and change nothing.
    fn quickReturn(vm: *Vm, r: *Regs, value: Value) bool {
        const frame = vm.roots.frame;
        const v = r.vals;
        if (v[F.gen] != .none) return false;
        // A plain call pushes its result, and other modes take `returnResult`.
        var pop: u32 = 0;
        const result = if (v[F.mode] == comptime Value.small(@backingInt(Mode.call)).?)
            value
        else
            @call(.never_inline, returnResult, .{ vm, v, value, &pop }) orelse return false;
        const back = v[F.back];
        if (back == .none) return false;
        v[F.back] = .none;
        vm.roots.frame = refOf(back);
        vm.depth -= 1;
        vm.reclaimTop(frame, v);
        r.* = Regs.load(vm);
        assert(r.s >= pop);
        r.s -= pop;
        r.vals[r.s] = result;
        r.s += 1;
        return true;
    }

    /// The value a quick return of a frame in a mode other than `call` pushes, with the caller
    /// values it replaces in `pop`, or null for the slow path. An `__init__` frame returns its
    /// instance, and `deliver` raises for any value but None. A `first` frame's result
    /// replaces the operands, and NotImplemented resumes the protocol in `deliver`. A `hash`
    /// frame pushes the hash of a result that is its own hash.
    fn returnResult(vm: *Vm, v: []const Value, value: Value, pop: *u32) ?Value {
        assert(pop.* == 0);
        assert(v[F.gen] == .none);
        switch (v[F.mode]) {
            comptime Value.small(@backingInt(Mode.init)).? => {
                return if (value == .none) v[F.extra] else null;
            },
            comptime Value.small(@backingInt(Mode.first)).? => {
                if (value == .not_implemented) return null;
                pop.* = 2;
                return value;
            },
            comptime Value.small(@backingInt(Mode.hash)).? => {
                if (value.isSmall()) {
                    const minus_one = comptime Value.small(-1).?;
                    return if (value == minus_one) comptime Value.small(-2).? else value;
                }
                // An exact int that fits a machine word is its own hash, as `ops.hashResult`
                // returns it.
                if (!value.isRef() or vm.cellHeader(refOf(value)).kind != .bigint) return null;
                if (vm.cellHeader(refOf(value)).cls != vm.class(.int)) return null;
                if (num.toI64(vm, value) == null) return null;
                return value;
            },
            else => return null,
        }
    }

    /// Whether `quickFrame` may run an instruction that `quick` left to `exec`.
    inline fn frames(op: Op) bool {
        return op == .for_iter or op == .send or op == .yield_value or op == .load_attr;
    }

    /// Run a `for_iter` over a generator, a `send`, a `yield` or a property read that enters
    /// or leaves a frame, as `exec` runs it, or return false and change nothing.
    fn quickFrame(vm: *Vm, r: *Regs, op: Op, arg: u32) bool {
        assert(vm.throw_into == .none);
        assert(frames(op));
        const next = r.pc + code.inst_size;
        return switch (op) {
            .for_iter => vm.quickForGen(r, arg, next),
            .send => vm.quickSend(r, arg, next),
            .yield_value => vm.quickYield(r, next),
            .load_attr => vm.quickProperty(r, next),
            else => unreachable,
        };
    }

    /// A `load_attr` that its site found answered by a property: the getter's frame with
    /// the object as its argument, as `object.getAttr` prepares it and charges the
    /// instruction's second unit. Returns false and changes nothing otherwise.
    fn quickProperty(vm: *Vm, r: *Regs, next: u32) bool {
        const c = r.codeOff();
        const obj = r.vals[r.s - 1];
        if (!obj.isRef() or vm.depth >= max_depth) return false;
        const hd = vm.cellHeader(refOf(obj));
        if (hd.kind != .instance) return false;
        const e = vm.attrSite(c, r.pc, hd.cls) orelse return false;
        if (e.where != .property) return false;
        // The property's getter is read at each hit, since `property.__init__` may run again.
        const fget = vm.cellValues(refOf(e.key))[0];
        if (!fget.isRef() or vm.cellHeader(refOf(fget)).kind != .function) return false;
        const args = [1]Value{obj};
        return vm.quickEnter(r, refOf(fget), .{ .base = r.s - 1, .next = next, .args = &args });
    }

    /// A `for_iter` over an exact generator, resumed as `forIter` resumes it through
    /// `ops.next`, which charges the instruction's second unit. Returns false and changes
    /// nothing otherwise.
    fn quickForGen(vm: *Vm, r: *Regs, target: u32, next: u32) bool {
        const it = r.vals[r.s - 1];
        if (!it.isRef() or vm.cellHeader(refOf(it)).kind != .generator) return false;
        if (vm.cellHeader(refOf(it)).cls != vm.class(.generator)) return false;
        const how: Resume = .{
            .value = .none,
            .mode = .iternext,
            .target = target,
            .pop = 0,
            .next = next,
        };
        return vm.quickResume(r, refOf(it), how);
    }

    /// A `send` into a generator, as `call.send` resumes it. Returns false and changes
    /// nothing otherwise.
    fn quickSend(vm: *Vm, r: *Regs, target: u32, next: u32) bool {
        const it = r.vals[r.s - 2];
        if (!it.isRef() or vm.cellHeader(refOf(it)).kind != .generator) return false;
        const value = r.vals[r.s - 1];
        const how: Resume = .{
            .value = value,
            .mode = .send,
            .target = target,
            .pop = 1,
            .next = next,
        };
        return vm.quickResume(r, refOf(it), how);
    }

    /// How a quick resume enters a generator: the value it sends, the mode and target of the
    /// generator's frame, and the values the caller pops before it resumes at `next`.
    const Resume = struct { value: Value, mode: Mode, target: u32, pop: u32, next: u32 };

    /// Resume generator `g`, as `call.resumeGen` and `enter` do. A generator that is running
    /// or closed, refuses the value, or suspended inside a block, whose exception state
    /// `call.enterExcState` moves, takes the slow path. Returns false and changes nothing
    /// then.
    fn quickResume(vm: *Vm, r: *Regs, g: u32, how: Resume) bool {
        assert(how.pop <= 1);
        assert(vm.throw_into == .none);
        const gv = vm.cellValues(g);
        const state = gv[call_mod.G.state].asSmall();
        if (state != call_mod.created and state != call_mod.suspended) return false;
        if (state == call_mod.created and how.value != .none) return false;
        const frame = refOf(gv[call_mod.G.frame]);
        const fv = vm.cellValues(frame);
        if (fv[F.bp] != comptime Value.small(0).?) return false;
        r.s -= how.pop;
        r.pc = how.next;
        r.save(vm);
        if (state != call_mod.created) {
            const s: u32 = @intCast(fv[F.sp].asSmall());
            fv[s] = how.value;
            fv[F.sp] = Value.small(s + 1).?;
        }
        gv[call_mod.G.state] = comptime Value.small(call_mod.running).?;
        fv[F.mode] = Value.small(@backingInt(how.mode)).?;
        fv[F.arg] = Value.small(how.target).?;
        fv[F.back] = makeRef(vm.roots.frame);
        vm.roots.frame = frame;
        vm.depth += 1;
        r.* = Regs.load(vm);
        return true;
    }

    /// A `yield` from a generator frame outside any block, as `call.yieldValue` suspends
    /// it. Returns false and changes nothing otherwise.
    fn quickYield(vm: *Vm, r: *Regs, next: u32) bool {
        const v = r.vals;
        const gen = v[F.gen];
        const back = v[F.back];
        if (gen == .none or back == .none) return false;
        if (v[F.bp] != comptime Value.small(0).?) return false;
        const frame = vm.roots.frame;
        r.s -= 1;
        const value = v[r.s];
        r.pc = next;
        r.save(vm);
        vm.cellValues(refOf(gen))[call_mod.G.state] = comptime Value.small(call_mod.suspended).?;
        // A resumed generator reports a new call and a new return to tracing.
        vm.heap.header(frame).flags &= ~(heap_mod.traced_call | heap_mod.traced_ret);
        v[F.back] = .none;
        vm.roots.frame = refOf(back);
        vm.depth -= 1;
        r.* = Regs.load(vm);
        r.vals[r.s] = value;
        r.s += 1;
        return true;
    }

    /// Whether `is` compares the value by its bits alone: no heap cell, or one that has a
    /// fixed identity.
    fn quickIdentity(v: Value) bool {
        return !v.isFloat() and !v.isSmall();
    }

    /// The next value of a range or list iterator, `.empty` at its end, or null for any other
    /// iterator.
    fn quickNext(vm: *Vm, it: Value) ?Value {
        if (!it.isRef()) return null;
        const off = refOf(it);
        const hd = vm.cellHeader(off);
        if (hd.kind != .iterator) return null;
        const cls = hd.cls;
        const f = vm.cellValues(off);
        if (cls == vm.class(.range_iterator)) {
            const cur = f[ops.I.index].asSmall();
            const stop = f[ops.I.stop].asSmall();
            const step_ = f[ops.I.step].asSmall();
            if ((step_ > 0 and cur >= stop) or (step_ < 0 and cur <= stop)) return .empty;
            f[ops.I.index] = Value.small(cur + step_) orelse Value.small(stop).?;
            return Value.small(cur).?;
        }
        if (cls != vm.class(.list_iterator)) return null;
        const src = f[ops.I.source];
        if (src == .none) return .empty;
        const items = vm.listValues(refOf(src));
        const i: u32 = @intCast(f[ops.I.index].asSmall());
        if (i >= items.len) {
            f[ops.I.source] = .none;
            return .empty;
        }
        f[ops.I.index] = Value.small(i + 1).?;
        return items[i];
    }

    pub fn tracing(vm: *const Vm) bool {
        return vm.trace_set and vm.trace_paused == 0;
    }

    /// Whether tracing reports events of a frame: code from a file, an `exec` source or the
    /// REPL, not the prelude, the C API helpers or a library module, which stand for C code.
    pub fn traceable(vm: *const Vm, frame: u32) bool {
        const file = vm.heap.field(vm.codeOf(frame), C.filename).*;
        if (!file.isRef() or vm.heap.kind(file.asRef()) != .str) return false;
        const t = vm.heap.text(file.asRef());
        if (std.mem.eql(u8, t, "<prelude>")) return false;
        if (capi.enabled and std.mem.eql(u8, t, "<capi>")) return false;
        return std.mem.indexOfScalar(u8, t, '/') != null or (t.len > 0 and t[0] == '<') or std.mem.endsWith(u8, t, ".py");
    }

    /// One instruction under tracing: report the frame's call, a new line or a return before
    /// the instruction runs, as CPython's legacy tracing does. A report enters the prelude's
    /// dispatcher, and the instruction runs once it returns.
    fn traceStep(vm: *Vm) Err!void {
        if (vm.throw_into != .none) return vm.step1();
        const frame = vm.roots.frame;
        if (vm.traceable(frame) and try vm.traceEvent(frame)) return;
        vm.heap.header(frame).flags &= ~heap_mod.traced_op;
        return vm.step1();
    }

    /// Reports the next event of `frame` before its instruction runs, in CPython's order:
    /// call, line, opcode, return. Returns whether a trace function started.
    fn traceEvent(vm: *Vm, frame: u32) Err!bool {
        const c = vm.codeOf(frame);
        const pc = vm.frameInt(frame, F.pc);
        const bytes = vm.heap.data(vm.heap.field(c, C.bytecode).asRef());
        assert(pc < bytes.len);
        const op: Op = @fromBackingInt(bytes[pc]);
        const flags = vm.heap.header(frame).flags;
        if (flags & heap_mod.traced_call == 0) {
            if (!try vm.traceEmit(frame, "call", .none)) return false;
            vm.heap.header(frame).flags |= heap_mod.traced_call;
            vm.setFrameInt(frame, F.tline, at_resume);
            vm.setFrameInt(frame, F.tpc, pc);
            return true;
        }
        // The prologue `nop` stands for RESUME, which reports the call and nothing else.
        if (pc == 0) return false;
        if (try vm.traceLine(frame, c, pc)) return true;
        if (flags & heap_mod.trace_opcodes != 0 and flags & heap_mod.traced_op == 0) {
            vm.heap.header(frame).flags |= heap_mod.traced_op;
            if (try vm.traceEmit(frame, "opcode", .none)) return true;
        }
        const leaves = op == .return_value or op == .return_const or op == .yield_value;
        if (leaves and flags & heap_mod.traced_ret == 0) {
            const value = if (op == .return_const) object.tupleItems(vm, vm.heap.field(c, C.consts).asRef())[code.readArg(bytes, pc)] else vm.peek(1);
            if (!try vm.traceEmit(frame, "return", value)) return false;
            vm.heap.header(frame).flags |= heap_mod.traced_ret;
            return true;
        }
        return false;
    }

    /// Reports a 'line' event when `pc` starts a new line or jumps back to start another loop
    /// iteration. Returns whether a trace function started.
    fn traceLine(vm: *Vm, frame: u32, c: u32, pc: u32) Err!bool {
        assert(pc > 0);
        const prev = vm.frameInt(frame, F.tpc);
        vm.setFrameInt(frame, F.tpc, pc);
        // The first instruction after the prologue reports its line, as after RESUME.
        const fresh = pc == code.inst_size and vm.frameInt(frame, F.tline) == at_resume;
        const line = if (pc < prev or fresh) vm.lineOf(frame) else vm.lineStart(c, pc) orelse return false;
        if (line == vm.frameInt(frame, F.tline) and pc >= prev) return false;
        vm.setFrameInt(frame, F.tline, line);
        assert(vm.frameInt(frame, F.tpc) == pc);
        return vm.traceEmit(frame, "line", .none);
    }

    /// The line that starts at `pc`, or null when `pc` continues a line.
    fn lineStart(vm: *const Vm, c: u32, pc: u32) ?u32 {
        const bytes = vm.heap.data(vm.heap.field(c, C.lines).asRef());
        var found: ?u32 = null;
        var i: u32 = 0;
        while (i + 8 <= bytes.len) : (i += 8) {
            const at = std.mem.readInt(u32, bytes[i..][0..4], .little);
            if (at > pc) break;
            if (at == pc) found = std.mem.readInt(u32, bytes[i + 4 ..][0..4], .little);
        }
        return found;
    }

    /// Enter the prelude's `_trace_event(frame, event, arg)`, and report whether it started.
    fn traceEmit(vm: *Vm, frame: u32, event: []const u8, arg: Value) Err!bool {
        vm.trace_event = event;
        const f = try vm.preludeValue("_trace_event");
        const ev = try text.intern(vm, event);
        const outcome = try call_mod.prepare(vm, f, .empty, &.{ .ref(frame), ev, arg }, .none);
        switch (outcome) {
            .frame => |d| {
                vm.heap.header(frame).flags |= heap_mod.escaped;
                vm.enter(d, .discard, 0);
                return true;
            },
            else => return false,
        }
    }

    /// The frame of the 'exception' event that reports the StopIteration ending a `for` loop
    /// or a `yield from` over the generator of `gen_frame`, as CPython's STOP_ITERATION event
    /// does, or 0. No exception propagates. `traceEnter` runs the frame.
    pub fn traceStopIteration(vm: *Vm, gen_frame: u32, value: Value) Err!u32 {
        const caller = vm.heap.field(gen_frame, F.back).asRef();
        assert(caller != 0);
        if (!vm.traceable(caller)) return 0;
        const args: []const Value = if (value == .none) &.{} else &.{value};
        const e = try object.newException(vm, vm.class(.StopIteration), args);
        const arg = try object.newTuple(vm, &.{ .ref(vm.class(.StopIteration)), e, .none });
        const f = try vm.preludeValue("_trace_event");
        const ev = try text.intern(vm, "exception");
        const outcome = try call_mod.prepare(vm, f, .empty, &.{ .ref(caller), ev, arg }, .none);
        return switch (outcome) {
            .frame => |d| d,
            else => 0,
        };
    }

    /// Runs the trace frame `traceStopIteration` built, above the frame that loops, which
    /// continues at `target` once the trace function returns.
    pub fn traceEnter(vm: *Vm, d: u32, target: u32) void {
        assert(d != 0);
        vm.trace_event = "exception";
        vm.heap.header(vm.roots.frame).flags |= heap_mod.escaped;
        vm.enter(d, .jump, target);
    }

    /// Report an exception that reached a traced frame, after its traceback entry, or the
    /// frame's return as the exception leaves it. The unwinding pauses while the prelude's
    /// `_trace_exception` runs, and it raises the same exception again, which resumes here
    /// without a second traceback entry or report.
    fn traceException(vm: *Vm, frame: u32, event: []const u8) Err!bool {
        vm.trace_event = event;
        const f = try vm.preludeValue("_trace_exception");
        const ev = try text.intern(vm, event);
        const outcome = try call_mod.prepare(vm, f, .empty, &.{ .ref(frame), vm.roots.exc, ev }, .none);
        switch (outcome) {
            .frame => |d| {
                vm.heap.header(frame).flags |= heap_mod.traced_exc | heap_mod.escaped;
                vm.unwinding = false;
                vm.roots.exc = .none;
                vm.enter(d, .discard, 0);
                return true;
            },
            else => return false,
        }
    }

    /// One instruction through `step`, charged as the run loop charges it.
    fn step1(vm: *Vm) Err!void {
        const before = vm.fuel;
        vm.fuel -= 1;
        vm.step() catch |err| return refund(vm, err, before);
    }

    /// One instruction of the current frame.
    fn step(vm: *Vm) Err!void {
        const frame = vm.roots.frame;
        assert(frame != 0);
        const c = vm.codeOf(frame);
        const bytes = vm.heap.data(vm.heap.field(c, C.bytecode).asRef());
        const pc = vm.frameInt(frame, F.pc);
        assert(pc < bytes.len);
        const op: Op = @fromBackingInt(bytes[pc]);
        const arg: u32 = if (op.hasArg()) code.readArg(bytes, pc) else 0;
        const next = pc + op.size();
        const written = vm.heap.written();
        try vm.exec(frame, c, op, arg, pc, next);
        vm.chargeGrowth(written);
        vm.retry_after_gc = false;
    }

    // Stack helpers over the current frame. `sp` indexes the frame's values.

    pub fn sp(vm: *const Vm) u32 {
        return vm.frameInt(vm.roots.frame, F.sp);
    }

    pub fn peek(vm: *const Vm, depth: u32) Value {
        const v = vm.frameValues(vm.roots.frame);
        const s: u32 = @intCast(num_fast.smallOf(v[F.sp]).?);
        assert(depth >= 1);
        assert(depth <= s);
        return v[s - depth];
    }

    /// The top `n` values, oldest first. The slice moves at the next collection.
    pub fn top(vm: *const Vm, n: u32) []Value {
        const v = vm.frameValues(vm.roots.frame);
        const s: u32 = @intCast(num_fast.smallOf(v[F.sp]).?);
        assert(n <= s);
        return v[s - n .. s];
    }

    /// Commit an instruction: drop `pop` values, push `push`, and move to `next`.
    pub fn commit(vm: *Vm, pop: u32, push: []const Value, next: u32) void {
        const v = vm.frameValues(vm.roots.frame);
        var s: u32 = @intCast(num_fast.smallOf(v[F.sp]).?);
        s -= pop;
        assert(s + push.len <= v.len);
        for (push) |item| {
            v[s] = item;
            s += 1;
        }
        v[F.sp] = num_fast.makeSmall(s).?;
        v[F.pc] = num_fast.makeSmall(next).?;
    }

    pub fn push1(vm: *Vm, pop: u32, value: Value, next: u32) void {
        vm.commit(pop, &.{value}, next);
    }

    /// The local of a local variable instruction, whose operand indexes the frame's values.
    fn local(vm: *Vm, frame: u32, c: u32, index: u32) *Value {
        assert(index >= vm.localsBase(c));
        assert(index < vm.cellsBase(c));
        return vm.heap.field(frame, index);
    }

    /// The cell of a cell variable instruction, whose operand indexes the frame's values.
    fn boundCell(vm: *Vm, frame: u32, c: u32, slot: u32) u32 {
        assert(slot >= vm.cellsBase(c));
        assert(slot < vm.stackBase(c));
        const cell = vm.frameValues(frame)[slot];
        assert(cell.isRef());
        return refOf(cell);
    }

    fn cellAt(vm: *Vm, frame: u32, c: u32, index: u32) u32 {
        const cell = vm.frameValues(frame)[vm.cellsBase(c) + index];
        assert(cell.isRef());
        return refOf(cell);
    }

    fn constAt(vm: *Vm, c: u32, index: u32) Value {
        assert(vm.cellHeader(c).kind == .code);
        return vm.cellValues(refOf(vm.cellValues(c)[C.consts]))[index];
    }

    pub fn nameAt(vm: *Vm, c: u32, index: u32) Value {
        assert(vm.cellHeader(c).kind == .code);
        return vm.cellValues(refOf(vm.cellValues(c)[C.names]))[index];
    }

    fn exec(vm: *Vm, frame: u32, c: u32, op: Op, arg: u32, pc: u32, next: u32) Err!void {
        switch (op) {
            .nop => vm.commit(0, &.{}, next),
            .pop_top => vm.commit(1, &.{}, next),
            .copy => vm.push1(0, vm.peek(arg), next),
            .swap => {
                const v = vm.top(arg);
                const t = v[arg - 1];
                v[arg - 1] = v[0];
                v[0] = t;
                vm.commit(0, &.{}, next);
            },
            .load_const => vm.push1(0, vm.constAt(c, arg), next),
            .load_fast => {
                const v = vm.local(frame, c, arg).*;
                if (v == .empty) return vm.unboundLocal(c, arg);
                vm.push1(0, v, next);
            },
            .store_fast => {
                vm.local(frame, c, arg).* = vm.peek(1);
                vm.commit(1, &.{}, next);
            },
            .delete_fast => {
                if (vm.local(frame, c, arg).* == .empty) return vm.unboundLocal(c, arg);
                vm.local(frame, c, arg).* = .empty;
                vm.commit(0, &.{}, next);
            },
            .load_fast_and_clear => {
                const slot = vm.local(frame, c, arg);
                const v = slot.*;
                slot.* = .empty;
                vm.push1(0, v, next);
            },
            .swap_cell => {
                assert(arg >= vm.cellsBase(c));
                assert(arg < vm.stackBase(c));
                // The slot of a module's or class's frame starts empty, with no cell.
                const cell = try vm.heap.allocValues(.cell, vm.class(.cell), 1, .empty);
                const v = vm.frameValues(frame);
                const old = v[arg];
                v[arg] = .ref(cell);
                vm.push1(0, old, next);
            },
            .store_cell => {
                assert(arg >= vm.cellsBase(c));
                assert(arg < vm.stackBase(c));
                vm.frameValues(frame)[arg] = vm.peek(1);
                vm.commit(1, &.{}, next);
            },
            .load_closure => vm.push1(0, .ref(vm.boundCell(frame, c, arg)), next),
            .load_deref => {
                const v = vm.heap.field(vm.boundCell(frame, c, arg), 0).*;
                if (v == .empty) return vm.unboundDeref(c, arg - vm.cellsBase(c));
                vm.push1(0, v, next);
            },
            .store_deref => {
                vm.heap.field(vm.boundCell(frame, c, arg), 0).* = vm.peek(1);
                vm.commit(1, &.{}, next);
            },
            .delete_deref => {
                const cell = vm.boundCell(frame, c, arg);
                if (vm.heap.field(cell, 0).* == .empty) return vm.unboundDeref(c, arg - vm.cellsBase(c));
                vm.heap.field(cell, 0).* = .empty;
                vm.commit(0, &.{}, next);
            },
            .load_global => try vm.loadGlobal(frame, vm.nameAt(c, arg), .{ .code = c, .pc = pc, .next = next }),
            .store_global => {
                const globals = vm.heap.field(frame, F.globals).asRef();
                const key = vm.nameAt(c, arg);
                try coll.dictSet(vm, globals, key, vm.peek(1));
                if (vm.heap.header(globals).cls == vm.class(.dict)) try vm.rememberGlobal(globals, .{ .code = c, .pc = pc, .next = next }, key);
                vm.commit(1, &.{}, next);
            },
            .delete_global => {
                const key = vm.nameAt(c, arg);
                if (!try coll.dictDelete(vm, vm.heap.field(frame, F.globals).asRef(), key)) return vm.nameError(key);
                vm.commit(0, &.{}, next);
            },
            .load_name => try vm.loadName(frame, vm.nameAt(c, arg), .{ .code = c, .pc = pc, .next = next }),
            .store_name => try vm.storeName(frame, vm.nameAt(c, arg), .{ .code = c, .pc = pc, .next = next }),
            .delete_name => {
                const key = vm.nameAt(c, arg);
                const ns = vm.namesDict(frame);
                if (!try coll.dictDelete(vm, ns, key)) return vm.nameError(key);
                vm.commit(0, &.{}, next);
            },
            .load_classderef => {
                const key = vm.nameAt(c, arg & 0xFFFF);
                const ns = vm.namesDict(frame);
                if (try coll.dictGet(vm, ns, key)) |v| return vm.push1(0, v, next);
                const v = vm.heap.field(vm.cellAt(frame, c, arg >> 16), 0).*;
                if (v == .empty) return vm.unboundDeref(c, arg >> 16);
                vm.push1(0, v, next);
            },
            .load_from_classdict => {
                const key = vm.nameAt(c, arg & 0xFFFF);
                const ns = vm.heap.field(vm.cellAt(frame, c, arg >> 16), 0).*;
                if (ns.isRef() and vm.heap.kind(ns.asRef()) == .dict) {
                    if (try coll.dictGetAny(vm, ns.asRef(), key)) |v| return vm.push1(0, v, next);
                }
                try vm.loadGlobal(frame, key, .{ .code = c, .pc = pc, .next = next });
            },
            .load_from_classdict_or_deref => {
                const cell = vm.cellAt(frame, c, arg & 0xFFFF);
                const ns = vm.heap.field(vm.cellAt(frame, c, arg >> 16), 0).*;
                if (ns.isRef() and vm.heap.kind(ns.asRef()) == .dict) {
                    const key = vm.derefName(c, arg & 0xFFFF);
                    if (try coll.dictGetAny(vm, ns.asRef(), key)) |v| return vm.push1(0, v, next);
                }
                const v = vm.heap.field(cell, 0).*;
                if (v == .empty) return vm.unboundDeref(c, arg & 0xFFFF);
                vm.push1(0, v, next);
            },
            .store_classdict => {
                const ns = vm.namesDict(frame);
                vm.heap.field(vm.cellAt(frame, c, arg), 0).* = .ref(ns);
                vm.commit(0, &.{}, next);
            },
            .load_attr => {
                const key = vm.nameAt(c, arg);
                try vm.rememberAttr(vm.peek(1), key, c, pc);
                try vm.dispatch(1, object.getAttr(vm, vm.peek(1), key), next, pc);
            },
            .store_attr => {
                const key = vm.nameAt(c, arg);
                const obj = vm.peek(1);
                try vm.dispatchVoid(2, object.setAttr(vm, obj, key, vm.peek(2)), next);
                // After the store the key is in the dict, so the next store at this site can
                // write the entry in place. A store that raised or ran Python leaves no site.
                if (vm.roots.frame == frame and vm.frameInt(frame, F.pc) == next and !vm.unwinding) {
                    try vm.rememberStore(obj, key, c, pc);
                }
            },
            .delete_attr => try vm.dispatchVoid(1, object.delAttr(vm, vm.peek(1), vm.nameAt(c, arg)), next),
            .load_method => try vm.loadMethod(vm.nameAt(c, arg), .{ .code = c, .pc = pc, .next = next }),
            .binary_op, .inplace_op => {
                const o: code.BinOp = @fromBackingInt(@as(u8, @intCast(arg)));
                try vm.dispatch(2, ops.binary(vm, o, vm.peek(2), vm.peek(1), op == .inplace_op), next, pc);
            },
            .unary_op => try vm.dispatch(1, ops.unary(vm, @fromBackingInt(@as(u8, @intCast(arg))), vm.peek(1)), next, pc),
            .compare_op => try vm.dispatch(2, ops.compare(vm, @fromBackingInt(@as(u8, @intCast(arg))), vm.peek(2), vm.peek(1)), next, pc),
            .is_op => {
                const same = ops.identical(vm, vm.peek(2), vm.peek(1));
                vm.push1(2, .boolean(same != (arg == 1)), next);
            },
            .contains_op => try vm.containsOp(arg == 1, next, pc),
            .binary_subscr => try vm.dispatch(2, ops.getItem(vm, vm.peek(2), vm.peek(1)), next, pc),
            .store_subscr => try vm.dispatchVoid(3, ops.setItem(vm, vm.peek(2), vm.peek(1), vm.peek(3)), next),
            .delete_subscr => try vm.dispatchVoid(2, ops.delItem(vm, vm.peek(2), vm.peek(1)), next),
            .build_slice => {
                const items = vm.top(arg);
                const s = try object.newSlice(vm, items[0], items[1], if (arg == 3) items[2] else .none);
                vm.push1(arg, s, next);
            },
            .build_tuple => {
                const t = try object.newTuple(vm, vm.top(arg));
                vm.push1(arg, t, next);
            },
            .build_list => {
                const l = try coll.newList(vm, vm.top(arg));
                vm.push1(arg, l, next);
            },
            .build_set => try vm.dispatch(arg, coll.newSetFrom(vm, vm.top(arg)), next, pc),
            .build_map => try vm.dispatch(2 * arg, coll.newDictFrom(vm, vm.top(2 * arg)), next, pc),
            .build_string => {
                const s = try text.join(vm, vm.top(arg));
                vm.push1(arg, s, next);
            },
            .list_append => {
                try coll.listAppend(vm, vm.peek(arg + 1).asRef(), vm.peek(1));
                vm.commit(1, &.{}, next);
            },
            .set_add => try vm.dispatchVoid(1, coll.setAddValue(vm, vm.peek(arg + 1), vm.peek(1)), next),
            .map_add => try vm.dispatchVoid(2, coll.dictSetValue(vm, vm.peek(arg + 2), vm.peek(2), vm.peek(1)), next),
            .list_extend => try vm.dispatchVoid(1, coll.starExtendValue(vm, vm.peek(arg + 1), vm.peek(1)), next),
            .set_update => try vm.dispatchVoid(1, coll.setUpdateValue(vm, vm.peek(arg + 1), vm.peek(1)), next),
            .dict_update => try vm.dispatchVoid(1, coll.dictUpdateValue(vm, vm.peek(arg + 1), vm.peek(1)), next),
            .dict_merge => try vm.dispatchVoid(1, coll.dictMergeValue(vm, vm.peek(2), vm.peek(1)), next),
            .list_to_tuple => {
                const t = try object.newTuple(vm, coll.listItems(vm, vm.peek(1).asRef()));
                vm.push1(1, t, next);
            },
            .format_value => {
                const has_spec = arg & 1 != 0;
                const conv: u8 = @intCast((arg >> 1) & 3);
                const n: u32 = if (has_spec) 2 else 1;
                const value = vm.peek(n);
                const spec = if (has_spec) vm.peek(1) else Value.none;
                try vm.dispatch(n, text.formatValue(vm, value, conv, spec), next, pc);
            },
            .unpack_sequence => try vm.unpack(arg, null, next, pc),
            .unpack_ex => try vm.unpack(arg & 0xFF, arg >> 8, next, pc),
            .jump => vm.commit(0, &.{}, arg),
            .pop_jump_if_false, .pop_jump_if_true => {
                const want = op == .pop_jump_if_true;
                const truth = try vm.truthOrCall(vm.peek(1), pc);
                vm.commit(1, &.{}, if (truth == want) arg else next);
            },
            .pop_jump_if_none => vm.commit(1, &.{}, if (vm.peek(1) == .none) arg else next),
            .pop_jump_if_not_none => vm.commit(1, &.{}, if (vm.peek(1) != .none) arg else next),
            .get_iter => try vm.dispatch(1, ops.iter(vm, vm.peek(1)), next, pc),
            .for_iter => try vm.forIter(arg, next),
            .call => try vm.callOp(arg, null, next),
            .call_kw => try vm.callOp(arg, vm.peek(1).asRef(), next),
            .call_ex => try vm.callEx(arg == 1, next),
            .call_method => try vm.callMethod(arg, next),
            .make_function => {
                const f = try object.makeFunction(vm, frame, arg);
                vm.push1(@popCount(arg) + 1, f, next);
            },
            .load_build_class => vm.push1(0, try vm.buildClass(frame), next),
            .setup_class => try vm.dispatch(0, object.setupClass(vm, vm.peek(1)), next, pc),
            .return_value => try vm.returnValue(vm.peek(1)),
            .return_const => try vm.returnValue(vm.constAt(c, arg)),
            .yield_value => try call_mod.yieldValue(vm, vm.peek(1)),
            .async_gen_wrap => {
                const w = try vm.heap.allocValues(.tuple, vm.class(.async_gen_wrapped), 1, vm.peek(1));
                vm.push1(1, .ref(w), next);
            },
            .get_yield_from_iter => try vm.dispatch(1, ops.yieldFromIter(vm, vm.peek(1)), next, pc),
            .get_awaitable => try vm.dispatch(1, ops.awaitable(vm, vm.peek(1)), next, pc),
            .get_aiter => try vm.dispatch(1, ops.aiter(vm, vm.peek(1)), next, pc),
            .get_anext => try vm.dispatch(0, ops.anext(vm, vm.peek(1)), next, pc),
            .send => try call_mod.send(vm, arg, next),
            .raise => try vm.raiseOp(arg),
            .reraise => {
                vm.roots.exc = vm.peek(1);
                vm.commit(1, &.{}, pc);
                vm.reraise = true;
                vm.reraise_op = true;
                return error.Raise;
            },
            .push_exc_info => {
                const e = vm.peek(1);
                const prev = vm.roots.handled;
                try vm.pushBlock(frame, -1, vm.sp() - 1);
                vm.roots.handled = e;
                vm.commit(1, &.{ prev, e }, next);
            },
            .pop_except => {
                const bp = vm.frameInt(frame, F.bp);
                assert(bp > 0);
                vm.setFrameInt(frame, F.bp, bp - 1);
                vm.roots.handled = vm.peek(1);
                vm.commit(1, &.{}, next);
            },
            .check_exc_match => try vm.dispatch(1, object.excMatchKeep(vm, vm.peek(2), vm.peek(1)), next, pc),
            .check_eg_match => {
                const helper: []const u8 = if (arg == 0) "_eg_match" else "_eg_reraise";
                try vm.dispatch(2, vm.preludeCall(helper, &.{ vm.peek(2), vm.peek(1) }), next, pc);
            },
            .exc_args => {
                const e = vm.peek(arg);
                const t: Value = .ref(object.classOf(vm, e));
                const tb = if (e.isRef() and vm.heap.kind(e.asRef()) == .exception) vm.heap.field(e.asRef(), 1).* else Value.none;
                vm.commit(0, &.{ t, e, tb }, next);
            },
            .before_with => try vm.beforeWith(next),
            .before_async_with => try vm.beforeAsyncWith(next),
            .with_exit => try vm.withExit(next),
            .setup_finally => {
                try vm.pushBlock(frame, @intCast(arg), vm.sp());
                vm.commit(0, &.{}, next);
            },
            .pop_block => {
                const bp = vm.frameInt(frame, F.bp);
                assert(bp > 0);
                vm.setFrameInt(frame, F.bp, bp - 1);
                vm.commit(0, &.{}, next);
            },
            .import_name => {
                const module = vm.nameAt(c, arg & code.import_name_mask);
                const outcome = if (arg & (code.import_lazy | code.import_eligible) != 0)
                    imports.lazyImportName(vm, frame, module, vm.peek(1), vm.peek(2), arg & code.import_lazy != 0)
                else
                    imports.importName(vm, frame, module, vm.peek(1), vm.peek(2));
                try vm.dispatch(2, outcome, next, pc);
            },
            .import_from => try vm.dispatch(0, imports.importFrom(vm, vm.peek(1), vm.nameAt(c, arg)), next, pc),
            .import_star => try vm.dispatchVoid(1, imports.importStar(vm, vm.namesDict(frame), vm.peek(1)), next),
            .load_assertion_error => vm.push1(0, .ref(vm.class(.AssertionError)), next),
            .get_len => try vm.dispatch(0, ops.lenValue(vm, vm.peek(1)), next, pc),
            .match_mapping => vm.push1(0, .boolean(object.isMapping(vm, vm.peek(1))), next),
            .match_sequence => vm.push1(0, .boolean(object.isSequence(vm, vm.peek(1))), next),
            .match_keys => try vm.dispatch(0, vm.preludeCall("_match_keys", &.{ vm.peek(2), vm.peek(1) }), next, pc),
            .match_class => {
                const n: Value = Value.small(arg).?;
                try vm.dispatch(3, vm.preludeCall("_match_class", &.{ vm.peek(3), vm.peek(2), n, vm.peek(1) }), next, pc);
            },
            .generator_check => vm.commit(0, &.{}, next),
            .print_expr => vm.commit(1, &.{}, next),
        }
    }

    /// The outcome of an operation that can need Python code: a value, or a frame to enter.
    pub const Outcome = union(enum) { value: Value, frame: u32, none };

    /// Commit an operation's outcome: drop `pop` operands and push its value, or enter its
    /// frame, whose result the instruction at `next` then finds pushed.
    pub fn dispatch(vm: *Vm, pop: u32, result: Err!Outcome, next: u32, pc: u32) Err!void {
        _ = pc;
        const outcome = result catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        switch (outcome) {
            .value => |v| vm.push1(pop, v, next),
            .none => vm.commit(pop, &.{}, next),
            .frame => |f| {
                // An operator's `first` frame leaves its operands to the frame's return.
                if (vm.frameInt(f, F.mode) == @backingInt(Mode.first)) {
                    assert(pop == 2);
                    vm.commit(0, &.{}, next);
                    return vm.enter(f, .first, vm.frameInt(f, F.arg));
                }
                vm.commit(pop, &.{}, next);
                vm.enter(f, vm.preparedMode(f), 0);
            },
        }
    }

    /// Commit the outcome of an operation that leaves no value, such as a store: a frame it
    /// enters drops its result.
    pub fn dispatchVoid(vm: *Vm, pop: u32, result: Err!Outcome, next: u32) Err!void {
        const outcome = result catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        switch (outcome) {
            .value, .none => vm.commit(pop, &.{}, next),
            .frame => |f| {
                // The frame stays at the store while the method runs, so its `f_lineno` and a
                // traceback through it report the store's line, as CPython's do.
                assert(next >= code.inst_size);
                vm.commit(pop, &.{}, next - code.inst_size);
                vm.enter(f, .jump, next);
            },
        }
    }

    /// The mode to enter a prepared frame with: a class's `__init__` and a resumed generator
    /// keep theirs, and any other call pushes its result.
    pub fn preparedMode(vm: *Vm, f: u32) Mode {
        const mode: Mode = @fromBackingInt(@as(u8, @intCast(vm.frameInt(f, F.mode))));
        return switch (mode) {
            .init, .gen_call, .import, .hash => mode,
            else => .call,
        };
    }

    /// Prepare a native's tail call as an outcome. Natives may chain a few.
    pub fn prepareTail(vm: *Vm) Err!Outcome {
        var rounds: u32 = 0;
        while (rounds < 16) : (rounds += 1) {
            // A native's tail call may prepare its frame itself, as `preludeTail` does.
            if (vm.tail_frame != 0) {
                const f = vm.tail_frame;
                vm.tail_frame = 0;
                // An earlier round's callee may have prepared this frame, so its arguments
                // leave the roots here too.
                vm.roots.tail_callee = .none;
                vm.roots.tail_args = .none;
                vm.roots.tail_kwargs = .none;
                return .{ .frame = f };
            }
            const callee = vm.roots.tail_callee;
            const args = vm.roots.tail_args;
            const kwargs = vm.roots.tail_kwargs;
            const items = if (args == .none) &[_]Value{} else object.tupleItems(vm, args.asRef());
            const outcome = call_mod.prepare(vm, callee, .empty, items, kwargs) catch |err| switch (err) {
                error.TailCall => continue,
                else => return err,
            };
            // The roots keep no argument alive past its call, so a weak reference to it dies
            // when the caller lets it go, as CPython's reference counts free it.
            vm.roots.tail_callee = .none;
            vm.roots.tail_args = .none;
            vm.roots.tail_kwargs = .none;
            return outcome;
        }
        return vm.raiseMsg(.RecursionError, "native tail calls nest too deeply");
    }

    /// Enter a prepared frame. The current frame becomes its caller.
    pub fn enter(vm: *Vm, frame: u32, mode: Mode, arg: u32) void {
        vm.heap.field(frame, F.back).* = if (vm.roots.frame != 0) .ref(vm.roots.frame) else .none;
        vm.setFrameInt(frame, F.mode, @backingInt(mode));
        vm.setFrameInt(frame, F.arg, arg);
        vm.roots.frame = frame;
        vm.depth += 1;
        if (vm.throw_into != .none) {
            const raised = vm.delegateThrow();
            // The loop unwinds next, from the resumed frame, unless `_gen_throw_yf` runs. The
            // exception chains to the one the delegation chain handles, as CPython's `throw`
            // chains it to the generators' exception state, never to their caller's.
            if (raised) {
                if (vm.chainHandles(frame)) object.setContext(vm, vm.throw_into, vm.roots.handled);
                vm.roots.exc = vm.throw_into;
            }
            vm.throw_into = .none;
            vm.throw_via = .none;
            vm.reraise = false;
            vm.unwinding = raised;
        }
    }

    /// The iterator a generator frame delegates to while it stands at the `jump` back to the
    /// `send` of its `yield from` or `await` loop, or `none` when it stands elsewhere.
    pub fn delegateOf(vm: *Vm, frame: u32) Value {
        if (vm.heap.field(frame, F.gen).* == .none) return .none;
        const bytes = vm.heap.data(vm.heap.field(vm.codeOf(frame), C.bytecode).asRef());
        const pc = vm.frameInt(frame, F.pc);
        const jump: u8 = @backingInt(code.Op.jump);
        if (pc + code.Op.jump.size() > bytes.len or bytes[pc] != jump) return .none;
        const at = code.readArg(bytes, pc);
        if (at >= bytes.len or bytes[at] != @backingInt(code.Op.send)) return .none;
        const sp_now = vm.frameInt(frame, F.sp);
        if (sp_now < 1) return .none;
        assert(sp_now <= vm.frameValues(frame).len);
        return vm.frameValues(frame)[sp_now - 1];
    }

    /// Whether the first argument of a `throw` is a GeneratorExit, as an instance or a class,
    /// which closes a delegate instead of descending into it.
    pub fn throwCloses(vm: *Vm, typ: Value) bool {
        const exit = vm.class(.GeneratorExit);
        if (object.isInstance(vm, typ, exit)) return true;
        return object.isClass(vm, typ) and object.isSubclass(vm, typ.asRef(), exit);
    }

    /// Whether a thrown exception descends into delegate `it`, which holds for a suspended
    /// generator unless the exception is a GeneratorExit, since that closes the delegate.
    pub fn throwDescends(vm: *Vm, it: Value, closing: bool) bool {
        if (closing) return false;
        if (!it.isRef() or vm.heap.kind(it.asRef()) != .generator) return false;
        return vm.heap.field(it.asRef(), call_mod.G.state).asSmall() == call_mod.suspended;
    }

    /// A thrown exception enters the innermost generator of a `yield from` or `await` chain,
    /// as CPython's `throw` calls the delegate's `throw`. Each resumed frame suspended at its
    /// delegation loop stands past its `send`, as the `send` that resumes the delegate leaves
    /// it, so the delegate's return, exception or yield reaches it as from that `send`. The
    /// innermost frame runs `throw_via` the same way when its delegate takes the exception
    /// through Python code, and the result is false, since no frame raises the exception.
    /// Whether a frame of the delegation chain from the current frame up to `outer` suspended
    /// in an `except` block, so that `roots.handled` holds a generator's exception.
    fn chainHandles(vm: *Vm, outer: u32) bool {
        var frame = vm.roots.frame;
        var rounds: u32 = 0;
        while (rounds < max_depth) : (rounds += 1) {
            if (call_mod.inExcept(vm, frame)) return true;
            if (frame == outer) return false;
            const back = vm.heap.field(frame, F.back).*;
            assert(back != .none);
            frame = back.asRef();
        }
        return false;
    }

    fn delegateThrow(vm: *Vm) bool {
        const closing = vm.throwCloses(vm.throw_into);
        var rounds: u32 = 0;
        while (rounds < max_depth and vm.depth + 1 < max_depth) : (rounds += 1) {
            const frame = vm.roots.frame;
            const it = vm.delegateOf(frame);
            // The native `throw` walks the same steps and sets `throw_via` only for a frame
            // with a delegate that the exception does not descend into.
            if (it == .none) {
                assert(vm.throw_via == .none);
                return true;
            }
            const descend = vm.throwDescends(it, closing);
            if (!descend and vm.throw_via == .none) return true;
            const g = if (descend) it.asRef() else vm.throw_via.asRef();
            assert(vm.heap.kind(g) == .generator);
            const inner = vm.heap.field(g, call_mod.G.frame).asRef();
            assert(inner != frame);
            const bytes = vm.heap.data(vm.heap.field(vm.codeOf(frame), C.bytecode).asRef());
            const at = code.readArg(bytes, vm.frameInt(frame, F.pc));
            vm.setFrameInt(frame, F.pc, at + code.Op.send.size());
            vm.heap.field(g, call_mod.G.state).* = Value.small(call_mod.running).?;
            call_mod.enterExcState(vm, g, inner);
            vm.heap.field(inner, F.back).* = .ref(frame);
            vm.setFrameInt(inner, F.mode, @backingInt(Mode.send));
            vm.setFrameInt(inner, F.arg, code.readArg(bytes, at));
            vm.roots.frame = inner;
            vm.depth += 1;
            if (!descend) return false;
        }
        assert(vm.throw_via == .none);
        return true;
    }

    /// Request a call to `callee` with `args` as a native's tail call.
    pub fn tailCall(vm: *Vm, callee: Value, args: []const Value, kwargs: Value) Err {
        const t = object.newTuple(vm, args) catch |err| return err;
        vm.roots.tail_callee = callee;
        vm.roots.tail_args = t;
        vm.roots.tail_kwargs = kwargs;
        return error.TailCall;
    }

    pub fn preludeValue(vm: *Vm, key: []const u8) Err!Value {
        return try vm.preludeFind(key) orelse vm.raiseFmt(.SystemError, "prelude helper {s} missing", .{key});
    }

    /// The prelude's value of `key`, or null before the prelude defines it.
    pub fn preludeFind(vm: *Vm, key: []const u8) Err!?Value {
        const e = try vm.staticKey(key);
        assert(e.epoch == vm.move_epoch);
        const p = vm.roots.prelude;
        if (e.at != StaticKey.unknown_at and vm.cellValues(p)[coll.D.entries] == makeRef(e.entries)) {
            const g = vm.cellValues(e.entries);
            const at = e.at * 3;
            if (at + 2 < g.len and g[at + 1] == e.name) return g[at + 2];
        }
        const at = try coll.dictIndex(vm, p, e.name) orelse return null;
        const g = coll.entries(vm, p);
        // Only an entry that holds the interned name itself is remembered, so a hit needs
        // no hash or comparison of bytes. The lookup allocates nothing, so the epoch holds.
        if (g[at * 3 + 1] == e.name) {
            e.entries = refOf(vm.cellValues(p)[coll.D.entries]);
            e.at = at;
        }
        return g[at * 3 + 2];
    }

    /// The cache entry of `key`, which names a string with static storage, such as a
    /// literal, so its address identifies its bytes. The entry holds the interned string.
    pub fn staticKey(vm: *Vm, key: []const u8) Err!*StaticKey {
        const ptr: u64 = @intFromPtr(key.ptr);
        // Each hashed pair of entries holds two keys, so two hot keys whose addresses
        // collide, as a change of the binary's layout may make them, both stay cached.
        const pair: u32 = @intCast(((ptr *% 0x9E3779B97F4A7C15) >> 59) * 2);
        comptime assert(static_key_len == 64);
        const ways = vm.static_keys[pair..][0..2];
        for (ways) |*e| {
            if (e.epoch == vm.move_epoch and e.ptr == ptr and e.len == key.len) return e;
        }
        const interned = try text.intern(vm, key);
        // Interning allocates at most, and only a collection between instructions moves cells.
        // The newest key takes the first entry and the older one moves to the second.
        if (ways[0].epoch == vm.move_epoch) ways[1] = ways[0];
        const e = &ways[0];
        e.* = .{ .epoch = vm.move_epoch, .ptr = ptr, .len = @intCast(key.len), .name = interned };
        assert(e.name.isRef());
        return e;
    }

    /// The interned string of `key`, which names a string with static storage.
    pub fn staticName(vm: *Vm, key: []const u8) Err!Value {
        return (try vm.staticKey(key)).name;
    }

    /// Call a prelude helper as an outcome.
    pub fn preludeCall(vm: *Vm, key: []const u8, args: []const Value) Err!Outcome {
        const f = try vm.preludeValue(key);
        return call_mod.prepare(vm, f, .empty, args, .none);
    }

    /// Raise a tail call to a prelude helper from a native.
    pub fn preludeTail(vm: *Vm, key: []const u8, args: []const Value) Err {
        const f = vm.preludeValue(key) catch |err| return err;
        // A plain function's frame is built here, as `prepareTail` would build it from the
        // tuple `tailCall` stores, so the call allocates no tuple.
        if (f.isRef() and vm.heap.kind(f.asRef()) == .function) {
            const c = vm.heap.field(f.asRef(), Fn.code_).*;
            const lazy = code.flags.generator | code.flags.coroutine | code.flags.async_generator;
            if (c.isRef() and vm.heap.kind(c.asRef()) == .code and vm.codeInt(c.asRef(), C.flags) & lazy == 0) {
                const outcome = call_mod.prepare(vm, f, .empty, args, .none) catch |err| return err;
                assert(outcome == .frame);
                vm.tail_frame = outcome.frame;
                return error.TailCall;
            }
        }
        return vm.tailCall(f, args, .none);
    }

    fn truthOrCall(vm: *Vm, v: Value, pc: u32) Err!bool {
        if (ops.fastTruth(vm, v)) |t| return t;
        const outcome = try vm.preludeCall("_truth", &.{v});
        switch (outcome) {
            .value => |r| return r == .true,
            .frame => |f| {
                vm.commit(1, &.{}, pc);
                vm.enter(f, .redo, pc);
                return error.Entered;
            },
            .none => unreachable,
        }
    }

    const Site = struct { code: u32, pc: u32, next: u32 };

    /// The home entry of the global site at `c` and `pc`. Every module-level name read and
    /// write takes this lookup, so its hash is two independent products. Their top bits pick
    /// the entry, since the low bits put consecutive sites of one code in a quarter of the
    /// table, which halved tuples' speed. A site whose home another site holds takes the
    /// neighbor entry, `home ^ 1`. Two hot sites with one home, as a loop's global and a
    /// builtin in a method it calls, then both hit. Readers check the neighbor only after the
    /// home misses, so a site in its home costs what it cost in a one-way table.
    fn globalHome(c: u32, pc: u32) u32 {
        const shift: u5 = comptime @intCast(@as(u32, 32) - std.math.log2_int(u32, global_cache_len));
        return ((c *% 0x9E3779B1) ^ (pc *% 0x85EBCA77)) >> shift;
    }

    /// The entry to record the site at `c` and `pc` in. A live entry of another site in the
    /// home moves to the neighbor, so the newest site keeps the home.
    fn claimGlobal(vm: *Vm, c: u32, pc: u32) *GlobalEntry {
        const home = globalHome(c, pc);
        const e = &vm.global_cache[home];
        const n = &vm.global_cache[home ^ 1];
        if (n.code == c and n.pc == pc) return n;
        if (e.epoch == vm.move_epoch and e.code != 0 and (e.code != c or e.pc != pc)) n.* = e.*;
        return e;
    }

    /// The value a `load_global` at `pc` found before, when its entry still holds `key`. The
    /// epoch proves no collection moved the cells the entry names, and the dict's entries
    /// field proves the dict kept the array the entry indexes.
    fn cachedGlobal(vm: *Vm, globals: u32, c: u32, pc: u32) ?Value {
        const home = globalHome(c, pc);
        const e = &vm.global_cache[home];
        const n = &vm.global_cache[home ^ 1];
        if (e.code != c or e.pc != pc) return @call(.never_inline, globalAt, .{ vm, n, globals, c, pc });
        return @call(.always_inline, globalAt, .{ vm, e, globals, c, pc });
    }

    /// The value the entry `e` of the site at `c` and `pc` holds, as `cachedGlobal` reads it.
    fn globalAt(vm: *Vm, e: *const GlobalEntry, globals: u32, c: u32, pc: u32) ?Value {
        if (e.epoch != vm.move_epoch or e.code != c or e.pc != pc or e.globals != globals) return null;
        const gv = vm.cellValues(globals);
        if (gv[coll.D.entries] != Value.ref(e.entries)) return null;
        const g = vm.cellValues(e.entries);
        const v = if (e.at != in_builtins) blk: {
            const at = e.at * 3;
            if (at + 2 >= g.len or g[at + 1] != e.key) return null;
            break :blk g[at + 2];
        } else vm.cachedBuiltin(e, gv, g) orelse return null;
        if (vm.lazy_imports and v.isRef() and vm.cellHeader(refOf(v)).kind == .instance) return null;
        return v;
    }

    /// A builtin holds while no global was added and `__builtins__` names the same dict.
    fn cachedBuiltin(vm: *Vm, e: *const GlobalEntry, gv: []const Value, g: []const Value) ?Value {
        if (gv[coll.D.count] != num_fast.makeSmall(e.count).?) return null;
        const bat = e.builtins_at * 3;
        if (bat + 2 >= g.len or g[bat + 1] != vm.name(.__builtins__)) return null;
        // `__builtins__` names a module whose dict holds the builtins, or the dict itself.
        const named = g[bat + 2];
        if (!named.isRef()) return null;
        const owner = switch (vm.cellHeader(refOf(named)).kind) {
            .module => vm.cellValues(refOf(named))[0],
            .dict => named,
            else => return null,
        };
        if (owner != makeRef(e.builtins)) return null;
        if (vm.cellValues(e.builtins)[coll.D.entries] != makeRef(e.builtins_entries)) return null;
        const b = vm.cellValues(e.builtins_entries);
        const at = e.builtin_at * 3;
        if (at + 2 >= b.len or b[at + 1] != e.key) return null;
        return b[at + 2];
    }

    /// The value slot a store at `pc` wrote before, when the globals still hold its key there.
    fn cachedSlot(vm: *Vm, globals: u32, c: u32, pc: u32) ?*Value {
        const home = globalHome(c, pc);
        const e = &vm.global_cache[home];
        const n = &vm.global_cache[home ^ 1];
        if (e.code != c or e.pc != pc) return @call(.never_inline, slotAt, .{ vm, n, globals, c, pc });
        return @call(.always_inline, slotAt, .{ vm, e, globals, c, pc });
    }

    /// The value slot the entry `e` of the site at `c` and `pc` names, as `cachedSlot` reads it.
    fn slotAt(vm: *Vm, e: *GlobalEntry, globals: u32, c: u32, pc: u32) ?*Value {
        if (e.epoch != vm.move_epoch or e.code != c or e.pc != pc or e.globals != globals) return null;
        if (e.at == in_builtins) return null;
        if (vm.cellValues(globals)[coll.D.entries] != Value.ref(e.entries)) return null;
        const g = vm.cellValues(e.entries);
        const at = e.at * 3;
        if (at + 2 >= g.len or g[at + 1] != e.key) return null;
        return &g[at + 2];
    }

    /// Whether a frame's names dict is its globals, as in module code, where `load_name` and
    /// `store_name` act as `load_global` and `store_global`.
    inline fn namesAreGlobalsIn(frame_values: []const Value) bool {
        const l = frame_values[F.locals];
        return !l.isRef() or l == frame_values[F.globals];
    }

    /// The dict a `__builtins__` value names: a module's dict or the dict itself, else 0.
    fn builtinsDict(vm: *Vm, v: Value) u32 {
        if (!v.isRef()) return 0;
        return switch (vm.heap.kind(v.asRef())) {
            .module => object.moduleDict(vm, v.asRef()),
            .dict => v.asRef(),
            else => 0,
        };
    }

    /// Record where `key` lives for the `load_global` at `site`. Only an exact dict whose
    /// entry holds the same interned key is recorded, so a hit needs no hash or `__eq__`.
    fn rememberGlobal(vm: *Vm, globals: u32, site: Site, key: Value) Err!void {
        const ge = vm.heap.field(globals, coll.D.entries).*;
        if (ge == .none) return;
        var entry: GlobalEntry = .{ .epoch = vm.move_epoch, .code = site.code, .pc = site.pc, .key = key, .globals = globals, .entries = ge.asRef(), .at = in_builtins };
        if (try coll.dictIndex(vm, globals, key)) |at| {
            if (coll.entries(vm, globals)[at * 3 + 1] != key) return;
            entry.at = at;
        } else {
            // A deleted global that `coll.reusesTail` may restore leaves the count as it is.
            if (coll.tailHolds(vm, globals, key)) return;
            const bat = try coll.dictIndex(vm, globals, vm.name(.__builtins__)) orelse return;
            const bd = builtinsDict(vm, coll.entries(vm, globals)[bat * 3 + 2]);
            if (bd == 0 or vm.heap.header(bd).cls != vm.class(.dict)) return;
            const be = vm.heap.field(bd, coll.D.entries).*;
            if (be == .none) return;
            const at = try coll.dictIndex(vm, bd, key) orelse return;
            if (coll.entries(vm, bd)[at * 3 + 1] != key) return;
            entry.count = coll.dictCount(vm, globals);
            entry.builtins_at = bat;
            entry.builtins = bd;
            entry.builtins_entries = be.asRef();
            entry.builtin_at = at;
        }
        // The lookups above allocate nothing, so no collection moved the offsets recorded.
        assert(entry.epoch == vm.move_epoch);
        vm.claimGlobal(site.code, site.pc).* = entry;
    }

    /// The live entry of the attribute site at `c` and `pc` for instances of `cls`, or null.
    fn attrSite(vm: *Vm, c: u32, pc: u32, cls: u32) ?*AttrSite {
        for (siteSet(&vm.attr_sites, c, pc)) |*e| {
            if (e.epoch == vm.attr_epoch and e.code == c and e.pc == pc and e.cls == cls) return e;
        }
        return null;
    }

    /// The instance attribute a `load_attr` at `pc` read before, when the object has the same
    /// class, no class dict changed, and the attribute is still in the same place: an inline
    /// value below the instance's count, a set slot cell, or the same dict entry.
    fn cachedAttr(vm: *Vm, obj: Value, c: u32, pc: u32) ?Value {
        if (!obj.isRef()) return null;
        const off = obj.asRef();
        const hd = vm.cellHeader(off);
        if (hd.kind != .instance) return null;
        const e = vm.attrSite(c, pc, hd.cls) orelse return null;
        const all = vm.cellValues(off);
        switch (e.where) {
            .values => {
                if (!all[0].isSmall() or e.at >= all[0].asSmall()) return null;
                return all[e.base + e.at];
            },
            .slot => {
                if (e.at >= all.len or all[e.at] == .empty) return null;
                return all[e.at];
            },
            .dict => {
                const d = all[0];
                if (!d.isRef() or vm.heap.kind(d.asRef()) != .dict) return null;
                const entries = coll.entries(vm, d.asRef());
                if (e.at * 3 + 2 >= entries.len) return null;
                if (entries[e.at * 3 + 1] != e.key) return null;
                return entries[e.at * 3 + 2];
            },
            // A getter runs in its own frame, which `quickProperty` enters.
            .property => return null,
        }
    }

    /// Record where `obj.key` lives for the `load_attr` at `pc`, when the instance dict
    /// answers it. The lookups allocate nothing, so the epoch read first still holds.
    fn rememberAttr(vm: *Vm, obj: Value, key: Value, c: u32, pc: u32) Err!void {
        const epoch = vm.attr_epoch;
        const plain = try object.plainInstanceAttr(vm, obj, key) orelse {
            if (!obj.isRef()) return;
            const cls = vm.cellHeader(refOf(obj)).cls;
            // A live property entry stays, so a read its getter left to the slow path does
            // not look the property up again.
            if (vm.attrSite(c, pc, cls)) |site| if (site.where == .property) return;
            const prop = try object.plainProperty(vm, obj, key) orelse return;
            if (vm.attr_epoch != epoch) return;
            claimSite(&vm.attr_sites, c, pc, cls).* = .{
                .epoch = epoch,
                .code = c,
                .pc = pc,
                .key = prop,
                .cls = cls,
                .where = .property,
            };
            return;
        };
        if (vm.attr_epoch != epoch) return;
        claimSite(&vm.attr_sites, c, pc, plain.cls).* = .{
            .epoch = epoch,
            .code = c,
            .pc = pc,
            .key = key,
            .cls = plain.cls,
            .at = plain.at,
            .base = plain.base,
            .where = plain.where,
        };
    }

    /// The value slot of the instance attribute a `store_attr` at `pc` wrote before, when the
    /// object has the same class, no class dict changed, and the attribute is in the same
    /// place. An inline instance that holds exactly the keys before the site's key and has
    /// room appends it, as the slow path would, since the class's shared keys only grow.
    fn cachedStore(vm: *Vm, obj: Value, c: u32, pc: u32) ?*Value {
        if (!obj.isRef()) return null;
        const off = obj.asRef();
        const hd = vm.cellHeader(off);
        if (hd.kind != .instance) return null;
        const e = vm.attrSite(c, pc, hd.cls) orelse return null;
        const all = vm.cellValues(off);
        switch (e.where) {
            .values => {
                if (!all[0].isSmall()) return null;
                const n: u64 = @intCast(all[0].asSmall());
                if (e.at < n) return &all[e.base + e.at];
                if (e.at != n or e.base + e.at >= all.len) return null;
                all[0] = Value.small(n + 1).?;
                return &all[e.base + e.at];
            },
            .slot => return if (e.at < all.len) &all[e.at] else null,
            .dict => {
                const d = all[0];
                if (!d.isRef() or vm.heap.kind(d.asRef()) != .dict) return null;
                const entries = coll.entries(vm, d.asRef());
                if (e.at * 3 + 2 >= entries.len) return null;
                if (entries[e.at * 3 + 1] != e.key) return null;
                return &entries[e.at * 3 + 2];
            },
            .property => return null,
        }
    }

    /// Record the entry a `store_attr` at `pc` wrote. A site whose entry is live but missed,
    /// as stores that insert a new key into each fresh instance do, keeps its entry, so such
    /// stores pay for the lookup once per epoch, not once per store.
    fn rememberStore(vm: *Vm, obj: Value, key: Value, c: u32, pc: u32) Err!void {
        const epoch = vm.attr_epoch;
        if (!obj.isRef()) return;
        if (vm.attrSite(c, pc, vm.cellHeader(refOf(obj)).cls) != null) return;
        const plain = try object.plainInstanceStore(vm, obj, key) orelse return;
        if (vm.attr_epoch != epoch) return;
        claimSite(&vm.attr_sites, c, pc, plain.cls).* = .{
            .epoch = epoch,
            .code = c,
            .pc = pc,
            .key = key,
            .cls = plain.cls,
            .at = plain.at,
            .base = plain.base,
            .where = plain.where,
        };
    }

    /// Record the method a `load_method` at `pc` found, with the inline attribute count below
    /// which the receiver's class leaves it unshadowed: the key's place among the shared keys,
    /// or their count when the key is not one of them. Only instances leave a site, and a
    /// lookup that ran Python leaves none, which `epoch` from before it detects.
    fn rememberMethod(
        vm: *Vm,
        receiver: Value,
        key: Value,
        method: Value,
        site: Site,
        epoch: u64,
    ) void {
        if (!receiver.isRef()) return;
        if (vm.cellHeader(refOf(receiver)).kind != .instance) {
            vm.rememberBuiltinMethod(receiver, key, method, site, epoch);
            return;
        }
        const cls = vm.cellHeader(refOf(receiver)).cls;
        const keys = object.sharedKeys(vm, cls);
        var unshadowed: u32 = @intCast(keys.len);
        for (keys, 0..) |k, i| if (k == key) {
            unshadowed = @intCast(i);
        };
        if (!text.isExactStr(vm, key)) return;
        if (vm.cellHeader(refOf(key)).flags & heap_mod.interned == 0) return;
        if (vm.attr_epoch != epoch) return;
        assert(unshadowed <= keys.len);
        claimSite(&vm.method_sites, site.code, site.pc, cls).* = .{
            .epoch = epoch,
            .code = site.code,
            .pc = site.pc,
            .key = key,
            .owner = cls,
            .at = unshadowed,
            .method = method,
        };
    }

    /// The `at` of a method site whose receiver is a container of an exact builtin class.
    const builtin_at = std.math.maxInt(u32);

    /// Record a method of a str, bytes, tuple, list, dict, set or frozenset of the exact
    /// builtin class. Such a receiver has no attributes of its own to shadow the method.
    fn rememberBuiltinMethod(vm: *Vm, receiver: Value, key: Value, method: Value, site: Site, epoch: u64) void {
        const hd = vm.cellHeader(refOf(receiver));
        assert(hd.kind != .instance);
        const plain = switch (hd.kind) {
            .str, .bytes, .tuple, .list, .dict, .set, .frozenset => object.isBuiltinClass(vm, hd.cls),
            else => false,
        };
        if (!plain or hd.flags & heap_mod.has_dict != 0) return;
        if (!text.isExactStr(vm, key)) return;
        if (vm.cellHeader(refOf(key)).flags & heap_mod.interned == 0) return;
        if (vm.attr_epoch != epoch) return;
        claimSite(&vm.method_sites, site.code, site.pc, hd.cls).* = .{
            .epoch = epoch,
            .code = site.code,
            .pc = site.pc,
            .key = key,
            .owner = hd.cls,
            .at = builtin_at,
            .method = method,
        };
    }

    /// Whether `v` is a `lazy_import` that a read must import first (PEP 810).
    pub fn isLazyImport(vm: *Vm, v: Value) Err!bool {
        if (!v.isRef() or vm.heap.kind(v.asRef()) != .instance) return false;
        const cls = try vm.preludeFind("_lazy_type") orelse return false;
        assert(cls.isRef());
        if (vm.heap.header(v.asRef()).cls != cls.asRef()) return false;
        vm.lazy_imports = true;
        return true;
    }

    /// Imports the lazy object a read of `key` in `ns` found and pushes the result, which
    /// replaces it in `ns`. The read's site stays uncached, so a later read checks again.
    fn reifyRead(vm: *Vm, ns: u32, key: Value, lazy: Value, next: u32) Err!void {
        assert(ns != 0);
        assert(lazy.isRef());
        const outcome = vm.preludeCall("_lazy_reify", &.{ .ref(ns), key, lazy }) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        switch (outcome) {
            .value => |v| vm.push1(0, v, next),
            .frame => |f| {
                vm.commit(0, &.{}, next);
                vm.enter(f, .call, 0);
            },
            .none => unreachable,
        }
    }

    fn loadGlobal(vm: *Vm, frame: u32, key: Value, site: Site) Err!void {
        const next = site.next;
        const globals = vm.heap.field(frame, F.globals).asRef();
        if (try coll.dictGet(vm, globals, key)) |v| {
            if (try vm.isLazyImport(v)) return vm.reifyRead(globals, key, v, next);
            if (vm.heap.header(globals).cls == vm.class(.dict)) try vm.rememberGlobal(globals, site, key);
            return vm.push1(0, v, next);
        }
        // Globals of a dict subclass answer through `__getitem__`, so `__missing__` applies.
        if (vm.heap.header(globals).cls != vm.class(.dict)) {
            const outcome = vm.preludeCall("_load_global", &.{ .ref(globals), key }) catch |err| switch (err) {
                error.TailCall => try vm.prepareTail(),
                else => return err,
            };
            switch (outcome) {
                .value => |v| vm.push1(0, v, next),
                .frame => |f| {
                    vm.commit(0, &.{}, next);
                    vm.enter(f, .call, 0);
                },
                .none => unreachable,
            }
            return;
        }
        if (try vm.builtinsGet(globals, key)) |v| {
            try vm.rememberGlobal(globals, site, key);
            return vm.push1(0, v, next);
        }
        return vm.nameError(key);
    }

    /// The frame's `__build_class__` from its builtins, as CPython's LOAD_BUILD_CLASS finds it.
    /// The prelude defines classes before it exports its own.
    fn buildClass(vm: *Vm, frame: u32) Err!Value {
        const globals = vm.heap.field(frame, F.globals).asRef();
        assert(globals != 0);
        if (try vm.builtinsGet(globals, vm.name(.__build_class__))) |v| return v;
        if (globals == vm.roots.prelude) return vm.preludeValue("__build_class__");
        return vm.raiseMsg(.NameError, "__build_class__ not found");
    }

    pub fn builtinsGet(vm: *Vm, globals: u32, key: Value) Err!?Value {
        const b = try coll.dictGet(vm, globals, vm.name(.__builtins__));
        if (b) |bv| {
            if (bv.isRef() and vm.heap.kind(bv.asRef()) == .module) {
                return coll.dictGet(vm, object.moduleDict(vm, bv.asRef()), key);
            }
            if (bv.isRef() and vm.heap.kind(bv.asRef()) == .dict) return coll.dictGet(vm, bv.asRef(), key);
        }
        return coll.dictGet(vm, vm.roots.builtins, key);
    }

    pub fn namesDict(vm: *Vm, frame: u32) u32 {
        const l = vm.heap.field(frame, F.locals).*;
        if (l.isRef()) return l.asRef();
        return vm.heap.field(frame, F.globals).asRef();
    }

    fn loadName(vm: *Vm, frame: u32, key: Value, site: Site) Err!void {
        const next = site.next;
        const ns = vm.namesDict(frame);
        const globals = vm.heap.field(frame, F.globals).asRef();
        // Module code reads its globals, so the `load_global` cache serves it too.
        const cacheable = ns == globals and vm.heap.header(globals).cls == vm.class(.dict);
        if (try coll.dictGetAny(vm, ns, key)) |v| {
            if (vm.heap.kind(ns) == .dict and try vm.isLazyImport(v)) return vm.reifyRead(ns, key, v, next);
            if (cacheable) try vm.rememberGlobal(globals, site, key);
            return vm.push1(0, v, next);
        }
        if (ns != globals) {
            if (try coll.dictGet(vm, globals, key)) |v| {
                if (try vm.isLazyImport(v)) return vm.reifyRead(globals, key, v, next);
                return vm.push1(0, v, next);
            }
        }
        if (try vm.builtinsGet(globals, key)) |v| {
            if (cacheable) try vm.rememberGlobal(globals, site, key);
            return vm.push1(0, v, next);
        }
        return vm.nameError(key);
    }

    fn storeName(vm: *Vm, frame: u32, key: Value, site: Site) Err!void {
        const next = site.next;
        const ns = vm.namesDict(frame);
        if (vm.heap.kind(ns) == .dict and object.classOf(vm, .ref(ns)) == vm.class(.dict)) {
            try coll.dictSet(vm, ns, key, vm.peek(1));
            if (ns == vm.heap.field(frame, F.globals).asRef()) try vm.rememberGlobal(ns, site, key);
            return vm.commit(1, &.{}, next);
        }
        // A metaclass `__prepare__` namespace runs its own `__setitem__`.
        return vm.dispatchVoid(1, ops.setItem(vm, .ref(ns), key, vm.peek(1)), next);
    }

    fn loadMethod(vm: *Vm, key: Value, site: Site) Err!void {
        const next = site.next;
        const receiver = vm.peek(1);
        const epoch = vm.attr_epoch;
        if (try object.lookupMethod(vm, receiver, key)) |method| {
            vm.rememberMethod(receiver, key, method, site, epoch);
            vm.commit(1, &.{ method, receiver }, next);
            return;
        }
        // A method through `super` passes its receiver without a bound method, and charges
        // the unit of fuel `object.getAttr` would.
        if (receiver.isRef() and vm.heap.kind(receiver.asRef()) == .super) {
            if (try object.superMethod(vm, receiver, key)) |pair| {
                try vm.charge(1);
                vm.commit(1, &pair, next);
                return;
            }
        }
        const outcome = object.getAttr(vm, receiver, key) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        switch (outcome) {
            .value => |v| {
                try vm.rememberModuleAttr(receiver, key, site);
                vm.commit(1, &.{ v, .empty }, next);
            },
            .frame => |f| {
                vm.commit(1, &.{}, next);
                vm.enter(f, .method, 0);
            },
            .none => unreachable,
        }
    }

    /// Record where a module attribute that `load_method` read lives in the module's dict,
    /// when the dict holds the same interned key there.
    fn rememberModuleAttr(vm: *Vm, receiver: Value, key: Value, site: Site) Err!void {
        if (!receiver.isRef() or vm.cellHeader(refOf(receiver)).kind != .module) return;
        const d = object.moduleDict(vm, refOf(receiver));
        const ev = vm.cellValues(d)[coll.D.entries];
        if (ev == .none) return;
        const at = try coll.dictIndex(vm, d, key) orelse return;
        if (coll.entries(vm, d)[at * 3 + 1] != key) return;
        claimSite(&vm.method_sites, site.code, site.pc, d).* = .{ .epoch = vm.attr_epoch, .code = site.code, .pc = site.pc, .key = key, .owner = d, .entries = refOf(ev), .at = at };
    }

    /// A `load_method` that a site answers: a module's attribute, which charges as `getAttr`
    /// does, or an instance's method. Returns the fuel charged, or 0 to leave it to `exec`.
    fn quickMethod(vm: *Vm, r: *Regs) u8 {
        const recv = r.vals[r.s - 1];
        if (!recv.isRef()) return 0;
        const c = r.codeOff();
        // The set holds the site's entries for several receiver classes.
        for (siteSet(&vm.method_sites, c, r.pc)) |*e| {
            if (e.epoch != vm.attr_epoch or e.code != c or e.pc != r.pc) continue;
            const charged = vm.methodHit(r, e, recv);
            if (charged != 0) return charged;
        }
        return 0;
    }

    /// `quickMethod` for the live entry `e` of the site, or 0 when it does not answer `recv`.
    inline fn methodHit(vm: *Vm, r: *Regs, e: *const MethodSite, recv: Value) u8 {
        const hd = vm.cellHeader(refOf(recv));
        const rv = vm.cellValues(refOf(recv));
        if (e.method == .empty) {
            if (hd.kind != .module or rv[0] != makeRef(e.owner)) return 0;
            if (vm.cellValues(e.owner)[coll.D.entries] != makeRef(e.entries)) return 0;
            const g = vm.cellValues(e.entries);
            const at = e.at * 3;
            if (at + 2 >= g.len or g[at + 1] != e.key) return 0;
            r.vals[r.s - 1] = g[at + 2];
            r.vals[r.s] = .empty;
            r.s += 1;
            return 2;
        }
        if (hd.cls != e.owner) return 0;
        if (hd.kind != .instance) {
            // A builtin receiver of the recorded class, as `rememberBuiltinMethod` admits it.
            if (e.at != builtin_at or hd.flags & heap_mod.has_dict != 0) return 0;
            r.vals[r.s - 1] = e.method;
            r.vals[r.s] = recv;
            r.s += 1;
            return 1;
        }
        if (e.at == builtin_at) return 0;
        // An inline instance with no more attributes than the site allows cannot shadow the
        // method. An instance whose attributes moved to a dict takes the slow path.
        const count = rv[0];
        if (count != .empty and !(count.isSmall() and count.asSmall() <= e.at)) return 0;
        r.vals[r.s - 1] = e.method;
        r.vals[r.s] = recv;
        r.s += 1;
        return 1;
    }

    fn containsOp(vm: *Vm, negate: bool, next: u32, pc: u32) Err!void {
        const outcome = ops.contains(vm, vm.peek(1), vm.peek(2)) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        switch (outcome) {
            .value => |v| vm.push1(2, .boolean((v == .true) != negate), next),
            .frame => |f| {
                vm.commit(2, &.{}, next);
                vm.enter(f, if (negate) .negate else .call, 0);
            },
            .none => unreachable,
        }
        _ = pc;
    }

    fn unpack(vm: *Vm, before: u32, after: ?u32, next: u32, pc: u32) Err!void {
        const seq = vm.peek(1);
        if (try coll.iterItems(vm, seq)) |items| {
            const count = before + (after orelse 0);
            if (after == null and items.len != count) return vm.unpackError(items.len, count, false);
            if (after != null and items.len < count) return vm.unpackError(items.len, count, true);
            if (after) |a| {
                const middle = try coll.newList(vm, items[before .. items.len - a]);
                // Re-read the items: the list allocation can move them.
                const again = (try coll.fastItems(vm, vm.peek(1))).?;
                var out: [256]Value = undefined;
                if (count + 1 > out.len) return vm.raiseMsg(.SyntaxError, "too many expressions in star-unpacking assignment");
                var n: u32 = 0;
                var i: u32 = @intCast(again.len);
                while (i > again.len - a) {
                    i -= 1;
                    out[n] = again[i];
                    n += 1;
                }
                out[n] = middle;
                n += 1;
                var j: u32 = before;
                while (j > 0) {
                    j -= 1;
                    out[n] = again[j];
                    n += 1;
                }
                return vm.commit(1, out[0..n], next);
            }
            // The items replace the sequence on the stack, last item deepest, as `commit`
            // would push them. Nothing allocates, so `items` stays in place.
            const frame = vm.roots.frame;
            const v = vm.frameValues(frame);
            const base = vm.sp() - 1;
            assert(base + items.len <= v.len);
            for (items, 0..) |item, i| v[base + items.len - 1 - i] = item;
            vm.setFrameInt(frame, F.sp, base + @as(u32, @intCast(items.len)));
            vm.setFrameInt(frame, F.pc, next);
            return;
        }
        return vm.preludeUnpack(before, after, next, pc);
    }

    fn preludeUnpack(vm: *Vm, before: u32, after: ?u32, next: u32, pc: u32) Err!void {
        // The prelude turns the iterable into a list. The instruction then runs again on it.
        const a: Value = if (after) |x| Value.small(x).? else .none;
        const outcome = try vm.preludeCall("_unpack", &.{ vm.peek(1), Value.small(before).?, a });
        switch (outcome) {
            .value => |v| vm.commit(1, &.{v}, pc),
            .frame => |f| {
                vm.commit(1, &.{}, pc);
                vm.enter(f, .redo, pc);
            },
            .none => unreachable,
        }
        _ = next;
    }

    fn unpackError(vm: *Vm, got: usize, want: u32, star: bool) Err {
        if (star) return vm.raiseFmt(.ValueError, "not enough values to unpack (expected at least {d}, got {d})", .{ want, got });
        if (got > want) return vm.raiseFmt(.ValueError, "too many values to unpack (expected {d}, got {d})", .{ want, got });
        return vm.raiseFmt(.ValueError, "not enough values to unpack (expected {d}, got {d})", .{ want, got });
    }

    fn forIter(vm: *Vm, target: u32, next: u32) Err!void {
        const it = vm.peek(1);
        const outcome = ops.next(vm, it) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        switch (outcome) {
            .value => |v| {
                if (v == .empty) return vm.commit(1, &.{}, target);
                vm.push1(0, v, next);
            },
            .frame => |f| {
                vm.commit(0, &.{}, next);
                const mode: Mode = if (vm.heap.field(f, F.gen).* != .none) .iternext else .iternext;
                vm.enter(f, mode, target);
            },
            .none => unreachable,
        }
    }

    fn callOp(vm: *Vm, argc: u32, names: ?u32, next: u32) Err!void {
        const kwn: u32 = if (names) |n| object.tupleLen(vm, n) else 0;
        const extra: u32 = @intFromBool(names != null);
        const all = vm.top(argc + 1 + extra);
        const callee = all[0];
        const args = all[1 .. 1 + argc];
        if (names == null and argc == 1 and callee == Value.ref(vm.class(.int))) {
            // `int(s)` for a short decimal string, as `call.callClassInner` reads it.
            const s = if (text.isExactStr(vm, args[0])) text.slice(vm, args[0]) else "";
            if (num.smallDecimal(s)) |n| if (Value.small(n)) |v| {
                try vm.charge(1);
                return vm.push1(argc + 1, v, next);
            };
        }
        if (names == null) if (try vm.callNative(callee, .empty, args, .{ .pop = argc + 1, .next = next })) return;
        if (names == null) if (try vm.callBuiltinClass(callee, args, .{ .pop = argc + 1, .next = next })) return;
        const outcome = call_mod.prepareStack(vm, callee, .empty, args, if (names) |n| .ref(n) else .none) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        _ = kwn;
        try vm.finishCall(argc + 1 + extra, outcome, next);
    }

    fn callMethod(vm: *Vm, argc: u32, next: u32) Err!void {
        const all = vm.top(argc + 2);
        const method = all[0];
        const receiver = all[1];
        const args = all[2..];
        if (try vm.callNative(method, receiver, args, .{ .pop = argc + 2, .next = next })) return;
        const outcome = (if (receiver == .empty)
            call_mod.prepareStack(vm, method, .empty, args, .none)
        else
            call_mod.prepareStack(vm, method, receiver, args, .none)) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        try vm.finishCall(argc + 2, outcome, next);
    }

    /// How a call instruction commits: the values it pops and the instruction that follows.
    const Commit = struct { pop: u32, next: u32 };

    /// A call of a native with positional arguments, as `call.prepareWith` runs it without
    /// building its outcome. Returns false for any other callee.
    fn callNative(vm: *Vm, callee: Value, receiver: Value, args: []const Value, at: Commit) Err!bool {
        if (!callee.isRef() or vm.cellHeader(refOf(callee)).kind != .native) return false;
        const nv = vm.cellValues(refOf(callee));
        const bound = nv[1];
        // A bound native called with a receiver prepends it, which `prepareWith` handles.
        if (bound != .empty and receiver != .empty) return false;
        const index: u32 = @intCast(num_fast.smallOf(nv[0]).?);
        const self = if (bound != .empty) bound else receiver;
        const v = natives.call(vm, index, .{ .self = self, .pos = args }) catch |err| switch (err) {
            error.TailCall => {
                try vm.finishCall(at.pop, try vm.prepareTail(), at.next);
                return true;
            },
            else => return err,
        };
        vm.push1(at.pop, v, at.next);
        return true;
    }

    /// A call of a class of `type` whose `__new__` and `__init__` are native, such as
    /// `str(i)`, `float(i)` or an exception class, with positional arguments. It runs both as
    /// `call.callClassInner` does: `__new__`'s result whatever its class, and `__init__` only
    /// on an instance of the class, skipping `object.__init__`. The class's two methods stay
    /// in `class_sites` while no class dict changes. Returns false for any other callee.
    fn callBuiltinClass(vm: *Vm, callee: Value, args: []const Value, at: Commit) Err!bool {
        if (!callee.isRef()) return false;
        const cls = refOf(callee);
        const hd = vm.cellHeader(cls);
        // `type(x)` and a metaclass's `__call__` take `call.callClassInner`.
        if (hd.kind != .class or hd.cls != vm.class(.type) or cls == vm.class(.type)) return false;
        const site = &vm.class_sites[cacheSlot(cls, 0, class_site_len)];
        if (site.epoch != vm.attr_epoch or site.cls != cls) {
            const epoch = vm.attr_epoch;
            const found = try object.lookupClass(vm, cls, vm.name(.__new__)) orelse return false;
            const new = if (found.isRef() and vm.cellHeader(refOf(found)).kind == .staticmethod)
                vm.cellValues(refOf(found))[0]
            else
                found;
            if (!new.isRef() or vm.cellHeader(refOf(new)).kind != .native) return false;
            var init: Value = .empty;
            if (try object.lookupClass(vm, cls, vm.name(.__init__))) |i| {
                if (!i.isRef() or vm.cellHeader(refOf(i)).kind != .native) return false;
                if (!natives.isObjectInit(@intCast(num_fast.smallOf(vm.cellValues(refOf(i))[0]).?))) {
                    // A metaclass with its own `__init__` finishes in the prelude.
                    if (object.isSubclass(vm, cls, vm.class(.type))) return false;
                    init = i;
                }
            }
            if (vm.attr_epoch != epoch) return false;
            site.* = .{ .epoch = epoch, .cls = cls, .new = new, .init = init };
        }
        assert(vm.cellHeader(refOf(site.new)).kind == .native);
        const init = site.init;
        const instance = natives.construct(vm, site.new, cls, .{ .pos = args }, init == .empty) catch |err| switch (err) {
            error.TailCall => {
                try vm.finishCall(at.pop, try vm.prepareTail(), at.next);
                return true;
            },
            else => return err,
        };
        if (init == .empty or !object.isInstance(vm, instance, cls)) {
            vm.push1(at.pop, instance, at.next);
            return true;
        }
        const index: u32 = @intCast(num_fast.smallOf(vm.cellValues(refOf(init))[0]).?);
        _ = natives.call(vm, index, .{ .self = instance, .pos = args }) catch |err| switch (err) {
            // A native `__init__` that needs Python runs it as the class call's init frame.
            error.TailCall => {
                const outcome = try vm.prepareTail();
                switch (outcome) {
                    .frame => |f| {
                        vm.setFrameInt(f, F.mode, @backingInt(Mode.init));
                        vm.heap.field(f, F.extra).* = instance;
                        try vm.finishCall(at.pop, outcome, at.next);
                    },
                    else => vm.push1(at.pop, instance, at.next),
                }
                return true;
            },
            else => return err,
        };
        vm.push1(at.pop, instance, at.next);
        return true;
    }

    fn callEx(vm: *Vm, has_kwargs: bool, next: u32) Err!void {
        const n: u32 = if (has_kwargs) 3 else 2;
        const all = vm.top(n);
        const callee = all[0];
        const args_tuple = all[1];
        const kwargs = if (has_kwargs) all[2] else Value.none;
        const items = object.tupleItems(vm, args_tuple.asRef());
        const outcome = call_mod.prepare(vm, callee, .empty, items, kwargs) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        try vm.finishCall(n, outcome, next);
    }

    fn finishCall(vm: *Vm, pop: u32, outcome: Outcome, next: u32) Err!void {
        switch (outcome) {
            .value => |v| vm.push1(pop, v, next),
            .none => vm.commit(pop, &.{}, next),
            .frame => |f| {
                vm.commit(pop, &.{}, next);
                vm.enter(f, vm.preparedMode(f), 0);
            },
        }
    }

    fn beforeWith(vm: *Vm, next: u32) Err!void {
        const mgr = vm.peek(1);
        const exit = try object.lookupSpecial(vm, mgr, vm.name(.__exit__)) orelse {
            return vm.raiseFmt(.TypeError, "'{s}' object does not support the context manager protocol", .{object.typeName(vm, mgr)});
        };
        const enter_ = try object.lookupSpecial(vm, mgr, vm.name(.__enter__)) orelse {
            return vm.raiseFmt(.TypeError, "'{s}' object does not support the context manager protocol (missed __enter__ method)", .{object.typeName(vm, mgr)});
        };
        const outcome = call_mod.prepare(vm, enter_, .empty, &.{}, .none) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        switch (outcome) {
            .value => |v| vm.commit(1, &.{ exit, v }, next),
            .none => unreachable,
            .frame => |f| {
                vm.commit(1, &.{exit}, next);
                vm.enter(f, .call, 0);
            },
        }
    }

    fn beforeAsyncWith(vm: *Vm, next: u32) Err!void {
        const mgr = vm.peek(1);
        const exit = try object.lookupSpecial(vm, mgr, vm.name(.__aexit__)) orelse {
            return vm.raiseFmt(.TypeError, "'{s}' object does not support the asynchronous context manager protocol", .{object.typeName(vm, mgr)});
        };
        const enter_ = try object.lookupSpecial(vm, mgr, vm.name(.__aenter__)) orelse {
            return vm.raiseFmt(.TypeError, "'{s}' object does not support the asynchronous context manager protocol", .{object.typeName(vm, mgr)});
        };
        const outcome = call_mod.prepare(vm, enter_, .empty, &.{}, .none) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        switch (outcome) {
            .value => |v| vm.commit(1, &.{ exit, v }, next),
            .none => unreachable,
            .frame => |f| {
                vm.commit(1, &.{exit}, next);
                vm.enter(f, .call, 0);
            },
        }
    }

    fn withExit(vm: *Vm, next: u32) Err!void {
        const exit = vm.peek(1);
        const outcome = call_mod.prepare(vm, exit, .empty, &.{ .none, .none, .none }, .none) catch |err| switch (err) {
            error.TailCall => try vm.prepareTail(),
            else => return err,
        };
        switch (outcome) {
            .value, .none => vm.commit(1, &.{}, next),
            .frame => |f| {
                vm.commit(1, &.{}, next);
                vm.enter(f, .discard, 0);
            },
        }
    }

    fn pushBlock(vm: *Vm, frame: u32, handler: i64, level: u32) Err!void {
        const c = vm.codeOf(frame);
        const bp = vm.frameInt(frame, F.bp);
        if (bp >= vm.codeInt(c, C.blocksize)) return vm.raiseMsg(.SystemError, "too many nested blocks");
        vm.heap.field(frame, F.head + 2 * bp).* = Value.small(handler).?;
        vm.heap.field(frame, F.head + 2 * bp + 1).* = Value.small(level).?;
        vm.setFrameInt(frame, F.bp, bp + 1);
    }

    fn raiseOp(vm: *Vm, n: u32) Err!void {
        if (n == 0) {
            if (vm.roots.handled == .none) return vm.raiseMsg(.RuntimeError, "No active exception to reraise");
            vm.roots.exc = vm.roots.handled;
            vm.reraise = true;
            vm.commit(0, &.{}, vm.frameInt(vm.roots.frame, F.pc));
            return error.Raise;
        }
        const cause = if (n == 2) vm.peek(1) else Value.empty;
        const exc = vm.peek(n);
        const instance = try object.makeException(vm, exc);
        if (instance == .empty) {
            // Instantiating a class needs its constructor to run first.
            return vm.dispatch(0, vm.preludeCall("_raise_from", &.{ exc, if (cause == .empty) Value.none else cause, .boolean(cause != .empty) }), vm.frameInt(vm.roots.frame, F.pc), 0);
        }
        if (cause != .empty) try object.setCause(vm, instance, cause);
        vm.commit(n, &.{}, vm.frameInt(vm.roots.frame, F.pc));
        return vm.throw(instance);
    }

    /// Raise the exception instance `e` with the handled exception as its context.
    pub fn throw(vm: *Vm, e: Value) Err {
        object.setContext(vm, e, vm.roots.handled);
        vm.roots.exc = e;
        vm.reraise = false;
        vm.reraise_op = false;
        return error.Raise;
    }

    pub fn raiseMsg(vm: *Vm, cls: Cls, msg: []const u8) Err {
        if (debug_raise) std.debug.print("raise {s}: {s}\n", .{ @tagName(cls), msg });
        const s = text.newStr(vm, msg) catch |err| return err;
        const e = object.newException(vm, vm.class(cls), &.{s}) catch |err| return err;
        return vm.throw(e);
    }

    pub fn raiseFmt(vm: *Vm, cls: Cls, comptime fmt: []const u8, args: anytype) Err {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        return vm.raiseMsg(cls, msg);
    }

    pub fn raiseWith(vm: *Vm, cls: Cls, args: []const Value) Err {
        const e = object.newException(vm, vm.class(cls), args) catch |err| return err;
        return vm.throw(e);
    }

    pub fn typeError(vm: *Vm, comptime fmt: []const u8, args: anytype) Err {
        return vm.raiseFmt(.TypeError, fmt, args);
    }

    fn nameError(vm: *Vm, key: Value) Err {
        const n = text.slice(vm, key);
        if (debug_raise) std.debug.print("raise NameError: {s}\n", .{n});
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "name '{s}' is not defined", .{n}) catch return vm.raiseMsg(.NameError, "name is not defined");
        const s = try text.newStr(vm, msg);
        const e = try object.newException(vm, vm.class(.NameError), &.{s});
        try object.setExcAttr(vm, e, vm.name(.name), key);
        return vm.throw(e);
    }

    /// The UnboundLocalError of a local variable instruction, whose operand is `index`.
    fn unboundLocal(vm: *Vm, c: u32, index: u32) Err {
        const n = object.tupleItems(vm, vm.heap.field(c, C.varnames).asRef())[index - vm.localsBase(c)];
        return vm.raiseFmt(.UnboundLocalError, "cannot access local variable '{s}' where it is not associated with a value", .{text.slice(vm, n)});
    }

    /// The name of the cell or free variable `index` of code `c`.
    fn derefName(vm: *Vm, c: u32, index: u32) Value {
        const cells = vm.heap.field(c, C.cellvars).asRef();
        const ncells = object.tupleLen(vm, cells);
        if (index < ncells) return object.tupleItems(vm, cells)[index];
        const frees = vm.heap.field(c, C.freevars).asRef();
        assert(index - ncells < object.tupleLen(vm, frees));
        return object.tupleItems(vm, frees)[index - ncells];
    }

    fn unboundDeref(vm: *Vm, c: u32, index: u32) Err {
        const cells = vm.heap.field(c, C.cellvars).asRef();
        const ncells = object.tupleLen(vm, cells);
        if (index < ncells) {
            const n = object.tupleItems(vm, cells)[index];
            return vm.raiseFmt(.UnboundLocalError, "cannot access local variable '{s}' where it is not associated with a value", .{text.slice(vm, n)});
        }
        const n = object.tupleItems(vm, vm.heap.field(c, C.freevars).asRef())[index - ncells];
        return vm.raiseFmt(.NameError, "cannot access free variable '{s}' where it is not associated with a value in enclosing scope", .{text.slice(vm, n)});
    }

    // Returns and unwinding.

    /// Leave the current frame with `value`, delivering it as the frame's mode asks.
    pub fn returnValue(vm: *Vm, value: Value) Err!void {
        const frame = vm.roots.frame;
        if (vm.heap.field(frame, F.gen).* != .none) return call_mod.generatorReturn(vm, value);
        return vm.deliver(frame, value);
    }

    /// Pop `frame` and hand its result to the caller.
    pub fn deliver(vm: *Vm, frame: u32, value: Value) Err!void {
        const mode: Mode = @fromBackingInt(@as(u8, @intCast(vm.frameInt(frame, F.mode))));
        const back = vm.heap.field(frame, F.back).*;
        // Validate before popping: an `__init__` that returned a value raises in its frame.
        if (mode == .init and value != .none) {
            return vm.raiseFmt(.TypeError, "__init__() should return None, not '{s}'", .{object.typeName(vm, value)});
        }
        if (mode == .top or mode == .report) {
            const status = if (mode == .report) vm.report_status else 0;
            // The hooks' frame exists before the pop, so a collection retries the return whole.
            const hooks = try vm.exitHooks();
            vm.roots.frame = 0;
            vm.depth -= 1;
            return vm.finish(hooks, status);
        }
        if (mode == .first or mode == .hash) return vm.deliverProtocol(frame, mode, value);
        if (capi.enabled and mode == .capi) return vm.deliverCapi(frame, value);
        const extra = vm.heap.field(frame, F.extra).*;
        const arg = vm.frameInt(frame, F.arg);
        vm.heap.field(frame, F.back).* = .none;
        vm.roots.frame = back.asRef();
        vm.depth -= 1;
        vm.reclaim(frame);
        switch (mode) {
            .call, .iternext, .gen_call => vm.pushResult(value),
            .send => vm.pushResult(value),
            .discard => {},
            .init, .import => vm.pushResult(extra),
            .redo => {
                vm.pushResult(value);
                vm.setFrameInt(vm.roots.frame, F.pc, arg);
            },
            .method => {
                vm.pushResult(value);
                vm.pushResult(.empty);
            },
            .negate => vm.pushResult(.boolean(value != .true)),
            .jump => vm.setFrameInt(vm.roots.frame, F.pc, arg),
            .top, .report, .first, .hash, .capi => unreachable,
        }
    }

    /// Pop a `first` or `hash` frame. Its result completes the operation, or a prelude
    /// helper resumes it. The helper's frame exists before the pop, so a collection retries
    /// the return whole.
    fn deliverProtocol(vm: *Vm, frame: u32, mode: Mode, value: Value) Err!void {
        assert(mode == .first or mode == .hash);
        const back = vm.heap.field(frame, F.back).*;
        assert(back != .none);
        const caller = back.asRef();
        const pop: u32 = if (mode == .first) 2 else 0;
        var result = value;
        var helper: u32 = 0;
        if (mode == .first) {
            if (value == .not_implemented) {
                const s = vm.frameInt(caller, F.sp);
                const cv = vm.frameValues(caller);
                const arg = vm.frameInt(frame, F.arg);
                helper = try ops.resumeFirst(vm, arg, cv[s - 2], cv[s - 1]);
            }
        } else if (try ops.hashResult(vm, value)) |hv| {
            result = hv;
        } else {
            const outcome = try vm.preludeCall("_hash_result", &.{value});
            assert(outcome == .frame);
            helper = outcome.frame;
        }
        vm.heap.field(frame, F.back).* = .none;
        vm.roots.frame = caller;
        vm.depth -= 1;
        vm.reclaim(frame);
        vm.setFrameInt(caller, F.sp, vm.sp() - pop);
        if (helper != 0) return vm.enter(helper, .call, 0);
        vm.pushResult(result);
    }

    /// Pop a `.capi` frame and record its result for the nested run, which stops (law X5).
    fn deliverCapi(vm: *Vm, frame: u32, value: Value) void {
        const back = vm.heap.field(frame, F.back).*;
        vm.heap.field(frame, F.back).* = .none;
        vm.roots.frame = if (back == .none) 0 else back.asRef();
        vm.depth -= 1;
        vm.reclaim(frame);
        capi.delivered(vm, value);
    }

    /// How a nested run that C started ended.
    pub const CapiEnd = enum { returned, raised, fuel, memory, done };

    /// Run the prepared `frame` to its return inside a C call, for the C API (law X5). The
    /// loop never pauses, preempts, rings the alarm, runs finalizers or switches threads, so
    /// the C frame below it never waits. A returned value goes to `capi.delivered`, and an
    /// exception stays in `roots.exc`. When the fuel runs out or the run ends, the frames
    /// above the caller's are dropped, and the instruction that called C ends the run.
    pub fn runCapi(vm: *Vm, frame: u32) CapiEnd {
        comptime assert(capi.enabled);
        // Collections move frames, so the caller's frame is found by depth, not by offset.
        const depth = vm.depth;
        vm.enter(frame, .capi, 0);
        capi.setStopping(vm, false);
        defer capi.setStopping(vm, false);
        while (!capi.stopping(vm)) {
            if (vm.done != null or vm.fuel == 0) {
                vm.dropFramesTo(depth);
                vm.unwinding = false;
                vm.roots.exc = .none;
                return if (vm.done != null) .done else .fuel;
            }
            const outcome = if (vm.unwinding) blk: {
                const before = vm.fuel;
                vm.fuel -= 1;
                break :blk vm.unwind() catch |err| refund(vm, err, before);
            } else if (vm.tracing()) vm.traceStep() else vm.hot(0);
            outcome catch |err| switch (err) {
                error.NeedGc => if (!capi.rerun(vm)) {
                    vm.tail_frame = 0;
                    vm.throw_into = .none;
                    vm.throw_via = .none;
                    vm.repr_depth = 0;
                    if (!vm.collect()) {
                        if (vm.unwinding and vm.roots.exc == vm.roots.memory_error) return .memory;
                        if (!vm.raiseMemory()) return .memory;
                    }
                },
                error.Raise => vm.beginUnwind(),
                error.TailCall => unreachable,
                error.Entered => {},
                error.Limit => vm.fuel = 0,
            };
        }
        assert(vm.depth == depth);
        return if (vm.roots.exc != .none) .raised else .returned;
    }

    /// Pop the frames above the frame at `depth`, which a nested run of C left unfinished.
    fn dropFramesTo(vm: *Vm, depth: u32) void {
        comptime assert(capi.enabled);
        assert(vm.depth >= depth);
        while (vm.depth > depth and vm.roots.frame != 0) {
            const back = vm.heap.field(vm.roots.frame, F.back).*;
            vm.heap.field(vm.roots.frame, F.back).* = .none;
            vm.roots.frame = if (back == .none) 0 else back.asRef();
            vm.depth -= 1;
        }
    }

    /// Return a popped frame's cell to the heap when it is the newest cell and nothing refers
    /// to it, so a call that allocates nothing else leaves no garbage.
    fn reclaim(vm: *Vm, frame: u32) void {
        if (vm.tail_frame != 0) return;
        const hd = vm.heap.header(frame);
        assert(hd.kind == .frame);
        if (hd.flags & heap_mod.escaped != 0 or hd.id != 0) return;
        if (vm.heap.field(frame, F.gen).* != .none) return;
        // A frame below other cells waits for the next frame of its size.
        if (frame + hd.size != vm.heap.top) return vm.heap.keepFrame(frame);
        vm.heap.dropFrame(frame);
    }

    fn pushResult(vm: *Vm, value: Value) void {
        const frame = vm.roots.frame;
        const s = vm.sp();
        vm.frameValues(frame)[s] = value;
        vm.setFrameInt(frame, F.sp, s + 1);
    }

    /// Unwind the current exception through handler blocks and frames.
    fn unwind(vm: *Vm) Err!void {
        const frame = vm.roots.frame;
        assert(frame != 0);
        const reported = vm.heap.header(frame).flags & heap_mod.traced_exc != 0;
        if (reported) {
            vm.heap.header(frame).flags &= ~heap_mod.traced_exc;
        } else if (!vm.reraise) try object.addTraceback(vm, vm.roots.exc, frame);
        vm.reraise = false;
        const silent = vm.reraise_op;
        vm.reraise_op = false;
        const traced = vm.tracing() and vm.heap.header(frame).flags & heap_mod.traced_call != 0 and vm.traceable(frame);
        if (!reported and !silent and traced) {
            if (try vm.traceException(frame, "exception")) return;
        }
        var bp = vm.frameInt(frame, F.bp);
        while (bp > 0) {
            bp -= 1;
            const handler = vm.heap.field(frame, F.head + 2 * bp).asSmall();
            const level: u32 = @intCast(vm.heap.field(frame, F.head + 2 * bp + 1).asSmall());
            vm.setFrameInt(frame, F.bp, bp);
            if (handler < 0) {
                vm.roots.handled = vm.frameValues(frame)[level];
                vm.setFrameInt(frame, F.sp, level);
                continue;
            }
            vm.setFrameInt(frame, F.sp, level);
            vm.unwinding = false;
            vm.commit(0, &.{vm.roots.exc}, @intCast(handler));
            vm.roots.exc = .none;
            return;
        }
        if (traced and vm.heap.header(frame).flags & heap_mod.traced_ret == 0) {
            if (try vm.traceException(frame, "return")) {
                vm.heap.header(frame).flags |= heap_mod.traced_ret;
                return;
            }
        }
        return vm.unwindFrame(frame);
    }

    // The exception leaves `frame`. Its caller either handles a mode's StopIteration or
    // continues unwinding.
    fn unwindFrame(vm: *Vm, frame: u32) Err!void {
        const mode: Mode = @fromBackingInt(@as(u8, @intCast(vm.frameInt(frame, F.mode))));
        // A generator's StopIteration becomes a RuntimeError first (PEP 479), so it never
        // ends the loop that drives the generator.
        if (vm.heap.field(frame, F.gen).* != .none) try call_mod.generatorRaised(vm, frame);
        const e = vm.roots.exc;
        if (mode == .top) return vm.uncaught(e);
        if (capi.enabled and mode == .capi) {
            // The exception stays in `roots.exc` for C, which receives it as its error.
            const back = vm.heap.field(frame, F.back).*;
            vm.heap.field(frame, F.back).* = .none;
            vm.roots.frame = if (back == .none) 0 else back.asRef();
            vm.depth -= 1;
            vm.unwinding = false;
            capi.setStopping(vm, true);
            return;
        }
        if (mode == .report) {
            // The reporter itself failed. End the run without another report.
            vm.roots.frame = 0;
            vm.done = .{ .status = 1 };
            vm.unwinding = false;
            vm.flush();
            return;
        }
        const back = vm.heap.field(frame, F.back).asRef();
        const arg = vm.frameInt(frame, F.arg);
        vm.heap.field(frame, F.back).* = .none;
        vm.roots.frame = back;
        vm.depth -= 1;
        const is_stop = object.isInstance(vm, e, vm.class(.StopIteration));
        if (mode == .iternext and is_stop) {
            vm.unwinding = false;
            vm.roots.exc = .none;
            return vm.commit(1, &.{}, arg);
        }
        if (mode == .send and is_stop) {
            vm.unwinding = false;
            vm.roots.exc = .none;
            const value = object.stopValue(vm, e);
            return vm.commit(1, &.{value}, arg);
        }
        // The caller adds its own traceback entry as the exception passes through.
    }

    fn uncaught(vm: *Vm, e: Value) Err!void {
        if (object.isInstance(vm, e, vm.class(.SystemExit))) {
            const hooks = vm.exitHooks() catch |err| switch (err) {
                error.NeedGc => {
                    vm.reraise = true;
                    return err;
                },
                else => return err,
            };
            vm.unwinding = false;
            vm.roots.exc = .none;
            return vm.dispatchExit(e, hooks);
        }
        vm.report_status = 1;
        const outcome = vm.preludeCall("_report", &.{e}) catch |err| switch (err) {
            // A retry unwinds again from the top frame, which adds no second entry.
            error.NeedGc => {
                vm.reraise = true;
                return err;
            },
            else => return vm.reportFailed(),
        };
        vm.unwinding = false;
        vm.roots.exc = .none;
        vm.roots.frame = 0;
        vm.depth -= 1;
        switch (outcome) {
            .frame => |f| {
                vm.enter(f, .report, 0);
                vm.heap.field(f, F.back).* = .none;
            },
            else => {
                vm.flush();
                vm.done = .{ .status = 1 };
            },
        }
    }

    /// The reporter could not start: end the run with status 1 and a fixed message.
    fn reportFailed(vm: *Vm) void {
        vm.unwinding = false;
        vm.roots.exc = .none;
        vm.roots.frame = 0;
        vm.depth = 0;
        vm.write(2, "error: the uncaught exception could not be reported\n") catch {};
        vm.done = .{ .status = 1 };
    }

    fn dispatchExit(vm: *Vm, e: Value, hooks: ?u32) Err!void {
        const raw = object.exitCode(vm, e);
        // A bool is an int, so `sys.exit(False)` exits with status 0.
        const code_value: Value = if (raw.isBool()) Value.small(@intFromBool(raw == .true)).? else raw;
        if (code_value.isSmall()) {
            vm.roots.frame = 0;
            return vm.finish(hooks, @truncate(@as(u64, @bitCast(code_value.asSmall()))));
        }
        if (code_value == .none) {
            vm.roots.frame = 0;
            return vm.finish(hooks, 0);
        }
        // The report's frame ends in `deliver`, which starts the hooks then.
        if (hooks != null) vm.exit_hooks_ran = false;
        vm.report_status = 1;
        const outcome = try vm.preludeCall("_report_exit", &.{code_value});
        vm.roots.frame = 0;
        switch (outcome) {
            .frame => |f| {
                vm.enter(f, .report, 0);
                vm.heap.field(f, F.back).* = .none;
            },
            else => {
                vm.flush();
                vm.done = .{ .status = 1 };
            },
        }
    }

    /// The frame of the prelude's `_exit_hooks`, which waits for non-daemon threads and runs
    /// the atexit callbacks as CPython's finalization does, or null once they started.
    fn exitHooks(vm: *Vm) Err!?u32 {
        if (vm.exit_hooks_ran) return null;
        const outcome = try vm.preludeCall("_exit_hooks", &.{});
        vm.exit_hooks_ran = true;
        return switch (outcome) {
            .frame => |f| f,
            else => null,
        };
    }

    /// End the run with `status`, after the hooks' frame when there is one. The current frame
    /// is already gone.
    fn finish(vm: *Vm, hooks: ?u32, status: u8) void {
        assert(vm.roots.frame == 0);
        if (hooks) |f| {
            assert(vm.exit_hooks_ran);
            vm.report_status = status;
            vm.enter(f, .report, 0);
            vm.heap.field(f, F.back).* = .none;
            return;
        }
        vm.flush();
        vm.done = .{ .status = status };
    }

    /// Flush `sys.stdout` and `sys.stderr` buffers kept in Python. The natives write through.
    pub fn flush(vm: *Vm) void {
        _ = vm;
    }

    /// Write to the run's output. Output past `max_output` is dropped.
    pub fn write(vm: *Vm, fd: u8, bytes: []const u8) Err!void {
        const out = if (fd == 2 and !vm.stderr_to_stdout) &vm.stderr else &vm.stdout;
        const room = vm.max_output -| @as(u32, @intCast(vm.stdout.items.len + vm.stderr.items.len));
        const n = @min(room, bytes.len);
        out.appendSlice(vm.gpa, bytes[0..n]) catch return error.NeedGc;
    }

    /// Start running `source` as the `__main__` module.
    pub fn start(vm: *Vm, source: []const u8, filename: []const u8) Err!void {
        const module = try builtins.mainModule(vm, filename);
        const unit = imports.compileSource(vm, source, filename, false) catch |err| switch (err) {
            error.Raise => return vm.syntaxAtTop(),
            else => return err,
        };
        const frame = try call_mod.moduleFrame(vm, unit, object.moduleDict(vm, module.asRef()));
        vm.roots.frame = 0;
        vm.enter(frame, .top, 0);
        vm.heap.field(frame, F.back).* = .none;
    }

    fn syntaxAtTop(vm: *Vm) Err!void {
        // A syntax error in the main source reports as CPython reports it, then ends the run.
        const e = vm.roots.exc;
        vm.roots.exc = .none;
        const outcome = try vm.preludeCall("_report", &.{e});
        switch (outcome) {
            .frame => |f| {
                vm.roots.frame = 0;
                vm.enter(f, .report, 0);
                vm.heap.field(f, F.back).* = .none;
            },
            else => vm.done = .{ .status = 1 },
        }
    }
};
