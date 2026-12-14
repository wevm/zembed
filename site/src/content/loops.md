# How loops resume

The native interpreter can build temporary register programs for loops that run often. It can keep fields in registers and avoid intermediate allocations when no other code can observe them.

The engine still charges for the calls and branches the loop takes. Application code can choose short slices for responsiveness without changing the total fuel for the same work.

> **Further reading**
>
> [Transient tiering](https://github.com/wevm/zembed/tree/f602298/specs/javascript/014-transient-tiering), [fuel](https://github.com/wevm/zembed/tree/f602298/specs/javascript/013-fuel) and the [engine specification index](https://github.com/wevm/zembed/tree/f602298/specs).
