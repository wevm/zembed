# paste: cases from differential fuzzing (tools/shellgen.zig).

#### -s goes on past a missing file
## expect: gnu (BSD paste stops at the missing file)
printf 'a\nb\n' > g
paste -s g nope g; echo $?
paste g nope; echo $?
