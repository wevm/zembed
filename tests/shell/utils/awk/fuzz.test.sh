# awk: cases from differential fuzzing (tools/shellgen.zig).

#### division by zero
## expect: gnu (gawk's message)
awk 'BEGIN { x = 1 / 0 }'; echo $?

#### no program
## expect: gnu (gawk's usage)
awk; echo $?
