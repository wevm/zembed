# PY-002. Source

**The compiler accepts a complete UTF-8 module before any instruction in that module runs.**

## Motivation

A syntax error at the end of a module must prevent its initial writes.

## Design

```text
source bytes -> tokens and indentation -> bounded blocks -> bytecode
```

Use ASCII identifiers, spaces for indentation, single-line quoted strings and decimal numbers.
Expressions include calls, attributes, indexing, arithmetic, comparisons, short-circuit logic, lists and dictionaries.

Statements include assignment, imports, conditionals, loops, functions, returns, exceptions and file contexts.
List and dictionary comprehensions accept successive `for name in iterable` and `if condition` clauses.
The compiler excludes classes, generators, closures and arbitrary keyword arguments. `print` accepts `file`.

## Laws and invariants

Limit source to 64 KiB per module. Reject invalid UTF-8 and NUL. Roll back the instruction count on failure.

## Alternatives

Line-by-line evaluation could commit a prefix before the parser encounters an error.

## Verification

The [syntax case](../../../tests/python/run.ts) compares failures and file contents after execution.

## References

[Lexer](../../../src/python/lexer.zig) and [compiler](../../../src/python/compiler.zig)

### Prior art

[Lexical analysis](https://docs.python.org/3.13/reference/lexical_analysis.html) defines logical lines and indentation.
