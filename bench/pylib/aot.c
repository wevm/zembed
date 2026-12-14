/* Run wasm.mjs batches on a module that wasm2c compiles ahead of time.
 * Debian trixie: sudo apt install wabt build-essential
 * From the repository root, set name to the candidate's stem and run:
 *
 *   name=v3
 *   out=zig-out/pylib
 *   dir=$out/$name.aot-build
 *   mkdir -p "$dir" &&
 *   wasm-opt --enable-bulk-memory --enable-sign-ext --enable-nontrapping-float-to-int \
 *      -Oz --strip-debug --strip-producers "$out/$name.wasm" -o "$out/$name.portable.wasm" &&
 *   wasm2c -n guest "$out/$name.portable.wasm" -o "$dir/guest.c" &&
 *   cc -O3 -s -I"$dir" -I/usr/src/wasm2c bench/pylib/aot.c "$dir/guest.c" \
 *      -l:libwasm-rt-impl.a -lm -o "$out/$name.aot" &&
 *   "$out/$name.aot" dot 1 warm
 *
 * WABT 1.0.36 rejects typed function references in some minimized modules.
 * Do not substitute a different module when translation fails.
 */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "guest.h"
#include "wasm-rt-exceptions.h"
#include "wasm-rt-impl.h"

static uint64_t nanos(clockid_t clock) {
    struct timespec ts;
    if (clock_gettime(clock, &ts)) {
        perror("clock_gettime");
        exit(1);
    }
    return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

static void batch(w2c_guest *guest, uint32_t index, uint32_t count) {
    if (w2c_guest_sample(guest, index, count)) {
        fputs("Failed workload batch.\n", stderr);
        exit(1);
    }
}

int main(int argc, char **argv) {
    static const char *const names[] = {
        "dot", "group", "plot", "json", "vectors", "rows", "line", "records",
    };
    const int warm = argc == 4 && !strcmp(argv[3], "warm");
    if (argc != 3 && !warm) {
        fputs("Expected workload and count, optionally followed by warm.\n", stderr);
        return 1;
    }
    uint32_t index = 0;
    const uint32_t length = sizeof names / sizeof *names;
    while (index < length && strcmp(names[index], argv[1])) index++;
    const uintmax_t count = strtoumax(argv[2], NULL, 10);
    if (index == length || !count || count > UINT32_MAX ||
        argv[2][strspn(argv[2], "0123456789")]) {
        fputs("Invalid workload or count.\n", stderr);
        return 1;
    }

    wasm_rt_init();
    wasm_rt_trap_t trap = wasm_rt_impl_try();
    if (trap) {
        fprintf(stderr, "Wasm trap: %s\n", wasm_rt_strerror(trap));
        return 1;
    }
    w2c_guest guest;
    wasm2c_guest_instantiate(&guest);
    batch(&guest, index, warm ? 50 : count);
    if (warm) {
        const uint64_t start = nanos(CLOCK_MONOTONIC);
        const uint64_t cpu = nanos(CLOCK_PROCESS_CPUTIME_ID);
        for (uint32_t left = count; left;) {
            const uint32_t n = left < 50 ? left : 50;
            batch(&guest, index, n);
            left -= n;
        }
        const uint64_t used = nanos(CLOCK_PROCESS_CPUTIME_ID) - cpu;
        printf("%" PRIu64 " %" PRIu64 "\n", nanos(CLOCK_MONOTONIC) - start, used);
    }
    wasm2c_guest_free(&guest);
    wasm_rt_free();
    return 0;
}
