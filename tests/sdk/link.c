// link.c: a program for macOS that `repo run link` links on any host with Zig's linker.
//
// The linker has read two names of the library wrong: a thread-local variable whose initial value
// had lost the end of its name, and the start of `__TEXT`. Both programs linked, and no Mac ran them.
// The library leaves SQLite to the Mac.

#include "zembed.h"

int main(void) {
    zembed_runtime_release(0);
    return 0;
}
