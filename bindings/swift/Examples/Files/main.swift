// Edit one observed file without starting an interpreter, then read its metadata.
import Zembed

let sandbox = try await Sandbox.createLite(Create(tools: [fs()], files: [("/work/price.txt", Array("19".utf8))]))
let price = try await sandbox.fs.readText("price.txt")
let commit = try await sandbox.fs.edit(price.file, oldText: "19", newText: "21")
precondition(commit.isCommitted)
let bytes = try await sandbox.fs.readFile("price.txt")
precondition(bytes == Array("21".utf8))
try await sandbox.fs.mkdir("archive")
try await sandbox.fs.copyFile("price.txt", to: "archive/price.txt")
try await sandbox.fs.cp("archive", to: "backup", recursive: true)
let names = try await sandbox.fs.readdirWithFileTypes("backup")
precondition(names == [Dirent(name: "price.txt", type: .file)])
let copied = try await sandbox.fs.stat("archive/price.txt")
precondition(copied.size == 2)
try await sandbox.fs.rm("archive", recursive: true)
try await sandbox.fs.rmdir("backup", recursive: true)

// The volume keeps modes, times and links, as `ls -l` and `test -x` read them.
try await sandbox.fs.chmod("price.txt", mode: 0o600)
try await sandbox.fs.utimes("price.txt", atime: 0, mtime: 1)
try await sandbox.fs.symlink("price.txt", path: "latest")
try await sandbox.fs.link("price.txt", path: "copy.txt")
let stat = try await sandbox.fs.stat("latest")
precondition(stat.mode == 0o100_600 && stat.mtimeMs == 1000 && stat.nlink == 2)
let link = try await sandbox.fs.lstat("latest")
precondition(link.type == .symlink)
print(stat.mode, stat.mtimeMs, stat.nlink)

// A GitHub mount pins its tree and preloads at an async create. A harness routes its requests,
// as this fetch does with a one-file repository whose blob SHA is from `git hash-object`.
let pinned = "0123456789abcdef0123456789abcdef01234567"
let repo = GitHub(Repository(owner: "wevm", repo: "demo", ref: pinned, preload: ["*.md"])) { url, _ in
  if url.hasSuffix("?recursive=1") {
    let tree = #"{"truncated":false,"tree":[{"path":"README.md","type":"blob","#
      + #""sha":"45b983be36b73c0788dc9cbcb76cbb80fc7bb057","size":3}]}"#
    return (200, Array(tree.utf8))
  }
  return url.hasSuffix("/README.md") ? (200, Array("hi\n".utf8)) : (404, [])
}
let mounted = try await Sandbox.createLite(Create(tools: [fs(mounts: ["/repo": repo])]))
let readme = try await mounted.fs.readFile("/repo/README.md", encoding: "utf8")
try await mounted.fs.writeFile("/repo/README.md", "edited")
let edits = try await mounted.fs.changes("/repo")
precondition(readme == "hi\n" && edits.version == pinned)
