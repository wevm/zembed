# tail: cases from differential fuzzing (tools/shellgen.zig).

#### -r and an obsolete count with other options
## expect: gnu (GNU tail has no -r)
printf 'a\nb\n' > f
tail -r f; echo $?
tail -1 -q f; echo $?
