# PY-001. Invocation

**Both command names select one fresh interpreter without a host search.**

## Motivation

The invocation determines the source, the first argument and the remaining input stream.

## Design

```text
python | python3     source              argv[0]
-c text              text                -c
-m a.b               a/b.py              a/b.py
path                 private file        path
-                    stdin               -
no arguments         stdin               empty string
```

`exec` prepends `python3 -c`. The command consumes the selector and leaves subsequent arguments intact.
The host supplies finite text. Stdin source consumes that stream before execution.

## Laws and invariants

Each run starts with a fresh namespace, package selection and streams. An absolute executable name never selects a host interpreter.

## Alternatives

A shell would add quoting, expansion and lookup to a literal argument vector.

## Verification

[Command cases](../../../tests/python/run.ts) compare both names with CPython 3.13.5. They strip its temporary directory prefix from filenames.

## References

[Machine startup](../../../src/python/root.zig)

### Prior art

[Interface options](https://docs.python.org/3.13/using/cmdline.html#interface-options) define argument consumption.
