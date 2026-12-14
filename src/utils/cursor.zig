//! The utility write cursor follows the partial write contract in specs/shell/015-cursor.
const assert = @import("std").debug.assert;

/// Return the first byte to offer after the host delivers one acknowledgment.
pub fn advance(sent: u32, total: u32, count: u32) error{Invalid}!u32 {
    // W3. Check the old offset before subtraction and the remaining size before addition.
    if (sent > total or count == 0 or count > total - sent) return error.Invalid;

    // W1 and W2. Only the count advances the cursor, even after the pipe drains.
    const next = sent + count;
    assert(next > sent);
    assert(next <= total);
    return next;
}
