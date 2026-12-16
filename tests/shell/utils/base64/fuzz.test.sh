# base64: cases from differential fuzzing (tools/shellgen.zig).

#### an extra operand
## expect: gnu (GNU base64's messages)
printf 'a\n' > f
base64 f g; echo $?
base64 -d f -; echo $?
