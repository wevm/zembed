# fold: cases from differential fuzzing (tools/shellgen.zig).

#### -b and -s with a width, and a missing file
## expect: gnu (GNU fold's messages)
printf 'tab\there\na 10\n' > f
fold -b -w2 f; echo $?
fold -s -w4 f nope; echo $?
