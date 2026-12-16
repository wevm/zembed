# rg: cases from differential fuzzing (tools/shellgen.zig).

#### -q still reports a missing path
## expect: gnu (rg is not a BSD tool)
printf 'foo\n' > a
rg -q foo missing; echo $?
rg -q foo missing a; echo $?
rg -q zz a missing; echo $?
rg --no-messages foo missing a; echo $?
