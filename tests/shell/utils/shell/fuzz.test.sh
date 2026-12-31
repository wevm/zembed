# shell: language and builtin cases from differential fuzzing (tools/shellgen.zig).

#### an empty value matches a pattern that matches the empty string
x=
echo "${x/*/R}|${x//*/R}|${x/a*/R}|${x/#*/R}"

#### [ and test name themselves in their messages
[ x -eq 1 ]; echo $?
test x -eq 1; echo $?
[ a b ]; echo $?
[ -z a b ]; echo $?

#### -a after an operator is an operand
[ -a -a -a -a ]; echo $?
[ ! -a -a ]; echo $?
[ -n -a -a ]; echo $?

#### a command name that ends in a slash
x/; echo $?

#### division by zero names the divisor
( echo $(( 5 / 0 )) )
( echo $(( 1 + 5 /  0 * 3 )) )
x=4; ( echo $(( x /=  0 )) )
( echo $(( 4 % ~-1 )) )

#### a missing ) or : names the last token
for e in '( 1 + 2' '1 ? (2' '1 ?2'; do ( echo $(( $e )) ); done

#### a bad constant names only itself
for e in 1#1 65#1 2#2 00#1 08#1 2# 10#; do ( echo $(( 1 + $e )) ); done

#### the exponent operand is named from its last token
( echo $(( 2 ** -1 )) )
( echo $(( 2 ** (-1) )) )

#### an empty subscript in arithmetic is zero
a=(5 6); echo $(( a[ ] ))

#### a variable's value is evaluated before a later assignment fails
s=a.b.c; ( echo $(( (s) && s += 2 )) )

#### extglob syntax without extglob is a syntax error
bash -c 'case x in @(a|x)) echo yes;; esac'; echo $?

#### a directory as a command
/usr/bin/; echo $?

#### an inner redirection truncates a file an outer one still writes
{ echo 12345; echo ab > o; echo z; } > o; od -c o

#### a long option of complete, compgen and compopt
for b in complete compgen compopt; do $b --x; echo $?; done
complete ---; echo $?
complete -a-; echo $?
compgen -b-x; echo $?

#### complete and compgen take a word with a plus as a name
complete -W a +-x +o; echo $?
complete -p +-x +o; echo $?
compgen -W '+-x b' +-; echo $?
