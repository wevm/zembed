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

This is a narrower choice than a new instruction set. A wider opcode earns its space only
when it removes common dispatches without a separate protocol for conversion, retry or resume.

## Evidence

The [hybrid experiment][record] compared 144 subtraction programs with a stack model.
Reading the first operand twice changed `12:-31:37` to `0:-31:37`. Addition alone would
miss an exchange of the two inputs.

Run `zig build jsdiff -Djscase=register-coercion`. The [case](../../../../tests/js/basics.js#L80-L88)
uses numbers, BigInts and objects that log conversions. [Register.lower](../../018-cells/lean/Execution.lean)
proves equivalence for a supplied operation in the model. It does not check which byte
sequences the [rewriter](../../../../src/peephole.zig) chooses.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L165-L190
