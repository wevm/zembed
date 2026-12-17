// Edit one observed file without starting an interpreter, then read its metadata.
import Zembed

let sandbox = try Sandbox.createLite(Create(tools: [fs()], files: [("/work/price.txt", Array("19".utf8))]))
let price = try sandbox.fs.readText("price.txt")
let commit = try sandbox.fs.edit(price.file, oldText: "19", newText: "21")
precondition(commit.isCommitted)
let bytes = try sandbox.fs.readFile("price.txt")
precondition(bytes == Array("21".utf8))
try sandbox.fs.mkdir("archive")
try sandbox.fs.copyFile("price.txt", to: "archive/price.txt")
try sandbox.fs.cp("archive", to: "backup", recursive: true)
let names = try sandbox.fs.readdirWithFileTypes("backup")
precondition(names == [Dirent(name: "price.txt", type: .file)])
let copied = try sandbox.fs.stat("archive/price.txt")
precondition(copied.size == 2)
try sandbox.fs.rm("archive", recursive: true)
try sandbox.fs.rmdir("backup", recursive: true)

// The volume keeps modes, times and links, as `ls -l` and `test -x` read them.
try sandbox.fs.chmod("price.txt", mode: 0o600)
try sandbox.fs.utimes("price.txt", atime: 0, mtime: 1)
try sandbox.fs.symlink("price.txt", path: "latest")
try sandbox.fs.link("price.txt", path: "copy.txt")
let stat = try sandbox.fs.stat("latest")
precondition(stat.mode == 0o100_600 && stat.mtimeMs == 1000 && stat.nlink == 2)
let link = try sandbox.fs.lstat("latest")
precondition(link.type == .symlink)
print(stat.mode, stat.mtimeMs, stat.nlink)
