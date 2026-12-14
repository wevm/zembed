# Python on the Rust host

`Os::create_lite` installs only the programs in `os::Create::programs`. Register `os::python()`
for the embedded interpreter. Add `os::fs()` to share private files under `/work`.
Neither program grants access to host files, executables or packages.

```sh
# Run the source and private script example from the checkout.
cargo run --example python
```

The [example](examples/python.rs) passes text and arguments to `os.py().exec`.
It then runs `double.py` with `os.py().command`. The first argument must name `python` or
`python3`. Both calls return `stdout`, `stderr` and an exit `code`. Check `code` before using output.

Each invocation starts without optional packages. Set `packages` on `os::python::Exec` or
`os::python::Command` to select embedded packages for that invocation. Each input or file reply
must fit in 256 KiB of JSON. Fuel defaults to 10,000,000 units or the lower view ceiling.

Use `os.scope` to narrow file permissions or lower the fuel ceiling. A program list of
`Some(vec!["py".into()])` keeps Python but denies all files. Rust serializes Python runs across
owners because the interpreter shares its buffers.

The [shell example](examples/shell.rs) registers `os::sh()` and `os::python()` together.
Keep both `sh` and `py` in a scope to run `python` or `python3` as standalone commands.
The shell rejects pipelines and redirections on Python commands before it runs the script.

## Live shell files

The [live shell example](examples/live.rs) registers `os::fs()`, `os::sh()` and a mount.
`os.sh.exec` claims the worker once on the first live request, which fences earlier sessions.
Worker errors stop the script without a retry or rollback.

`Grants::new` disables `list` and `remove`. Enable `read` and `list` for `ls /w` or `ls /w/dir`.
Listings contain sorted, unique visible names and fit both `max_bytes` and 65,536 bytes.
`rm -f /w/a` requires `read`, `write` and `remove`. It ignores a missing file only on the initial read.

```rust
    // Append creates the file. Replacement requires an existing revision.
    let source = "printf A >> /w/a; cat /w/a; printf B > /w/a; cat /w/a";
    let result = os.sh.exec(source)?;
    assert_eq!(result.stdout, b"AB");
```

## Direct jobs

The [jobs example](examples/jobs.rs) registers `os::sh()` for `yes`, `xargs`, `sleep`, `timeout`
and `gtimeout`. A positive sleep or a timeout requires `permissions.clock`, which defaults to false.
Bare Wasm denies timers.

`os.command.exec` also runs `mv`, `rm -f` and `ls` on the private volume without `os::fs()`.
`mv` requires read and write access to the source and write access to the destination.
`ls` lists visible entries in the current directory by default.

`limits.timer_ms` accepts zero through 86,400,000 milliseconds and defaults to the maximum.
Scopes can lower the ceiling. An explicit permission set without `clock: true` removes timer access.

```sh
# Run the direct commands and a trusted handler.
cargo run --example jobs
```

## Portable jobs

`Os::create_stored` and `Os::restore_stored` use a `Store` for checkpoints, not permissions.
Set `Options::grants` separately on both calls. `Machine::spawn_script` accepts up to 4096 source
bytes without stdin or host access. Portable `python` requires grant 4 and `sh` requires grant 8.

```sh
# Transfer a checkpoint after one step and print the resumed job's stdout.
cargo run --example recovery -- create-python | cargo run --example recovery -- resume-python
cargo run --example recovery -- create-sh | cargo run --example recovery -- resume-sh
```
