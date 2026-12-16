# od: cases from differential fuzzing (tools/shellgen.zig).

#### skips, counts, widths and types
## expect: gnu (GNU od's options)
printf 'x,y,z\nUPPER lower\n' > f
od -j1 -N6 -td2 f; echo $?
od -w4 -to2 f; echo $?
od -An -tx1 -w8 f nope; echo $?
