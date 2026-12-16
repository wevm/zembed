# rev: cases from differential fuzzing (tools/shellgen.zig).

#### a missing file among others
## expect: gnu (util-linux rev's messages)
printf 'abc\n' > f
rev f nope f; echo $?
