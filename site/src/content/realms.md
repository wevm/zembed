# Sharing a starting environment

A realm contains the built-in functions, prototypes and globals a cell starts with. The runtime can share an initial memory image while each cell keeps its own changes.

Use an image for common startup code, `stored` for explicit data transfer and a snapshot to continue suspended work. These mechanisms have different lifetimes.

**Example: independent globals.** Two cells start with the same `Set` implementation. Adding a value to a set in one cell does not make it visible in the other.

> **Memory**
>
> Within the starting image, snapshots record changed 16-byte blocks. They store newly allocated objects separately. [Shared realms](https://github.com/wevm/zembed/tree/f602298/specs/javascript/008-shared-realms)
