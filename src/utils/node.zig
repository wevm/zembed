//! SH-020. Private metadata slots replace nano 3bd6e6f9 psh-utils filesystem handles.

/// The host owns each unique name, state and disjoint link buffer for the whole call.
/// A slot grants inspection. Only writable slots grant edits, never to descendants.
pub const Node = struct {
    name: []const u8,
    state: *State,
    writable: bool = false,
    link: []u8 = &.{},

    pub const State = struct {
        kind: enum { absent, directory, file, symlink } = .absent,
        mode: u12 = 0,
        link_len: u32 = 0,
    };
};
