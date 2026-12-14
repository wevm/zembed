# HTTPS requests

Grant an exact hostname and bind a transport to the machine. Neither a transport nor a program alone grants access. A scope can remove hosts but cannot add them back.

**Example: run a local service.**

The [TypeScript example](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/network.ts) maps `local.test` to a private loopback listener. It uses HTTP only for that fixture. [Zig](https://github.com/wevm/zembed/blob/main/examples/network.zig) and [Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/network.rs) use offline services.

The TypeScript example prints `200 ok`. Its guest receives `[111,107]`, the two bytes of `ok`. The host opens a SQLite database and supplies the example's `local(db, port)` adapter.

```ts
// Bind one host and use a distinct identity for each operation.
await using os = await Os.create({
  host: local(db, port),
  permissions: { net: ['local.test'] },
})

const reply = await os.net.request({ id: 'read', method: 'GET', url: 'https://local.test/' })
console.log(reply.status, new TextDecoder().decode(reply.body))

const run = await os.js.exec({
  networkId: 'run',
  source: `text((await tools.fetch('https://local.test/')).body)`,
})
console.log(run)
```

### Limit the guest

Supply a host, `permissions.net` and a fresh run ID. Manual cells and restored sessions do not dispatch through this adapter. Remove `fetch` from the allowed tools to disable guest requests without removing the host API.

Each fresh run permits one GET attempt within ten seconds. Redirects share five hops and 65,536 response body bytes. Use a unique run ID of 1 to 240 printable ASCII characters without double quotes or backslashes.

### Request binary data

The SDK accepts GET, HEAD, POST and PUT when the transport lists them. Use lowercase DNS names without ports, credentials or fragments. Responses preserve duplicate headers, status, reason, protocol, final URL and redirect count. HTTP errors still return responses.

TypeScript accepts `argv` and `stdin` instead of a request. Zig accepts `.input.command` and Rust offers `net.command`. The curl and wget subsets return bytes without opening files. Git discovery returns raw advertisements. Supply protocol packets for upload or receive. The adapter does not negotiate a pack.

Direct exchanges default to ten seconds, five redirects and 65,536 bytes per body direction across all hops. The maxima are 60 seconds, ten redirects and 1 MiB per direction. Pass any earlier job deadline. Stop the transport on cancellation, timeout or close.

### Run a network job

Register `network('curl')`, `network('wget')` or `network('git')` from `zembed/programs` on the owner. These tag 4 [jobs](#jobs) require live grants and a host journal. Pass a distinct `networkId` at spawn and grant the destination and method separately. Rust uses `exec_async` or `wait_async` for network jobs.

Each job permits one exchange within ten seconds of spawn. The kernel reserves one third of remaining I/O per body direction, up to 65,524 bytes each. It leaves the rest for output. Forks and portable jobs cannot use the transport.

`limits.networkRequests` defaults to 1,024 fresh sends per owner. Direct calls, guest calls, jobs and redirects share the count. A scope can lower the absolute ceiling. A saved reply costs no send. A zero limit disables requests, including replay.

### Keep the quota across restarts

Provision one SQLite owner per tenant and machine. Set its lifetime ceiling once. Each new hop must fit both that ceiling and the current scope. The journal commits the charge and pending claim together before transport starts.

```ts
// Provision once on Node. Never use create as a fallback after a failed reopen.
import { Net } from 'zembed'

const options = { owner: 'project', path: 'net.db' }
Net.sqlite({ ...options, create: 100 }).close()

// On each start, pass the journal to local(db, port) or spread it into a trusted host.
using db = Net.sqlite(options)
```

Zig exposes `Net.Sqlite.create` and `reopen` with `-lsqlite3`. Pass `journal.host()` to the owner. Rust exposes `os::net::SqliteJournal` with the `sqlite` feature. Delegate `Host::claim` and `Host::finish` to it. Bare Wasm needs an external durable host.

SQLite can replay a committed reply while another writer holds the database. A pending claim still returns `uncertain` until the writer commits its outcome. A fresh claim rechecks the key under the writer lock before it spends a slot.

Keep the database and its journal files private and outside guest mounts. They contain request and response bytes. Never roll them back, delete pending rows or replace the owner after a crash. A lost reply can mean the service accepted the POST. Never retry it under a new ID.

### Keep authority in the host

1. Bind the transport to a tenant and policy version. Recheck resolved addresses, TLS, service and destination on every hop. Disable automatic redirects, retries, ambient proxies and cookies.
2. Select credentials only under separate authority. Strip secrets from responses before saving or delivering them. Keep credentials out of URLs, plans, logs and guest state.
3. Bound headers and streaming body bytes before buffering. Charge all jobs against the owner's remaining quotas. Grant host paths, environment names and external callbacks separately.
4. Atomically insert a durable claim per owner, effect ID and hop. Compare the exact plan and binding on collision. Separate guest and direct ID namespaces. Only a fresh insert permits dispatch.
5. Save the outcome before delivery. Return the saved outcome on replay. Report an unresolved claim as `uncertain` even after a restart. Never expire it to retry a POST.
6. Preserve existing effect identities and journal rows across host restarts. Give new work distinct IDs. Refuse recovery without the surviving journal or with an incompatible binding.

> **A receipt is not a continuation.**
>
> The host journal records each hop. Neither [forks](#forks) nor [durable jobs](#durable-jobs) retain the live transport.
