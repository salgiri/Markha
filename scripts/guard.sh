#!/bin/sh
# Fails when a v2 source file passes 500 lines (owner rule, ~/.claude/CLAUDE.md §10).
# Exceptions: one path per line in .guardrails/size-exceptions.txt, each with an
# approved reason after a '#'. v1 (app/) is frozen legacy and not checked.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
limit=500
exceptions="$root/.guardrails/size-exceptions.txt"
fail=0
for f in $(cd "$root" && find core apps -type f \( -name '*.rs' -o -name '*.swift' -o -name '*.cs' -o -name '*.xaml' \) \
             -not -path '*/target/*' -not -path '*/.build/*' -not -path '*/bin/*' -not -path '*/obj/*' 2>/dev/null); do
  n=$(wc -l < "$root/$f" | tr -d ' ')
  if [ "$n" -gt "$limit" ]; then
    if [ -f "$exceptions" ] && grep -q "^$f[[:space:]]*#" "$exceptions"; then
      continue
    fi
    echo "guard: $f has $n lines (limit $limit)"
    fail=1
  fi
done
[ "$fail" -eq 0 ] && echo "guard: all source files within $limit lines"
exit "$fail"
