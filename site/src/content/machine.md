# Machine design

The SDK installs JavaScript and a private filesystem. The [OS proposal](https://github.com/wevm/zembed/tree/main/specs/core/000-overview) extends that boundary to jobs that combine several programs.

**Scheduling.** The proposed [kernel](https://github.com/wevm/zembed/tree/f602298/specs/core/001-kernel/research) assigns each wait a unique ticket. A matching ticket authorizes a task to resume. A separate receipt records whether an external operation committed.

**Files.** An owner serves reads from memory. A [store](#stores) saves changed pieces, a directory and an authenticated record that selects the current version. Restore verifies every piece before it replaces the owner.

**Recovery.** The [store](https://github.com/wevm/zembed/tree/main/specs/core/005-store/research) publishes private files and edit receipts together. The proposed [handoff design](https://github.com/wevm/zembed/tree/main/specs/core/004-handoff/research) also preserves execution state and reply order. The application handles [external calls](#recovery).

> **Program proposals**
>
> The designs include a [shell](https://github.com/wevm/zembed/tree/f602298/specs/shell/000-overview), [Python](https://github.com/wevm/zembed/tree/f602298/specs/python/000-overview) and host commands. None ships in this edition.
