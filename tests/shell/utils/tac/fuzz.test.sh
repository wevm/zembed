# tac: cases from differential fuzzing (tools/shellgen.zig).

#### -b, -s and a missing file
## expect: gnu (BSD has no tac)
printf 'a\nb\n' > f
tac -b f; echo $?
tac -s, <<< 'x,y,z'; echo $?
tac f nope; echo $?
