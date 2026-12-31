/* Calls through function pointers that an extension supplies, from src/python/capi/cast.zig. Wasm
 * traps when a call through a pointer names a function of another type, and C extensions cast
 * callbacks freely, such as a `METH_NOARGS` function declared with one parameter. On wasm each call
 * reads the function's parameter count from `zembed_rt_arity` and passes that many words: it drops the
 * arguments past the count and passes zeros for the missing ones, as a native C calling convention
 * tolerates. */

typedef uintptr_t Word;

/* The words a call of `f` passes: its own parameter count when the arity tables hold it, else `n`. */
static int words_of(void *f, int n) {
#ifdef __wasm__
    int count = zembed_rt_arity((void (*)(void))f);
    return count < 0 || count > 4 ? n : count;
#else
    (void)f;
    return n;
#endif
}

#define CALL_WORDS(R, f, n, w) do { \
    switch (n) { \
    case 0: return ((R (*)(void))(f))(); \
    case 1: return ((R (*)(Word))(f))((w)[0]); \
    case 2: return ((R (*)(Word, Word))(f))((w)[0], (w)[1]); \
    case 3: return ((R (*)(Word, Word, Word))(f))((w)[0], (w)[1], (w)[2]); \
    default: return ((R (*)(Word, Word, Word, Word))(f))((w)[0], (w)[1], (w)[2], (w)[3]); \
    } \
} while (0)

/* Calls `f` with `n` words of `w`, and returns the word it returns. */
static Word call_word(void *f, int n, const Word *w) {
    assert(f != NULL);
    CALL_WORDS(Word, f, words_of(f, n), w);
}

static void call_nothing(void *f, int n, const Word *w) {
    assert(f != NULL);
    CALL_WORDS(void, f, words_of(f, n), w);
}

/* `CALL(f, args...)` calls a C function that returns a pointer or an int, and `CALL_VOID` one that
 * returns nothing. Each takes one to four pointers or integers. */
#define WORDS(...) ((Word[4]){__VA_ARGS__})
#define W(x) ((Word)(x))
#define CALL0(f) call_word((void *)(f), 0, WORDS(0))
#define CALL1(f, a) call_word((void *)(f), 1, WORDS(W(a)))
#define CALL2(f, a, b) call_word((void *)(f), 2, WORDS(W(a), W(b)))
#define CALL3(f, a, b, c) call_word((void *)(f), 3, WORDS(W(a), W(b), W(c)))
#define CALL4(f, a, b, c, d) call_word((void *)(f), 4, WORDS(W(a), W(b), W(c), W(d)))
#define CALL_VOID1(f, a) call_nothing((void *)(f), 1, WORDS(W(a)))
#define CALL_VOID2(f, a, b) call_nothing((void *)(f), 2, WORDS(W(a), W(b)))
