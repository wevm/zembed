# tail: streams far past a pipe's 64 KiB, written by hand, recorded under GNU bash 5.3.9.

#### utils 41700
## expect: gnu
seq 1 1000000 | tail -n 3
seq 1 1000000 | tail -c 20; echo "st=$?"
seq 1 1000000 | grep 7 | tail -n 1

#### utils 41701
## expect: gnu
seq 1 1000000 | tail -n +999998
seq 1 1000000 | tail -c +6888890
seq 1 300000 | tail -n +100001 | wc -l

#### utils 41702
## expect: gnu
{ seq 1 200000; printf 'end'; } | tail -n 2; echo
{ seq 1 200000; printf 'end'; } | tail -c 5; echo
seq 1 200000 | tail -n 0 | wc -c

#### utils 41703
## expect: gnu
seq 1 300000 | tail -n 200000 | head -n 2
seq 1 300000 | tail -n 200000 | wc -l
yes abc | head -c 300000 | tail -c 9 | od -c

#### utils 41704
## expect: gnu
seq 1 200000 | { tail -n 1; cat; }; echo "st=$?"
seq 1 200000 | tail -3 | tail -1
seq 1 200000 | tr '\n' '\0' | tail -z -n 2 | tr '\0' '\n'
