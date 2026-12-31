# awk: cases from differential fuzzing (tools/shellgen.zig).

#### division by zero
## expect: gnu (gawk's message)
awk 'BEGIN { x = 1 / 0 }'; echo $?

#### no program
## expect: gnu (gawk's usage)
awk; echo $?

#### and, or and xor with too few arguments
## expect: gnu (gawk's message)
for f in and or xor; do for a in '' 6; do awk "BEGIN { print $f($a) }"; echo $?; done; done
awk 'BEGIN { print and(6, 3), or(6, 3, 8), xor(6, 3) }'
