# One "input: oldrev -> newrev" line per flake input whose lock changed.
# Call as: jq -rn --argjson a "$old_lock" --slurpfile b flake.lock -f <this>
[ $b[0].nodes | to_entries[]
  | select(.key != "root")
  | .key as $k
  | { k: $k,
      o: ($a.nodes[$k].locked.rev // $a.nodes[$k].locked.narHash // "new"),
      n: (.value.locked.rev // .value.locked.narHash) }
  | select(.o != .n)
  | "\(.k): \(.o[0:12]) -> \(.n[0:12])" ]
| join("\n")
