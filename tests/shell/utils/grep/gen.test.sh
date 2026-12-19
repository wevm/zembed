# grep: streams far past a pipe's 64 KiB, written by hand, recorded under GNU bash 5.3.9.

#### utils 41600
## expect: gnu
seq 1 1000000 | grep -c 7; echo "st=$?"
seq 1 1000000 | grep 7 | wc -l

#### utils 41601
## expect: gnu
seq 1 1000000 | grep -n 99999 | tail -n 3
seq 1 1000000 | grep -bn 999999; echo "st=$?"

#### utils 41602
## expect: gnu
seq 1 1000000 | grep -m 3 99; echo "${PIPESTATUS[@]}"
seq 1 1000000 | grep -c -m 5000 3

#### utils 41603
## expect: gnu
seq 1 1000000 | grep -q 999999; echo "st=$?"
seq 1 1000000 | grep -q x; echo "st=$?"
seq 1 1000000 | grep -l 5; seq 1 1000000 | grep -L 5; echo "st=$?"

#### utils 41604
## expect: gnu
seq 1 300000 | grep -v 1 | tail -n 2
seq 1 300000 | grep -o 77 | wc -l
seq 1 300000 | grep -wc '7.*7'

#### utils 41605
## expect: gnu
{ seq 1 200000; printf 'end 7'; } | grep -n 7 | tail -n 2
{ seq 1 200000; printf 'end 7'; } | grep -c 'd 7$'

#### utils 41606
## expect: gnu
{ seq 1 200000; printf 'x\0y7\n'; seq 1 20; } | grep -c 7; echo "st=$?"
{ seq 1 200000; printf 'x\0y7\n'; seq 1 20; } | grep -ac 7

#### utils 41607
## expect: gnu
set -T
trap 'echo "$BASH_COMMAND" >> log' DEBUG
echo hi | cat | grep h | wc -l
seq 3 | head -n 2 | cat
trap - DEBUG
cat log
