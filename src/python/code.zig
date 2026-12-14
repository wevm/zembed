//! Python stack bytecode. Branch targets are absolute instruction offsets in Code.
//! The host keeps the source and compilation arena alive for the lifetime of Code.

pub const Code = struct {
    instructions: [16384]Instruction = undefined,
    len: u32 = 0,
};

pub const Instruction = struct {
    op: Op,
    text: []const u8 = "",
    arg: u32 = 0,
    line: u32 = 0,
};

pub const Op = enum {
    // Push a constant. Numbers hold decimal source text, strings hold decoded bytes.
    none,
    boolean, // Arg is 0 or 1.
    integer,
    float,
    string,
    load, // Push the binding named by text, with global and builtin fallback.
    load_local, // Push only a local binding. Missing means UnboundLocalError.
    store, // Pop into the current namespace under text.
    pop,
    dup, // Duplicate the top value.
    list, // Replace arg values with a list in source order.
    dict, // Replace arg key-value pairs with a dict in source order.
    attribute, // Replace receiver with its attribute named by text.
    index, // Replace receiver and index with the element.
    set_index, // Pop value, index, receiver in that order.
    // Replace callable and arg values with the result. If text is "file", the last
    // value counts in arg and supplies the file keyword for print, as in sys.stderr.
    call,
    unary, // Replace operand with result of text operator.
    binary, // Replace left and right with result of text operator.
    jump, // Jump to arg.
    jump_false, // Pop condition and jump to arg if false.
    iter, // Replace iterable with iterator.
    next, // Push next item above iterator, or pop exhausted iterator and jump to arg.
    import_module, // Push module named by text.
    // Push function named by text and skip to arg. The following param ops name its
    // arguments in order. Execution starts after those ops in a fresh frame.
    function,
    param,
    ret, // Pop return value, unwind frame including iterators and open contexts.
    setup_except, // Save stack depth. On error restore depth, push exception, jump to arg.
    end_except, // Remove the handler after normal execution of the try body.
    match_except, // Peek exception. Jump to arg on mismatch with class named by text.
    raise, // Pop and raise exception. Also used to propagate unmatched exceptions.
    enter_with, // Peek file and register it for cleanup on exit, exception or return.
    exit_with, // Close and unregister innermost file. No operand stack effect.
    halt, // End this module.
    begin_comp, // Arg links the last target in this lexical scope.
    bind_comp, // Arg links the previous target, or zero.
    collect_list, // Append the element and jump to the innermost iterator.
    collect_dict, // Insert the pair and jump to the innermost iterator.
    end_comp, // Restore the enclosing frame and push the collection.
};
