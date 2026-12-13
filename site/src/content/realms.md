# Sharing a starting environment

A realm contains the built-in functions, prototypes and globals a cell starts with. The runtime can share an initial memory image while each cell keeps its own changes.

For example, two cells can start with the same `Set` implementation. Adding an order ID to a set in one cell does not make it visible in the other.

Use an image for common startup code, `stored` for explicit data transfer and a snapshot to continue suspended work. These mechanisms have different lifetimes.

> **Memory**
>
> Within the starting image, snapshots record changed 16-byte blocks. They store newly allocated objects separately. [Shared realms](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/specs/008-shared-realms)
