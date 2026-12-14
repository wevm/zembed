# A single slower workload can leave the category's p90 unchanged. Uphill already checks
# agreement across pairs. Ignore small shifts on shared runners, but report every extra byte.
[
  ((.comparison.changes // .changes)[]? | select(.category == "wasm" and .change == "worse")),
  (.comparison.timings[]? | select((.category == "benchmarks" or .category == "cells")
    and .change == "worse" and .after >= 1.2 * .before)),
  ((.categories[], .comparison.scores[]?) | select(.category // .name | IN("benchmarks", "wasm", "cells"))
    | select(.error != null))
] | if length == 0 then true else error(tostring) end
