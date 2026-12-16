# touch: cases from differential fuzzing (tools/shellgen.zig).

#### an empty name
touch ''; echo $?
touch -c ''; echo $?
