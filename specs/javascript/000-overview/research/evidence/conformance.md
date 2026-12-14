# Count the selected tests as well as the passes

**A smaller selection can look like a language improvement.** The [runner][runner] hashes
the selected paths. It follows the active set of [djs at 21eda41a][djs] against the
[pinned Test262 revision][suite]. Changing the selection requires a separate decision.

Both paths below end at 100%. Only one keeps the original questions.

```text
                  39,365 selected paths
                38,253 pass + 1,112 fail
                            |
             +--------------+---------------+
             |                              |
    Fix the engine                  Drop failures (control)
             |                              |
    39,365 / 39,365                 38,253 / 38,253
             |                              |
      same path hash                 changed path hash
             |                              |
       comparable                    reject comparison
```

At [f9bc401][pass], the same 39,365 cases went from 1,112 expected failures to zero failures.
The changes included [sparse arrays](../../../023-arrays-and-collections/research/),
script bindings, iterator closing and observable coercion order. The result covers the active
set only. Excluded tests and host APIs do not enter the denominator.

## Use a separate oracle for each boundary

Run `zig build test262` with `-Dtest262=` pointing to the pinned suite. A negative case must
fail in the right phase with the right error. An asynchronous case must signal completion.
Returning without an exception cannot establish either property.

Run [library cases](../../../../../tests/lib/README.md) on the native and Wasm images separately.
At [e63a225][web], both extended images passed 4,197 Web Platform Test cases and 65,536
byte pairs. The Web cases included 4,036 URL vectors. They do not count as additional
language tests or certify browser compatibility.

At [9b38263][node], three failures distinguished opaque URL spaces, POSIX path import
identity and timer promises. Check values and object identity. Two exports can return the
same strings yet break a program that compares their references.

[runner]: ../../../../../tools/test262.zig
[djs]: https://github.com/earendil-works/djs/blob/21eda41a0258f8a9501971e0ecf0936f5e5fecdc/tests/test262.toml
[suite]: https://github.com/tc39/test262/tree/7ab7fafa0003f73fc85c1b95d88094d33f7eb8bd
[pass]: https://github.com/wevm/zembed/commit/f9bc40165bd5e3577586ff63f18b8390bc8d7092
[web]: https://github.com/wevm/zembed/commit/e63a225c981f132dd92e6eb11ea9ef90211cd802
[node]: https://github.com/wevm/zembed/commit/9b38263d0910c7dbfed055a60190c6ab233bf734
