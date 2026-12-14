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

## Direct jobs

The [jobs example](examples/jobs.rs) registers `os::sh()` for `yes`, `xargs`, `sleep`, `timeout`
and `gtimeout`. A positive sleep or a timeout requires `permissions.clock`, which defaults to false.
Bare Wasm denies timers.

`limits.timer_ms` accepts zero through 86,400,000 milliseconds and defaults to the maximum.
Scopes can lower the ceiling. An explicit permission set without `clock: true` removes timer access.

```sh
# Run the direct commands and a trusted handler.
cargo run --example jobs
```
