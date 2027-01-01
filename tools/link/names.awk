# names.awk FOREIGN GLOBAL LOCAL - the lines of `objcopy --redefine-syms` that shorten a library's symbols.
#
# FOREIGN lists the names a library takes from others, GLOBAL the names its objects share, and LOCAL those
# of one object. Blood ends a symbol in a hash of 32 or 64 digits and repeats it as the name of its section,
# which took up to a quarter of a library.
#
# A function keeps a name that a profile can show, `zembed.js.run.fast` for
# `blood$js_js.run.fast$0a04...`, and a second one with that name ends in `.2`. A constant takes a
# number, `z.3f` for a private one, which fits the 8 bytes that COFF keeps in the symbol itself. Each
# global gains `zembed.`, so a program can link a second library that Blood built. A private name keeps
# `.L`, or `l` on macOS, which a linker leaves out of the program. The output follows the order of the
# names, so equal objects give equal libraries.
#
# `-v lead=_` reads the symbols of macOS. There every new name starts with `l`, since Zig's linker writes
# each other one of an archive into the program, even a stripped one. The names in the file `-v strings` do
# not: Apple's linker merges C strings by their bytes, and never finds one of another object by a name with
# `l`. Zig's linker knows the initial value of a thread-local variable by the end of its name, `$tlv$init`.
function digits(n,    out) {
  do { out = substr("0123456789abcdefghijklmnopqrstuvwxyz", n % 36 + 1, 1) out; n = int(n / 36) } while (n > 0)
  return out
}
# A function's name without its hashes and the package that its namespace repeats.
function plain(name,    at) {
  sub(/[_$][0-9a-f]+$/, "", name)
  sub(/_[0-9a-f]+$/, "", name)
  sub(/^__blood_/, "", name)
  sub(/blood\$/, "", name)
  at = index(name, "_")
  if (at > 1 && substr(name, at + 1, at) == substr(name, 1, at - 1) ".") name = substr(name, at + 1)
  return name
}
function free(name, end,    n, next_name) {
  next_name = name end
  for (n = 2; next_name in taken; n++) next_name = name "." n end
  taken[next_name] = 1
  return next_name
}
BEGIN {
  start = lead == "" ? "" : "l" lead
  if (strings != "") while ((getline line < strings) > 0) text[line] = 1
}
FILENAME != file { file = FILENAME; part++ }
part == 1 { skip[$0] = 1; next }
$0 in skip { next }
{ skip[$0] = 1 }
# Short names of one object, and those of COFF's sections and features.
part == 3 && (length($0) <= 16 || /^(\.text|\.rdata|@)/) { next }
{
  name = $0
  end = sub(/\$tlv\$init$/, "", name) ? "$tlv$init" : ""
  private = ""
  first = ($0 in text) ? lead : start
  if (lead == "" && index(name, ".L") == 1) private = ".L"
  if (lead != "" && index(name, "l") == 1) private = "l"
  if (private != "") name = substr(name, length(private) + 1)
  else if (lead != "" && index(name, lead) == 1) name = substr(name, length(lead) + 1)
  if (name ~ /^(__)?blood/) new = (private == "" ? first : private) free("zembed." plain(name), end)
  else if (private != "") new = private "z" digits(count++) end
  else if (part == 3) new = (lead == "" ? "" : "l") "z." digits(count++) end
  else if (name ~ /[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]/) new = first "zembed." digits(count++) end
  else new = first free("zembed." name, end)
  print $0, new
}
