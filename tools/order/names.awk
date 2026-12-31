# names.awk SYMBOLS LIST - the names in SYMBOLS of the functions in LIST, in the order of LIST.
#
# Blood ends a symbol in a hash of the function, which a list leaves out, and several functions may
# share what remains. A name of the C library has no hash and stands for itself. `-v prefix=_` reads
# the symbols of macOS, which start with `_`. The words after a name in LIST are marks.
function stem(name) {
  sub(/[_$][0-9a-f]+$/, "", name)
  sub(/_[0-9a-f]+$/, "", name)
  return name
}
NR == FNR {
  if (index($0, prefix) != 1) next
  name = substr($0, length(prefix) + 1)
  if (name ~ /^(__)?blood/) names[stem(name)] = names[stem(name)] $0 "\n"
  next
}
{ printf "%s", ($1 in names) ? names[$1] : prefix $1 "\n" }
