# which: more cases, as the utility had five.

#### a missing name and a found one
## expect: gnu (Debian which)
which nosuchcmd; echo $?
which sh nosuchcmd >/dev/null; echo $?

#### no operand
## expect: gnu (Debian which)
which; echo $?
