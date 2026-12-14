# Check the current revision even when the base predates the programs.
[.categories[] | select(.name == "os" and .error == null) | .metrics[]
 | {key: .name, value: [.items[] | select(.value > 0) | .name] | unique | length}]
| from_entries
| if . == {"os-wall":82, "os-cpu":82, "os-rss":58, "os-size":5} then true
  else error("incomplete OS measurements: \(.)") end
