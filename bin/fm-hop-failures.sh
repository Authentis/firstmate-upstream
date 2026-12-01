#!/usr/bin/env bash
# fm-hop-failures.sh - read-only count line: review-route failures since each route's last success.
# Source: ~/.no-mistakes/pi-gate/pi-gate.log lines "revchain <route> rc=<n>" (override with FM_PIGATE_LOG).
# Per route, N = number of lines with rc != 0 after that route's last rc=0 line (all of them if it never succeeded).
# Counts only. Prints one line: "review-hop failures since last success: droid N, grok N, muse N"
# and appends " FLAG: <route> >=5" for every route with N >= 5. Writes nothing.
set -u
LOG="${FM_PIGATE_LOG:-$HOME/.no-mistakes/pi-gate/pi-gate.log}"
[ -r "$LOG" ] || { echo "review-hop failures since last success: log unreadable"; exit 1; }
grep -a -o -E 'revchain [a-z]+ rc=[0-9]+' "$LOG" | awk '
  { r = $2; sub(/^rc=/, "", $3); if (!(r in seen)) { seen[r] = 1; order[++n] = r }
    if ($3 == 0) fail[r] = 0; else fail[r]++ }
  END {
    out = ""; flag = ""
    for (i = 1; i <= n; i++) { r = order[i]; out = out (i > 1 ? ", " : "") r " " fail[r]
      if (fail[r] >= 5) flag = flag " " r }
    print "review-hop failures since last success: " out (flag != "" ? " FLAG:" flag " >=5" : "")
  }'
