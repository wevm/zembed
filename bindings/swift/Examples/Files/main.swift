// Edit one observed file without starting an interpreter, then read its metadata.
import Zembed

let runtime = try await Runtime.createLite(Create(tools: [fs()], files: [("/work/price.txt", Array("19".utf8))]))
let price = try await runtime.fs.readText("price.txt")
let commit = try await runtime.fs.edit(price.file, oldText: "19", newText: "21")
precondition(commit.isCommitted)
let bytes = try await runtime.fs.readFile("price.txt")
precondition(bytes == Array("21".utf8))
try await runtime.fs.mkdir("archive")
try await runtime.fs.copyFile("price.txt", to: "archive/price.txt")
try await runtime.fs.cp("archive", to: "backup", recursive: true)
let names = try await runtime.fs.readdirWithFileTypes("backup")
precondition(names == [Dirent(name: "price.txt", type: .file)])
let copied = try await runtime.fs.stat("archive/price.txt")
precondition(copied.size == 2)
try await runtime.fs.rm("archive", recursive: true)
try await runtime.fs.rmdir("backup", recursive: true)

// The volume keeps modes, times and links, as `ls -l` and `test -x` read them.
try await runtime.fs.chmod("price.txt", mode: 0o600)
try await runtime.fs.utimes("price.txt", atime: 0, mtime: 1)
try await runtime.fs.symlink("price.txt", path: "latest")
try await runtime.fs.link("price.txt", path: "copy.txt")
let stat = try await runtime.fs.stat("latest")
precondition(stat.mode == 0o100_600 && stat.mtimeMs == 1000 && stat.nlink == 2)
let link = try await runtime.fs.lstat("latest")
precondition(link.type == .symlink)
print(stat.mode, stat.mtimeMs, stat.nlink)

// A GitHub mount pins its tree and preloads at an async create. A harness routes its requests,
// as this fetch does with a one-file repository whose blob SHA is from `git hash-object`.
let pinned = "0123456789abcdef0123456789abcdef01234567"
let demo = Repository(owner: "wevm", repo: "demo", ref: pinned, preload: ["*.md"], history: 1)
let repo = GitHub(demo) { url, _ in
  if url.contains("/commits?") {
    let person = #"{"name":"Ann","email":"ann@example.com","date":"2023-11-14T22:13:20Z"}"#
    let tree = #"{"sha":"444a8fa98e219b9ee8585973bba9425676aba452"}"#
    let commit = #"{"author":\#(person),"committer":\#(person),"message":"Start","tree":\#(tree)}"#
    return (200, Array(#"[{"sha":"\#(pinned)","parents":[],"commit":\#(commit)}]"#.utf8))
  }
  if url.hasSuffix("?recursive=1") {
    let tree = #"{"truncated":false,"tree":[{"path":"README.md","type":"blob","#
      + #""sha":"45b983be36b73c0788dc9cbcb76cbb80fc7bb057","size":3}]}"#
    return (200, Array(tree.utf8))
  }
  return url.hasSuffix("/README.md") ? (200, Array("hi\n".utf8)) : (404, [])
}
let mounted = try await Runtime.createLite(Create(tools: [fs(mounts: ["/repo": repo]), sh()]))
let readme = try await mounted.fs.readFile("/repo/README.md", encoding: "utf8")
try await mounted.fs.writeFile("/repo/README.md", "edited")
let edits = try await mounted.fs.changes("/repo")
precondition(readme == "hi\n" && edits.version == pinned)

// With `history`, git reads the repository's commits and compares the edit with them.
let git = try await mounted.sh.exec("cd /repo && git log --format=%s && git status --short")
precondition(git.stdout == "Start\n M README.md\n")

// A Hand starts from the Brain's edits, and its reply lands against that base, all or none.
let hand = try await Runtime.createLite(Create(tools: [fs(mounts: ["/repo": repo])]))
_ = try await hand.fs.apply("/repo", edits, base: try await hand.fs.changes("/repo"))
try await hand.fs.writeFile("/repo/NOTES.md", "tested")
let applied = try await mounted.fs.apply("/repo", try await hand.fs.changes("/repo"), base: edits)
precondition(applied == .committed(paths: ["/NOTES.md"], version: pinned))

/// A notes journal that saves each effect's reply under its ID.
actor Notes: LiveWorker {
  var log = LiveReply(bytes: Array("started\n".utf8), revision: 1)
  var saved: [String: LiveReply] = [:]

  func execute(epoch: UInt32, _ request: LiveRequest) async throws -> LiveReply {
    if let prior = saved[request.id] { return prior }
    log = LiveReply(bytes: log.bytes + request.bytes, revision: log.revision + 1)
    saved[request.id] = log
    return log
  }
}

// A live mount leaves a file to one outside worker. A claim fences older sessions, and a retry
// with the same ID returns the saved reply instead of appending twice.
let shared = try await Runtime.createLite(
  Create(tools: [fs(mounts: ["/notes": live(maxBytes: 1024, worker: Notes())])]))
let session = try await shared.fs.claim("/notes")
let note = LiveRequest(id: "note-1", path: "/notes/log", op: .append, bytes: Array("done\n".utf8))
_ = try await session.execute(note)
print(try await session.execute(note).revision)
