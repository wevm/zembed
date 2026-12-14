# The proposed machine design

Today the SDK installs JavaScript and the host coordinates everything outside a cell. The [OS proposal](https://github.com/wevm/zembed/tree/f602298/specs/core/000-overview) extends that boundary to jobs that combine several programs. The designs below describe research, not callable SDK methods.

Imagine a job that searches a log, appends a result and waits for approval. Three questions determine whether another worker can finish it safely.

**Which work can resume?** The [kernel](https://github.com/wevm/zembed/tree/f602298/specs/core/001-kernel/research) pairs a wait with a ticket. A late append reply can confirm a write without waking a different job that now occupies the same slot.

**Which file changed?** A [volume](https://github.com/wevm/zembed/tree/f602298/specs/core/002-volume/research) checks the revision from lookup. Otherwise an append can overwrite a peer’s edit while the first read travels back. The [file prototype](https://github.com/wevm/zembed/tree/f602298/specs/core/003-files/research) shares unchanged pages across versions and keeps open files distinct from names.

**Which replies did the program see?** The [handoff experiment](https://github.com/wevm/zembed/tree/f602298/specs/core/004-handoff/research) shows that sorting replies by call ID can change the next edit. The [store prototype](https://github.com/wevm/zembed/tree/f602298/specs/core/005-store/research) publishes the workspace, execution state and receipts together. Until then, the application owns [recovery](#recovery).

> **Program proposals**
>
> The designs include a [shell](https://github.com/wevm/zembed/tree/f602298/specs/shell/000-overview), [Python](https://github.com/wevm/zembed/tree/f602298/specs/python/000-overview), host commands and direct file access. None ships in this edition.
