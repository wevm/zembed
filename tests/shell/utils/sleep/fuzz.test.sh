# sleep: more cases, as the utility had five.

#### suffixes and sums
sleep 0.01s 0m 0h 0d; echo $?

#### invalid intervals
## expect: gnu (GNU sleep's messages)
sleep 1x; echo $?
sleep -- -1; echo $?
sleep ''; echo $?
