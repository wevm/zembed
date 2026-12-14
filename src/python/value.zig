//! Values borrow the machine arena until the next invocation. Integers stop at 64 bits.
pub const Error = error{
    OutOfMemory,
    LimitExceeded,
    SyntaxError,
    TypeError,
    ValueError,
    AttributeError,
    IndexError,
    KeyError,
    OverflowError,
    ImportError,
    ZeroDivisionError,
    NameError,
    UnboundLocalError,
    FileNotFoundError,
    PermissionError,
    OSError,
    RuntimeError,
    EOFError,
    StopIteration,
    AssertionError,
    Busy,
    Stale,
    Uncertain,
    ModuleNotFoundError,
};

pub const Entry = struct { key: []const u8, value: Value };
pub const Range = struct { start: i64, stop: i64, step: i64 };
pub const File = struct { path: []const u8, mode: []const u8, closed: bool = false, data: []const u8 = "" };
pub const Iterator = struct { input: Value, pos: i64 = 0, len: i64 };
pub const Method = struct { receiver: Value, name: []const u8 };

pub const Value = union(enum) {
    none,
    boolean: bool,
    int: i64,
    float: f64,
    str: []const u8,
    list: []const Value,
    dict: []const Entry,
    range: Range,
    module: []const u8,
    builtin: []const u8,
    function: u32,
    method: *const Method,
    dict_get: []const Entry,
    file: *File,
    frame: *const Value,
    grouped: []const Value,
    table: *const Value,
    stream: []const u8,
    iterator: *Iterator,
    exception: Error,
};
