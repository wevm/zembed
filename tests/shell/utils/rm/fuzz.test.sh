# rm: cases from differential fuzzing (tools/shellgen.zig).

#### an empty name
rm ''; echo $?
rm -f ''; echo $?
rm -r ''; echo $?
rm -d ''; echo $?
