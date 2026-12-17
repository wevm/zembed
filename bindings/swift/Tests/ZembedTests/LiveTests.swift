// Live mounts through the Swift API: claims fence older sessions, saved replies replay after a
// peer writes, and the claiming view's grants bound each effect.
import Foundation
import Testing
import Zembed

let original = LiveBinding(tenant: "team", provider: "local", workspace: "project", incarnation: "one")

/// One serialized worker over one file, which applies the core's decision to each effect.
actor Journal: LiveWorker {
  var actual = original
  var epoch: UInt32 = 0
  var file = LiveReply(bytes: Array("A".utf8), revision: 1)
  var entries: [String: (request: LiveRequest, reply: LiveReply)] = [:]
  var calls: [String] = []

  func rebind(_ binding: LiveBinding) { actual = binding }

  func binding() async throws -> LiveBinding { actual }

  func claim(_ expected: LiveBinding, grants: LiveGrants) async throws -> UInt32 {
    calls.append("claim \(grants.read) \(grants.write) \(grants.maxBytes)")
    guard expected == actual else { throw LiveError.denied }
    epoch += 1
    return epoch
  }

  func execute(epoch: UInt32, _ request: LiveRequest) async throws -> LiveReply {
    calls.append("\(request.op) \(request.id) \(request.path)")
    let prior = entries[request.id]
    let action = Live.decide(
      LiveObservation(
        binding: true, epoch: epoch == self.epoch,
        exact: prior.map { $0.request.op == request.op && $0.request.bytes == request.bytes } ?? false,
        record: prior == nil ? .vacant : .saved,
        revision: (request.expectedRevision ?? file.revision) == file.revision, append: request.op == .append))
    switch action {
    case .replay: return prior!.reply
    case .fenced: throw LiveError.fenced
    case .commit: break
    default: throw LiveError.conflict
    }
    let base = request.op == .replace ? [] : file.bytes
    file = LiveReply(bytes: base + request.bytes, revision: file.revision + (request.op == .read ? 0 : 1))
    entries[request.id] = (request, file)
    return file
  }
}

func append(_ id: String, _ text: String) -> LiveRequest {
  LiveRequest(id: id, path: "/w/log", op: .append, bytes: Array(text.utf8))
}

let readLog = LiveRequest(id: "read", path: "/w/log", op: .read)

@Test func liveClaimsFenceOlderSessionsAndReplaySavedReplies() async throws {
  let journal = Journal()
  let sandbox = try await Sandbox.create(
    Create(tools: [javascript(), fs(mounts: ["/w": live(binding: original, maxBytes: 16, worker: journal)])]))
  // Guest calls never reach the worker, and creation claims nothing.
  let guest = try await sandbox.js.exec(
    "try { await tools.fs.readFile('/w/log', 'utf8') } catch (e) { text(e.message) }")
  #expect(guest.output == [.text("Denied")])
  #expect(await journal.epoch == 0)
  let first = try await sandbox.fs.claim("/w")
  #expect(try await first.execute(append("b", "B")).bytes == Array("AB".utf8))
  await #expect(throws: HostError.conflict) {
    try await first.execute(LiveRequest(id: "stale", path: "/w/log", op: .replace, bytes: [88], expectedRevision: 1))
  }
  let second = try await sandbox.fs.claim("/w")
  await #expect(throws: HostError.fenced) { try await first.execute(append("b", "B")) }
  _ = try await second.execute(append("c", "C"))
  let replies = try await second.bulk([append("b", "B"), readLog])
  #expect(
    replies == [
      LiveReply(bytes: Array("AB".utf8), revision: 2), LiveReply(bytes: Array("ABC".utf8), revision: 3),
    ])
  await #expect(throws: HostError.conflict) { try await second.execute(append("b", "D")) }
  // A worker that reports another binding never delivers its reply.
  await journal.rebind(LiveBinding(tenant: "team", provider: "local", workspace: "other", incarnation: "one"))
  await #expect(throws: HostError.denied) { try await second.execute(readLog) }
  await #expect(throws: HostError.denied) { try await sandbox.fs.claim("/w") }
  await journal.rebind(original)
  #expect(
    await journal.calls == [
      "claim true true 16", "append b /log", "replace stale /log", "claim true true 16", "append b /log",
      "append c /log", "append b /log", "read read /log", "append b /log",
    ])
  sandbox.close()
  await #expect(throws: HostError.closed) { try await second.execute(readLog) }
}

@Test func liveClaimsFollowTheViewThePathAndTheCap() async throws {
  let journal = Journal()
  let sandbox = try await Sandbox.create(
    Create(tools: [fs(mounts: ["/w": live(binding: original, maxBytes: 4, worker: journal)])]))
  let reader = try sandbox.scope(Scope(permissions: Permissions(read: ["/w"], write: [])))
  let session = try await reader.fs.claim("/w")
  await #expect(throws: HostError.denied) { try await session.execute(append("b", "B")) }
  await #expect(throws: HostError.invalid) {
    try await session.execute(LiveRequest(id: "read", path: "/w/../log", op: .read))
  }
  await #expect(throws: HostError.denied) {
    try await session.execute(LiveRequest(id: "read", path: "/work/log", op: .read))
  }
  let writer = try await sandbox.fs.claim("/w")
  await #expect(throws: HostError.limit) { try await writer.execute(append("b", "12345")) }
  await #expect(throws: HostError.notFound) { try await sandbox.fs.claim("/work") }
  await #expect(throws: HostError.denied) { try await sandbox.scope(Scope(tools: [])).fs.claim("/w") }
  // A rename into the mount fails before either side changes, as across any two mounts.
  try await sandbox.fs.writeFile("/work/a", "A")
  await #expect(throws: HostError.crossDevice) { try await sandbox.fs.rename("/work/a", to: "/w/a") }
  #expect(await journal.calls == ["claim true false 4", "claim true true 4"])
}

@Test func liveDecisionsComeFromTheCore() {
  let fresh = LiveObservation(binding: true, epoch: true, exact: false, record: .vacant, revision: true, append: false)
  #expect(Live.decide(fresh) == .commit)
  var stale = fresh
  stale.revision = false
  #expect(Live.decide(stale) == .conflict)
  stale.append = true
  #expect(Live.decide(stale) == .retry)
  var saved = fresh
  saved.exact = true
  saved.record = .saved
  #expect(Live.decide(saved) == .replay)
  saved.record = .intent
  #expect(Live.decide(saved) == .uncertain)
  saved.epoch = false
  #expect(Live.decide(saved) == .fenced)
  saved.binding = false
  #expect(Live.decide(saved) == .rejectBinding)
}

/// A worker with only `execute`, which records each epoch it receives.
actor Plain: LiveWorker {
  var epochs: [UInt32] = []

  func execute(epoch: UInt32, _ request: LiveRequest) async throws -> LiveReply {
    epochs.append(epoch)
    return LiveReply(bytes: [65], revision: 1)
  }
}

@Test func liveWorkersWithOnlyExecuteTakeTheCoresEpochs() async throws {
  let worker = Plain()
  let sandbox = try await Sandbox.create(
    Create(tools: [fs(mounts: ["/w": live(binding: original, maxBytes: 16, worker: worker)])]))
  let old = try await sandbox.fs.claim("/w")
  let current = try await sandbox.fs.claim("/w")
  await #expect(throws: HostError.fenced) { try await old.execute(readLog) }
  _ = try await current.execute(readLog)
  _ = try await sandbox.fs.claim("/w").execute(readLog)
  #expect(await worker.epochs == [2, 3])
}
