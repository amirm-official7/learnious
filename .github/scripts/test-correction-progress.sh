#!/usr/bin/env bash
# Tests for correction-progress.sh assess: progress-based safeguards that replace
# the fixed round limit. Pure (no gh).
#   bash .github/scripts/test-correction-progress.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/correction-progress.sh"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1: expected [$2] got [$3]"; fi; }

f() { jq -nc --arg p "$1" --arg b "$2" '{path: $p, body: $b, user: "chatgpt-codex-connector[bot]"}'; }
# Findings used across rounds
B1=$(f src/age.py "is_adult returns age > 18 but the docstring promises True for age >= 18, so age 18 is wrong")
B2=$(f src/age.py "Boundary bug: is_adult uses age > 18 although its docstring says >= 18; 18 returns the wrong result")
N1=$(f src/age.py "parse_age crashes on negative input instead of raising ValueError as documented")
N2=$(f src/fmt.py "format_age drops the unit suffix for single years, contradicting the README example")
N3=$(f src/cache.py "cache key ignores the locale, so translated strings leak between users")
N4=$(f src/db.py "connection pool is never closed on shutdown, leaking file descriptors")
CODEX_B=$(f src/age.py '**<sub><sub>![P2 Badge](https://img.shields.io/badge/P2-yellow?style=flat)</sub></sub>  Fix the age boundary**

`is_adult` returns `age > 18`, but the docstring says `age >= 18`, so 18 is wrong.

Useful? React with 👍 / 👎.')

# round N SHA STATE HANDLED FINDING... -> round JSON
round() { local n=$1 sha=$2 st=$3 h=$4; shift 4; jq -nc --arg n "$n" --arg s "$sha" --arg st "$st" --argjson h "$h" --argjson f "$(printf '%s\n' "$@" | jq -s .)" '{n: $n, sha: $s, state: $st, handled: $h, findings: $f}'; }
# assess HEAD STATE "current findings..." -- rounds... -> verdict
assess() {
  local head=$1 st=$2; shift 2; local cur=() rounds=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do cur+=("$1"); shift; done; [ $# -gt 0 ] && shift
  rounds=("$@")
  jq -n --arg h "$head" --arg s "$st" \
    --argjson c "$( [ ${#cur[@]} -gt 0 ] && printf '%s\n' "${cur[@]}" | jq -s . || echo '[]')" \
    --argjson r "$( [ ${#rounds[@]} -gt 0 ] && printf '%s\n' "${rounds[@]}" | jq -s . || echo '[]')" \
    '{head_sha: $h, state: $s, current: $c, rounds: $r}' | "$SCRIPT" assess
}
d() { jq -r '"\(.decision):\(.reason)"' <<<"$1"; }

echo "== no fixed round limit"
v=$(assess h1 s1 "$B1"); check "first round proceeds" proceed:progress "$(d "$v")"
rounds=(); for i in $(seq 1 25); do rounds+=("$(round "$i" "c$i" "s$i" true "$(f "src/m$i.py" "distinct problem $i alpha$i beta$i gamma$i delta$i")")"); done
v=$(assess h s99 "$N3" -- "${rounds[@]}")
check "25 productive rounds: the 26th proceeds" proceed:progress "$(d "$v")"
check "progress figures" "1:1:1" "$(jq -r '"\(.current):\(.fresh):\(.resolved)"' <<<"$v")"

echo "== findings that keep coming back"
v=$(assess h3 s3 "$B1" -- "$(round 1 h1 s1 true "$B1")")
check "back once: one more try" proceed:progress "$(d "$v")"
check "and Claude is told it came back" 1 "$(jq '.repeated[0].attempts' <<<"$v")"
v=$(assess h3 s3 "$B1" -- "$(round 1 h1 s1 true "$B1")" "$(round 2 h2 s2 true "$B2")")
check "back after two corrections (reworded): stops" stop:repeated "$(d "$v")"
v=$(assess h3 s3 "$CODEX_B" -- "$(round 1 h1 s1 true "$B1")" "$(round 2 h2 s2 true "$B1")")
check "Codex markup and badges do not hide a repeat" stop:repeated "$(d "$v")"
v=$(assess h3 s3 "$B1" "$N3" -- "$(round 1 h1 s1 true "$B1" "$N1")" "$(round 2 h2 s2 true "$B2" "$N2")")
check "a repeat plus new findings, others resolved each round: continues" proceed:progress "$(d "$v")"

echo "== no meaningful progress"
v=$(assess h3 s3 "$B1" "$N2" "$N3" -- "$(round 1 h1 s1 true "$B1")" "$(round 2 h2 s2 true "$B1" "$N2")")
check "two rounds in a row resolving nothing (only new findings pile up): stops" stop:no_progress "$(d "$v")"
v=$(assess h3 s3 "$B1" "$N3" -- "$(round 1 h1 s1 true "$B1")" "$(round 2 h2 s2 true "$B1" "$N2")")
check "a round that resolves something resets the stall" proceed:progress "$(d "$v")"
v=$(assess h2 s2 "$B1" "$N2" -- "$(round 1 h1 s1 true "$B1")")
check "one round resolving nothing: continues" proceed:progress "$(d "$v")"

echo "== oscillation and unchanged files"
v=$(assess h3 s1 "$N3" -- "$(round 1 h1 s1 true "$N1")" "$(round 2 h2 s2 true "$N2")")
check "files back to round 1's state: stops" stop:oscillation "$(d "$v")"
v=$(assess h3 s2 "$N3" -- "$(round 1 h1 s1 true "$N1")" "$(round 2 h2 s2 true "$N2")")
check "last correction changed no PR file: stops" stop:unchanged "$(d "$v")"
v=$(assess h3 "" "$N3" -- "$(round 1 h1 "" true "$N1")" "$(round 2 h2 "" true "$N2")")
check "rounds from before state was recorded are not mistaken for oscillation" proceed:progress "$(d "$v")"

echo "== retries and duplicates"
v=$(assess h1 s1 "$B1" -- "$(round 1 h1 s1 false "$B1")")
check "a failed round on the same commit can be retried" proceed:progress "$(d "$v")"
v=$(assess h2 s2 "$B1" -- "$(round 1 h1 s1 false "$B1")" "$(round 2 h1 s1 false "$B1")")
check "failed rounds do not count as attempts" proceed:progress "$(d "$v")"
v=$(assess h2 s2 -- "$(round 1 h1 s1 true "$B1")")
check "no findings: stop without blaming progress" stop:none "$(d "$v")"

echo "== matching"
v=$(assess h2 s2 "$(f src/age.py "connection string is logged in plain text including the password")" -- "$(round 1 h1 s1 true "$B1")")
check "a different finding in the same file is new, not a repeat" "0:1" "$(jq -r '"\(.repeated | length):\(.fresh)"' <<<"$v")"
v=$(assess h2 s2 "$(f src/other.py "$(jq -r .body <<<"$B1")")" -- "$(round 1 h1 s1 true "$B1")")
check "the same wording in another file is a different finding" 0 "$(jq '.repeated | length' <<<"$v")"

echo "== $pass passed, $fail failed"
[ "$fail" -eq 0 ]
