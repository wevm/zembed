# mkdir: cases from differential fuzzing (tools/shellgen.zig).

#### an empty name
mkdir ''; echo $?
mkdir -p ''; echo $?
mkdir '' d; echo $?; ls
