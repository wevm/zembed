# Recovering after a worker stops

The snapshot describes the cell. Only the application can establish whether an external operation finished. Keep a durable journal alongside each snapshot.

1. Record the tenant, run, call ID, operation and input before dispatch. Persist the matching snapshot and the record of intent before starting the effect.
2. Commit the reply or error before delivering it to the cell. Record delivery order separately from call IDs. Save the next checkpoint with its journal position.
3. At recovery, match the pending call to the journal. Deliver a recorded outcome once. If intent exists without an outcome, report uncertainty and reconcile before continuing.

For example, an approval service may accept a request just before the worker stops. A pending promise alone cannot distinguish acceptance from a lost request. Do not submit it again on that evidence.

> **Application contract**
>
> The [host contract](https://github.com/wevm/zembed/tree/f602298/specs/javascript/032-sandbox) assigns durable records, tenant identity and snapshot authentication to the application. The SDK does not provide a database.
