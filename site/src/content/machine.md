# Machine design

The SDK runs [JavaScript](#cells) and exposes [private files](#files) directly to the host. The [OS proposal](https://github.com/wevm/zembed/tree/c36c110/specs/core/000-overview) extends that boundary to jobs that combine several programs. The designs below describe research.

**Scheduling.** The proposed [kernel](https://github.com/wevm/zembed/tree/c36c110/specs/core/001-kernel/research) assigns each wait a unique ticket. A matching ticket authorizes a task to resume. A separate receipt records whether an external operation committed.

**Files.** The [volume design](https://github.com/wevm/zembed/tree/c36c110/specs/core/002-volume/research) binds each read to the file revision at lookup. The [file prototype](https://github.com/wevm/zembed/tree/c36c110/specs/core/003-files/research) shares unchanged pages across versions and tracks open files independently of their names.

**Recovery.** The [handoff design](https://github.com/wevm/zembed/tree/c36c110/specs/core/004-handoff/research) preserves reply order separately from call IDs. The [store prototype](https://github.com/wevm/zembed/tree/c36c110/specs/core/005-store/research) publishes the workspace, execution state and receipts together. The current SDK leaves [recovery](#recovery) to the application.

> **Program proposals**
>
> A [shell](https://github.com/wevm/zembed/tree/c36c110/specs/shell/000-overview), [Python](https://github.com/wevm/zembed/tree/c36c110/specs/python/000-overview) and host commands remain proposals. The in-memory file API does not publish durable checkpoints.
