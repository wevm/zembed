# JS-004. Bytecode

**Bytecode encodes a function as a stream of instructions whose byte offsets also name branches, source positions and resume points.**

## Motivation

The compiler needs to patch an operation before it knows the final storage of a binding.
The interpreter must find the next instruction without consulting the source. A restored
frame must identify the same operation even on a host with a different pointer width.

These constraints favor small integer operands and a fixed width per operation. A separate
description of each instruction's effect lets the compiler derive operand locations without
putting every location in the instruction stream.

## Design

### Instruction boundaries

The **program counter** $p$ is a byte offset from the start of one function's stream.
An **opcode** is the first byte of an instruction. It selects an operation and its operand
layout. The remaining bytes encode immediate data or indices, never machine addresses.

```text
offset       p        p+1      p+2      p+3      p+4       next
none         opcode                                         p+1
u8           opcode   a                                     p+2
u16          opcode   a.low    a.high                       p+3
u16_u8       opcode   a.low    a.high   b                   p+4
i32          opcode   d[0]     d[1]     d[2]     d[3]       p+5
```

Multi-byte fields place the least significant byte first. Layout specifies width, not
meaning. `push_i8` interprets its byte as signed. Local, capture and constant indices address
different tables even though each occupies two bytes.

`i32` holds a signed displacement $d$. Its target is $p+5+d$, relative to the end of the
instruction. The same layout names exception handlers, iterator exits and deferred transfers.
A target must name an instruction start, not an operand or the end of the stream.

The heap records the instruction length separately from the adjacent [register map](../005-register-stack/README.md).
Constants occupy a separate array of values. Source positions form pairs of `u32` offsets,
one into the instruction stream and one into the source.

### Effects and successors

The same instruction determines both where execution can go and which values arrive
there. Operand bytes supply data to the decoder. They cannot serve as branch targets.

```mermaid
flowchart TD
    I[Opcode and operands] --> W[Width and branch displacement]
    I --> E[Inputs and outputs]
    W -->|Fallthrough or target| T[Successor offset]
    E -->|Adjust incoming depth| D[Depth for this edge]
    T --> M[Register map entry]
    D --> M
```

An **effect** describes how many expression values an instruction consumes (`pop`) and
produces (`push`) on ordinary completion. It excludes fixed frame slots. For incoming depth
$D$, the successor depth is $D-\mathrm{inputs}+\mathrm{outputs}$. A dynamic effect adds an operand count
to `pop`.

| Operation | Inputs | Outputs |
| --- | --- | --- |
| `call`, `new` | Function and `u8` arguments | One result |
| `call_method` | Receiver, function and `u8` arguments | One result |
| `super_call` | `u8` arguments | One result |
| `make_array` | `u16` elements | One array |
| `object_rest` | One value plus the low byte's key count | One object |
| `make_class` | One heritage value if the last byte is nonzero, otherwise none | Constructor and prototype |
| `get_super` | One receiver | One value, plus the retained receiver if the last byte is nonzero |

An effect is not the full read set. `iter_next` consumes nothing but needs two values in
place. `object_rest` also needs the source and the computed keys beneath its inputs. The high
byte counts those keys. Restore checks these requirements separately from the depth change.

The register pass propagates ordinary depth to fallthrough except after `jump`, `ret`,
`throw` and `throw_const_assign`. A branch normally carries the same depth. The exceptional
targets of `try_begin` and `try_finally` receive $D + 1$ and $D + 2$. The `iter_next` and
`push_resume` targets receive $D$.

The opcode table also marks **polls**, points where dispatch checks the execution budget.
Calls, construction and explicit jumps poll, including conditional jumps that fall through.
An `i32` operand alone does not imply a poll. Registering a handler costs no jump poll.

### Rewriting without losing continuations

The [compiler](../003-compiler/README.md) first replaces three-byte `ref_*` placeholders
in place. The local optimizer then follows chains of unconditional jumps, marks incoming
targets and drops redundant instructions. It maps each old start to its new offset or the
next retained start, then repairs displacements and source positions.

**Fusion** combines adjacent operations into one dispatch. The optimizer distinguishes two
representations of a local arithmetic expression. Neither permits a branch into the middle
of the operations it combines.

```text
one source position, both indices fit a byte
    [reg_math | a | b | operator]                    4 bytes
distinct source positions, binary operation
    [reg_pair | a:u16] [get_loc | b:u16] [operator]  7 bytes
```

`reg_math` packs two slot bytes into the `u16` field. Increment and decrement repeat the
same index. `reg_pair` itself is only three bytes. Native dispatch can consume all seven
bytes for numbers. Portable dispatch reads the first slot and continues at the second read.

Keeping the second read and operator preserves distinct error positions. A following
`set_loc` remains a separate instruction in both forms. If conversion calls JavaScript,
that store is a return address for the result.

### Trust boundary

Lowering assumes compiler output and reports `InvalidCode` for inconsistent reachable
depths. It is not a decoder for arbitrary bytes. Restore checks opcode tags and lengths
throughout the stream and rejects any operand byte with a valid register bound.

At starts with a valid bound, restore checks operand constraints and successor bounds. It
rejects unresolved references there. These checks establish structural conditions, not that
the compiler produced the stream or that another build assigns the same opcode numbers.

## Laws and invariants

- **Unique decoding.** An opcode determines its size independently of operands, frame state and execution path.
- **Edge agreement.** Every reachable successor must admit the depth that its edge supplies. A join cannot reinterpret an operand byte as code.
- **Continuation identity.** A rewrite must preserve the order of reads and leave a valid continuation for every operation that can return through JavaScript.
- **Pass termination.** A finite stream advances by at least one byte per decoded instruction. Jump threading follows at most 16 links per target, even in a cycle.

## Alternatives

| Encoding | Benefit | Cost |
| --- | --- | --- |
| Uniform five-byte records | Direct indexing by instruction number | Four unused bytes for each operation with no operands. |
| Variable-length integers | Short fields for small indices and nearby branches | Decoding examines operand bytes. A wider patch can force further branch relocation. |
| Fixed width per opcode | One lookup determines the next offset. Binding patches preserve width. | A short jump still costs five bytes. Instruction ordinal lookup requires a scan or index. |

The binary `reg_math` form saves three instruction bytes relative to two local reads and an
operator. `reg_pair` saves none. These counts exclude maps and metadata and do not measure
execution time.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Encoding limits | [Compile-time checks](../../../src/js/bytecode.blood) | The opcode count stays below 256 and `jump` occupies five bytes. These checks do not freeze tag assignments. |
| Binary fusion | [Lean `Register.lower`](../018-cells/lean/Execution.lean) | Proves ordered loads, conversion operands and optional destination writes for a supplied operator. It assumes no interior entry and does not parse bytes. |
| Aliasing | [Register lab](../018-cells/lean/Execution.lean) in `repo run proofs` | Compares 144 subtraction programs with a stack model across both input slots and three destination choices. |
| Conversion order | [Cell runner](../../../src/apps/conform/jsdiff.blood), [case](../../../tests/js/basics.js) and [reply](../../../tests/js/basics.out) | `register-coercion` covers numbers, big integers and objects. Conversion logs `21,5`. It does not inspect the selected encoding. |
| Restore | [Migration comparison](../../../tests/migration/check.mjs) | Compares valid native and WebAssembly continuations. It does not enumerate malformed operands or targets. |

```sh
# Check the model and exercise generated and recorded programs.
LEAN="$(command -v lean)" repo run proofs
repo run test:js:cells
repo run test:hosts
```

## References

- [Instruction definitions](../../../src/js/bytecode.blood): `Op`, `formatOf`, `effect`, `pollsOf`
- [Rewrites](../../../src/js/peephole.blood): `thread`, `drop`, `registers`, `remap`, `moveLines`
- [Depth propagation](../../../src/js/registers.blood) and [restore checks](../../../src/js/snapshot/restore.blood): `Graph.solve`, `Program.check`, `Program.edges`
- [Dispatch](../019-dispatch/README.md) and [instruction handlers](../../../src/js/run/run.blood)

### Research

[Arithmetic fusion when operand conversion can call JavaScript](research/README.md)

[Specs](../../README.md)
