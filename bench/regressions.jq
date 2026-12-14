# Uphill omits unmatched items from comparisons. Check coverage before trusting the gate.
def missing_samples:
  .comparison as $comparison
  | .categories[] | select(.name == "benchmarks" and .error == null)
  | .metrics | INDEX(.name) as $metrics
  | ([$metrics["wasm-exec"].items[].name] | sort) as $workloads
  | ("native-wall", "native-rss", "wasm-wall", "wasm-rss") as $key
  | if ([$metrics[$key].items[]? | select(.value > 0) | .name] | sort) != $workloads then
      "incomplete workload measurements: \($key)"
    elif $comparison and ([$comparison.timings[] | select(.category == "benchmarks"
      and .metric == $key and .pairs == 8) | .item] | sort) != $workloads then
      "incomplete workload pairs: \($key)"
    else $metrics[$key].items[] | select((.target // 0) <= 0)
      | "missing workload target: \($key) \(.name)" end;

def missing_files:
  .comparison as $comparison
  | [.categories[] | select(.name == "files") | .metrics[] | select(.name == "warm")
     | .items[] | select(.target > 0 and .value > 0) | .name] as $items
  | if ($items | unique | length) != 25 then "incomplete file measurements or targets"
    elif $comparison and ([$comparison.timings[] | select(.category == "files"
      and .metric == "warm" and .pairs == 8) | .item] | sort) != ($items | sort) then
      "incomplete file pairs" else empty end;

# Ignore small shifts on shared runners, but report every extra bundle byte.
[
  missing_samples,
  missing_files,
  ((.comparison.changes // .changes)[]? | select(.category == "wasm" and .change == "worse")),
  (.comparison.timings[]? | select((.category | IN("benchmarks", "cells", "files"))
    and .change == "worse" and .after >= 1.2 * .before)
    # Only session CPU differs from the corresponding native wall sample.
    | select(.metric != "native" or (.item | startswith("session-")))),
  ((.categories[], .comparison.scores[]?)
    | select(.category // .name | IN("benchmarks", "wasm", "cells", "files"))
    | select(.error != null))
] | if length == 0 then true else error(tostring) end
