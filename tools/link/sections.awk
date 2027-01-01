# sections.awk ORDERED SECTIONS - the linker script that orders an ELF object's sections and shortens their names.
#
# SECTIONS lists the sections of the object, and ORDERED those of its functions that come first, in their
# order. Blood names a section after its symbol, hashes included, so each takes a number instead. A
# linker drops and places it as before: it keeps its own section, and `.unlikely` keeps its mark.
function place(name) {
  if (name in placed || !match(name, /^\.(text\.unlikely|text|rodata|data\.rel\.ro|data|tbss|tdata|bss)\./)) return
  # Sections of equal strings and constants, which a linker merges by their names.
  if (name ~ /^\.rodata\.(str|cst)[0-9]/) return
  placed[name] = 1
  printf "\"%s%d\" : { *(\"%s\") }\n", substr(name, 1, RLENGTH), count++, name
}
BEGIN { print "SECTIONS {" }
{ place($0) }
END { print "}" }
