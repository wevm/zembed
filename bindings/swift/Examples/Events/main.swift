// Observe a session without putting a handler on each turn.
import Zembed

let runtime = try await Runtime.create()
let session = try runtime.js.session.create()
let subscription = session.on(.text) { event in print(event) }

_ = try await session.exec("text(42)")
withExtendedLifetime(subscription) {}
