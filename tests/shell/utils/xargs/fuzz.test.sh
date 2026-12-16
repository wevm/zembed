# xargs: cases from differential fuzzing (tools/shellgen.zig).

#### an argument that does not fit alone
## expect: gnu (BSD xargs sizes the line differently)
printf 'UPPER lower\n' | xargs -s 20 echo -s 20 echo; echo $?
printf 'a\nbbbbbbbbbbbbbbbbbbbb\n' | xargs -s 20 echo; echo $?

#### -t quotes what it prints
## expect: gnu (BSD xargs prints -t lines unquoted)
printf 'a b\n' | xargs -t printf '<%s>'; echo
