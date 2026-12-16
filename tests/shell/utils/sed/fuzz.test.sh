# sed: cases from differential fuzzing (tools/shellgen.zig).

#### a backslash that ends the script
## expect: gnu (GNU sed's messages)
echo a | sed '\'; echo $?
echo a | sed 's/^/b /;\'; echo $?

#### no script prints the usage
## expect: gnu (GNU sed's usage text)
sed; echo $?

#### a\ followed by an escaped newline
## expect: gnu (GNU sed's one-line a)
printf 'a 10\n' | sed 'a\\
added'
