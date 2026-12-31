// Supply a deterministic clock and random source for reproducible runs in a web image, which
// `ZEMBED_IMAGE=web blood/tools/host.sh swift` links, as Rust needs its `web` feature.
import Zembed

// These fixed values suit replay, not cryptographic use.
let runtime = try await Runtime.create(
  Create(
    tools: [javascript()],
    clock: Clock(wall: { 1_700_000_000_000 }, monotonic: { 42 }),
    random: Random(number: { 0.25 }) { bytes in
      for index in bytes.indices { bytes[index] = 7 }
      return true
    }))
let source = """
  text([Date.now(), performance.now(), Math.random()]);
  text(crypto.getRandomValues(new Uint8Array(1))[0]);
  """
// Fresh runs and manual cells read the same sources.
let fresh = try await runtime.js.exec(source)
let state = try runtime.js.spawn(source).state
let expected: [Output] = [.text("[1700000000000,0,0.25]"), .text("7")]
precondition(state.status == .ok)
precondition(state.events == expected.map(Event.output))
precondition(fresh.output == expected)
print(state.events)
