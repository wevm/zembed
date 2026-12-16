# date: cases from differential fuzzing (tools/shellgen.zig).

#### two output formats
## expect: gnu (BSD date has no -R or -I)
date -d @0 -R +%s; echo $?
date -d @0 +%s -I; echo $?
date -d @0 -R -I; echo $?
