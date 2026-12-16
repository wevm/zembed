# printf: cases from differential fuzzing (tools/shellgen.zig).

#### %c of an empty or missing argument prints a NUL
printf '%c|%c|%3c\n' '' | od -c

#### output before an invalid number precedes its message
printf '%d\n' 1 x 2 > o 2>&1; cat o
printf '%.1f %s\n' 1.5 a bad b > o 2>&1; cat o

#### an invalid option names its letter
printf -5x; echo $?
printf -q 'x'; echo $?
