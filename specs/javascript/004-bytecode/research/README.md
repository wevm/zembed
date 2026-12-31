# Arithmetic fusion when operand conversion can call JavaScript

For two numbers, `a = b - c` needs two reads, a subtraction and a write. The interpreter
can read both frame slots directly and store the difference. If `b` supplies `valueOf`,
the same expression can suspend or throw before the write.

## Preserve the return point for the slow case

Replacing the entire sequence with one opaque native operation would leave a conversion
without a bytecode position to return to. Keeping every instruction separate makes even
ordinary numeric expressions pay for the intermediate transfers.

The compiler can retain an ordinary store as the continuation and let the numeric path
consume it directly. When the second read can fail, its own source position matters too.
The compiler must preserve the order of reads even when the destination aliases an input.

For `a = b - c`, the same store serves both paths when `a` starts at
99 and `c` holds 3.

```text
Bytecode    [reg_pair b] [get_loc c] [sub]      [set_loc a]
             |                                  ^
             |                                  |
Numbers      +-- b = 8 --> compute 8 - 3 -------+--> a = 5
             |                                  |
Object       +-- b.valueOf()                    |
                      |                         |
                      +-- returns 8 --> 8 - 3 --+
                      |
                      +-- throws --> skip store --> a stays 99

Wrong: resume after set_loc on success -> discard 5 -> a stays 99
```

This is a narrower choice than a new instruction set. A wider opcode earns its space only
when it removes common dispatches without a separate protocol for conversion, retry or resume.

## Evidence

The [hybrid experiment][record] compared 144 subtraction programs with a stack model.
Reading the first operand twice changed `12:-31:37` to `0:-31:37`. Addition alone would
miss an exchange of the two inputs.

An exception distinguishes an early store from a delayed one. Start `a` at 10. Let the
left operand's `valueOf` increment a counter and return 7. Let the right operand's conversion
throw. Catch the exception and inspect both `a` and the counter.

Node 26.13.1 and native Zembed `4bb5d02` returned `10:1`. Storing the converted left input
in the destination too early would leave `7:1`. Restarting both conversions could produce
`10:2`. This control checks expression semantics without assuming the compiler fused this site.

Run `zig build jsdiff -Djscase=register-coercion`. The [case](../../../../tests/js/basics.js#L80-L88)
uses numbers, BigInts and objects that log conversions. [Register.lower](../../018-cells/lean/Execution.lean)
proves equivalence for a supplied operation in the model. It does not check which byte
sequences the [rewriter](https://github.com/wevm/zembed/blob/v0.46.1/src/peephole.zig) chooses.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L165-L190
