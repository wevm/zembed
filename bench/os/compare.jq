# Read one complete driver run. Smoke runs cannot establish a tail percentile.
def positive:
  if test("^[1-9][0-9]*$") then tonumber else error("invalid measurement: \(.)") end;

def sample:
  split(",") as $v
  | if ($v | length) != 12 or $v[9] != "42/42B" then error("invalid sample: \(.)") end
  | {stack:$v[0], width:$v[1], round:($v[2]|positive), phase:$v[3],
     wall:($v[4]|positive), cpu:($v[5]|positive), resume:($v[6]|positive),
     peak:($v[7]|positive), burst:($v[10]|positive),
     snapshot:(if $v[0] == "host" and $v[8] == "0" then 0 else $v[8]|positive end)};

def ranks($rounds):
  sort | {p50:.[($rounds * 0.5 | ceil) - 1], p95:.[($rounds * 0.95 | ceil) - 1]};

def scores($rounds):
  group_by(.stack, .width, .phase)[]
  | if (map(.round) | sort) != [range(1; $rounds+1)] then error("missing or duplicate round") end
  | .[0] as $row
  | ("wall", "cpu", "resume", "peak", "snapshot", "burst") as $field
  | select($field != "burst" or $row.phase == "cold")
  | (map(.[$field]) | ranks($rounds) | to_entries[]) as $rank
  | {stack:$row.stack, metric:([$row.width,$row.phase,$field,$rank.key]|join("-")),
     value:$rank.value};

def sizes:
  $metrics | split("\n")[] | select(contains(": os-size "))
  | split(": os-size ") as $parts
  | if ($parts[1]|endswith("B")|not) then error("invalid size") end
  | {stack:$parts[0], metric:"size", value:($parts[1]|rtrimstr("B")|positive)};

def compare($scores; $reference):
  ($scores[$reference] | to_entries[]) as $ref
  # The host keeps a live promise, excludes child RSS and has no worker size.
  | select($reference != "host" or ($ref.key | test("-(wall|cpu|burst)-")))
  | ($scores[.][$ref.key] // error("missing \(.) \($ref.key)")) as $value
  | select($value >= $ref.value)
  | {metric:$ref.key, candidate:$value, reference:$ref.value};

input as $header
| if $header != ("stack,sessions,round,phase,wall_ns,cpu_ns,resume_ns,peak_bytes," +
                 "snapshot_bytes,answer,burst_pair_ns,cold_copy_ns") then error("wrong CSV schema") end
| [inputs | sample] as $rows
| ($rows | map(.round) | max) as $n
| if $n < 20 or $n > 100 then error("expected 20 to 100 rounds") end
| if ($rows | map(.stack) | unique) != ["host","nano","native","rust","wasm"] or
     ($rows | map(.width) | unique) != ["1","10","50"] or
     ($rows | map(.phase) | unique) != ["cold","warm"] or
     ($rows | length) != 30 * $n then error("incomplete fleet") end
| if any($rows | group_by(.stack, .width, .round)[]; (map(.burst) | unique | length) != 1)
  then error("inconsistent burst") end
| [($rows | scores($n)), sizes] | group_by(.stack)
| map({key:.[0].stack, value:(map({key:.metric,value}) | from_entries)}) | from_entries as $s
| if ([sizes | .stack] | sort) != ["nano","native","rust","wasm"] then error("invalid sizes") end
| [ ("native","rust","wasm") as $stack | ("nano","host") as $ref
    | {stack:$stack, against:$ref, missed:[$stack | compare($s; $ref)]} ]
| ., (map(.missed|length) | add == 0)
