#!/usr/bin/env bash
# Tests for claude-usage.sh. Runs offline: GitHub calls go to a mock `gh`.
#   bash .github/scripts/test-claude-usage.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/claude-usage.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
NOW=$(date -u +%s)
FUT=$((NOW + 3600)); FUT2=$((NOW + 86400)); PAST=$((NOW - 600))
pass=0; fail=0
check() {  # name expected actual
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1: expected [$2] got [$3]"; fi
}
classify() { printf '%s' "$1" > "$TMP/exec.json"; "$SCRIPT" classify "$TMP/exec.json" "${2:-failure}"; }
field() { jq -r "$1" <<<"$2"; }

ok_result='{"type":"result","subtype":"success","is_error":false,"result":"done"}'
err_result='{"type":"result","subtype":"success","is_error":true,"result":"API Error"}'
rl() { printf '{"type":"rate_limit_event","rate_limit_info":{"status":"%s","rateLimitType":"%s","resetsAt":%s}}' "$1" "$2" "$3"; }
asst_err() { printf '{"type":"assistant","error":"%s","message":{"content":[{"type":"text","text":"%s"}]}}' "$1" "${2:-x}"; }

echo "== classify"
r=$(classify "[$(rl rejected five_hour $FUT),$err_result]")
check "five-hour category" usage_limit "$(field .category "$r")"
check "five-hour resume_at uses reported reset" "$FUT" "$(field .resume_at "$r")"
check "five-hour type" five_hour "$(field '.limits[0].type' "$r")"

r=$(classify "[$(rl rejected five_hour $FUT),$(rl rejected seven_day_opus $FUT2),$err_result]")
check "multiple limits: wait for the latest reset" "$FUT2" "$(field .resume_at "$r")"
check "multiple limits: both listed" "five_hour,seven_day_opus" "$(field '[.limits[].type] | join(",")' "$r")"

r=$(classify "[$(rl rejected five_hour $FUT),$(rl allowed five_hour $FUT),$(rl rejected seven_day $FUT2),$err_result]")
check "limit that recovered is ignored" "seven_day" "$(field '[.limits[].type] | join(",")' "$r")"

r=$(classify "[$(rl rejected seven_day_sonnet $FUT2),$err_result]")
check "model-specific weekly limit" "seven_day_sonnet:$FUT2" "$(field '"\(.limits[0].type):\(.resume_at)"' "$r")"

r=$(classify "[$(rl rejected five_hour $((FUT * 1000))),$err_result]")
check "millisecond reset normalised" "$FUT" "$(field .resume_at "$r")"

r=$(classify "[$(rl rejected five_hour $PAST),$err_result]")
check "past reset: still a usage limit" usage_limit "$(field .category "$r")"
check "past reset: no resume time (backoff)" null "$(field .resume_at "$r")"

r=$(classify "[$(asst_err rate_limit),$err_result]")
check "rate_limit error without reset" "usage_limit:null" "$(field '"\(.category):\(.resume_at)"' "$r")"

r=$(classify '[{"type":"result","subtype":"success","is_error":true,"result":"You'"'"'ve hit your limit · resets 6pm (UTC)"}]')
check "limit text without timestamp" "usage_limit:null" "$(field '"\(.category):\(.resume_at)"' "$r")"

r=$(classify "[{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"Claude AI usage limit reached|$FUT\"}]")
check "legacy limit text with epoch" "usage_limit:$FUT" "$(field '"\(.category):\(.resume_at)"' "$r")"

r=$(classify "[$(asst_err authentication_failed),$err_result]")
check "authentication error is separate" auth "$(field .category "$r")"
r=$(classify "[$(rl rejected five_hour $FUT),$(asst_err authentication_failed),$err_result]")
check "auth wins over limit events" auth "$(field .category "$r")"

r=$(classify "[$(asst_err billing_error),$err_result]")
check "billing error is separate" billing "$(field .category "$r")"

r=$(classify "[$(asst_err overloaded),$err_result]")
check "overloaded is infrastructure" infrastructure "$(field .category "$r")"
r=$(classify "[$(asst_err server_error),$err_result]")
check "server error is infrastructure" infrastructure "$(field .category "$r")"

printf '' > "$TMP/empty.json"
check "no execution file is infrastructure" infrastructure "$("$SCRIPT" classify "$TMP/empty.json" failure | jq -r .category)"
check "missing file path is infrastructure" infrastructure "$("$SCRIPT" classify "" failure | jq -r .category)"

# Regression (PR #5 review failure): the action skipped itself (workflow file
# differs from the default branch) and exited cleanly with no messages.
check "skipped action (no output, success) is skipped" skipped "$("$SCRIPT" classify "$TMP/empty.json" success | jq -r .category)"
check "skipped action without a file path is skipped" skipped "$("$SCRIPT" classify "" success | jq -r .category)"

r=$(classify '[{"type":"result","subtype":"error_max_turns","is_error":true}]')
check "programming/run error is separate" "error:error_max_turns" "$(field '"\(.category):\(.detail)"' "$r")"

r=$(classify '[{"type":"system","subtype":"api_retry","error":"rate_limit"},'"$ok_result"']' success)
check "recovered 429 is success" success "$(field .category "$r")"

r=$(classify "[$(rl rejected five_hour $FUT),$ok_result]" success)
check "finished run with limit event is success" success "$(field .category "$r")"

r=$(classify '[{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","rateLimitType":"five_hour","isUsingOverage":true}},'"$ok_result"']' success)
check "overage detected on success" "success:true" "$(field '"\(.category):\(.overage)"' "$r")"

echo "== next-resume"
check "known reset + 2 min buffer" "$((FUT + 120))" "$("$SCRIPT" next-resume 1 "$FUT" "$NOW")"
check "unknown reset, attempt 1: 30 min" "$((NOW + 1800))" "$("$SCRIPT" next-resume 1 "" "$NOW")"
check "unknown reset, attempt 3: 2 h" "$((NOW + 7200))" "$("$SCRIPT" next-resume 3 "" "$NOW")"
check "unknown reset, attempt 9: capped at 6 h" "$((NOW + 21600))" "$("$SCRIPT" next-resume 9 "" "$NOW")"
check "past reset uses backoff" "$((NOW + 1800))" "$("$SCRIPT" next-resume 1 "$PAST" "$NOW")"

echo "== checkpoint"
(
  cd "$TMP"; git init -q --bare remote.git; git init -q -b main work; cd work
  git config user.email t@t; git config user.name t
  echo base > f; git add f; git commit -qm base; git push -q ../remote.git main
  git checkout -qb claude/issue-9-1
  echo done > committed; git add committed; git commit -qm "finished part"
  echo half > wip
  out=$(CHECKPOINT_REMOTE=../remote.git "$SCRIPT" checkpoint claude/issue-9-1)
  sha=$(sed -n 's/^checkpoint_sha=//p' <<<"$out")
  echo "$sha" > ../cp_sha
  git -C ../remote.git log --format=%s claude/issue-9-1 | paste -sd'|' - > ../cp_log
  git -C ../remote.git show claude/issue-9-1:wip > ../cp_wip
  CHECKPOINT_REMOTE=../remote.git "$SCRIPT" checkpoint main > ../cp_main
)
check "checkpoint: committed and WIP work pushed" "WIP: checkpoint before Claude usage-limit pause|finished part|base" "$(cat "$TMP/cp_log")"
check "checkpoint: uncommitted file preserved" half "$(cat "$TMP/cp_wip")"
check "checkpoint: sha reported" 40 "$(tr -d '\n' < "$TMP/cp_sha" | wc -c | tr -d ' ')"
check "checkpoint: never on non-claude branches" "No claude/ branch to checkpoint." "$(cat "$TMP/cp_main")"

echo "== finish / tick with a mock gh"
MOCK="$TMP/mock"; mkdir -p "$MOCK/bin"
cat > "$MOCK/bin/gh" <<'EOF'
#!/usr/bin/env bash
# Minimal gh stand-in. State lives in $MOCK.
log() { printf '%s\n' "$*" >> "$MOCK/calls.log"; }
args=("$@"); jqexpr=""; bodyfile=""; body=""; adds=(); rems=()
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    --jq) jqexpr=${args[$((i + 1))]} ;;
    --body-file) bodyfile=${args[$((i + 1))]} ;;
    --body) body=${args[$((i + 1))]} ;;
    --add-label) adds+=("${args[$((i + 1))]}") ;;
    --remove-label) rems+=("${args[$((i + 1))]}") ;;
  esac
done
out() { if [ -n "$jqexpr" ]; then jq -r "$jqexpr"; else cat; fi; }
case "$1 $2" in
  "label create") exit 0 ;;
  "workflow run") log "dispatch ${*:3}"; exit 0 ;;
  "issue comment")
    n=$3; [ -n "$bodyfile" ] && body=$(cat "$bodyfile")
    f="$MOCK/comments_$n.json"; [ -f "$f" ] || echo '[]' > "$f"
    jq --arg b "$body" '. + [{user: {login: "github-actions[bot]"}, body: $b}]' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    log "comment $n"; exit 0 ;;
  "issue edit")
    n=$3
    for l in "${rems[@]}"; do log "unlabel $n $l"; grep -vx "$n $l" "$MOCK/labels" > "$MOCK/labels.tmp" 2>/dev/null || true; mv "$MOCK/labels.tmp" "$MOCK/labels"; done
    for l in "${adds[@]}"; do log "label $n $l"; echo "$n $l" >> "$MOCK/labels"; done
    [ -n "$body" ] && log "status-edit $n"
    exit 0 ;;
  "issue create") log "status-create"; exit 0 ;;
esac
if [ "$1" = "api" ]; then
  path=""; for a in "${args[@]:1}"; do case "$a" in --*) ;; *) [ -z "$path" ] && path=$a ;; esac; done
  case "$path" in
    repos/o/r) echo '{"default_branch":"main"}' | out ;;
    repos/o/r/issues/*/comments*) n=${path#repos/o/r/issues/}; n=${n%%/*}; f="$MOCK/comments_$n.json"; [ -f "$f" ] || echo '[]' > "$f"; out < "$f" ;;
    repos/o/r/issues\?*labels=claude:status*) echo '[]' | out ;;
    repos/o/r/issues\?*) lbl=${path#*labels=}; lbl=${lbl%%&*}
      grep " $lbl\$" "$MOCK/labels" 2>/dev/null | cut -d' ' -f1 | sort -u | jq -R '{number: tonumber}' | jq -s . | out ;;
    *) echo "unmocked api $path" >&2; exit 1 ;;
  esac
  exit 0
fi
echo "unmocked gh $*" >&2; exit 1
EOF
chmod +x "$MOCK/bin/gh"; : > "$MOCK/labels"; : > "$MOCK/calls.log"
export MOCK PATH="$MOCK/bin:$PATH" REPO=o/r GH_TOKEN=x RUN_URL=https://example/run
state_of() { jq -r '[.[] | .body | select(startswith("<!-- claude-usage-state:v1 "))] | last
  | capture("^<!-- claude-usage-state:v1 (?<b>[A-Za-z0-9+/=]+) -->").b | @base64d' "$MOCK/comments_$1.json"; }
has_label() { grep -qx "$1 $2" "$MOCK/labels" && echo yes || echo no; }

LIMIT=$(classify "[$(rl rejected five_hour $FUT),$(rl rejected seven_day_opus $FUT2),$err_result]")
export ANCHOR=12 KIND=autofix WORKFLOW=claude-autofix.yml BRANCH=claude/issue-3-x TASK="correction round 2/3 on PR #12" \
  INPUTS='{"pr_number":"12","mode":"review","source_number":"","retry_round":"2"}' CHECKPOINT_SHA=abcdef1234 USAGE_RETRY=false
CLASSIFICATION=$LIMIT "$SCRIPT" finish >/dev/null
st=$(state_of 12)
check "pause: status" paused "$(field .status "$st")"
check "pause: resume after latest reset" "$((FUT2 + 120))" "$(field .resume_at "$st")"
check "pause: attempt 1" 1 "$(field .attempt "$st")"
check "pause: round preserved for retry" 2 "$(field .inputs.retry_round "$st")"
check "pause: branch preserved" claude/issue-3-x "$(field .branch "$st")"
check "pause: label" yes "$(has_label 12 claude:paused-usage-limit)"
check "pause: no round marker posted" 0 "$(jq '[.[] | select(.body | contains("claude-autofix-round"))] | length' "$MOCK/comments_12.json")"

: > "$MOCK/calls.log"
"$SCRIPT" tick >/dev/null
check "tick: not due yet, no dispatch" 0 "$(grep -c '^dispatch' "$MOCK/calls.log" || true)"
FORCE_NUMBER=12 "$SCRIPT" tick >/dev/null
check "tick: forced resume dispatches the paused workflow" 1 "$(grep -c '^dispatch claude-autofix.yml' "$MOCK/calls.log" || true)"
check "tick: dispatch carries inputs and usage_retry" yes "$(grep -q 'retry_round=2.*usage_retry=true' "$MOCK/calls.log" && echo yes || echo no)"
check "tick: empty inputs are not sent" no "$(grep -q 'source_number=' "$MOCK/calls.log" && echo yes || echo no)"
check "tick: label switched to resuming" "yes:no" "$(has_label 12 claude:resuming):$(has_label 12 claude:paused-usage-limit)"

: > "$MOCK/calls.log"
FORCE_NUMBER=12 "$SCRIPT" tick >/dev/null
check "tick: no second dispatch while resuming (no duplicates)" 0 "$(grep -c '^dispatch' "$MOCK/calls.log" || true)"

# The resumed run hits the limit again: attempt 2, first pause time kept.
first=$(field .first_paused_at "$(state_of 12)")
USAGE_RETRY=true CLASSIFICATION=$(classify "[$(asst_err rate_limit),$err_result]") "$SCRIPT" finish >/dev/null
st=$(state_of 12)
check "re-pause: attempt 2" 2 "$(field .attempt "$st")"
check "re-pause: first pause time kept" "$first" "$(field .first_paused_at "$st")"
check "re-pause: no reset reported, 1 h backoff" yes "$(t=$(field .resume_at "$st"); [ $((t - NOW)) -ge 3500 ] && [ $((t - NOW)) -le 3700 ] && echo yes || echo no)"

# Resumed run succeeds: labels cleared, completion reported.
: > "$MOCK/calls.log"
USAGE_RETRY=true CLASSIFICATION=$(classify "[$ok_result]" success) "$SCRIPT" finish >/dev/null
check "resume success: labels cleared" "no:no" "$(has_label 12 claude:paused-usage-limit):$(has_label 12 claude:resuming)"
check "resume success: completion comment" yes "$(jq -r 'last.body' "$MOCK/comments_12.json" | grep -q 'Resumed after the usage limit and finished' && echo yes || echo no)"

# Other failures are reported separately and never paused.
ANCHOR=13 CLASSIFICATION=$(classify "[$(asst_err authentication_failed),$err_result]") "$SCRIPT" finish >/dev/null
check "auth failure: not paused" no "$(has_label 13 claude:paused-usage-limit)"
check "auth failure: reported as auth" yes "$(jq -r 'last.body' "$MOCK/comments_13.json" | grep -q 'authentication failed' && echo yes || echo no)"
ANCHOR=14 CLASSIFICATION=$(classify "[$(asst_err server_error),$err_result]") "$SCRIPT" finish >/dev/null
check "infrastructure failure: not paused" no "$(has_label 14 claude:paused-usage-limit)"

# Retry budget: attempt 9 gives up and asks for a human.
ANCHOR=15
CLASSIFICATION=$LIMIT "$SCRIPT" finish >/dev/null
for _ in 1 2 3 4 5 6 7 8; do USAGE_RETRY=true ANCHOR=15 CLASSIFICATION=$(classify "[$(asst_err rate_limit),$err_result]") MAX_PAUSE_SECONDS=99999999 "$SCRIPT" finish >/dev/null; done
check "retry budget: needs-human after $((8)) attempts" "yes:no" "$(has_label 15 claude:needs-human):$(has_label 15 claude:paused-usage-limit)"

# Stale resume: dispatched long ago and never reported back -> rescheduled, bounded.
ANCHOR=16 CLASSIFICATION=$LIMIT USAGE_RETRY=false "$SCRIPT" finish >/dev/null
FORCE_NUMBER=16 "$SCRIPT" tick >/dev/null
: > "$MOCK/calls.log"
STALE_RESUME_SECONDS=-1 "$SCRIPT" tick >/dev/null
check "stale resume: re-dispatched" 1 "$(grep -c '^dispatch' "$MOCK/calls.log" || true)"
check "stale resume: counted" 1 "$(field .stale_count "$(state_of 16)")"

# Multiple due tasks: only one resumed per tick.
: > "$MOCK/labels"; : > "$MOCK/calls.log"
for n in 21 22; do ANCHOR=$n CLASSIFICATION=$(classify "[$(asst_err rate_limit),$err_result]") "$SCRIPT" finish >/dev/null; done
MAX_PAUSE_SECONDS=1 "$SCRIPT" tick >/dev/null  # not due: backoff is 30 min
check "not due: nothing dispatched" 0 "$(grep -c '^dispatch' "$MOCK/calls.log" || true)"
FORCE_NUMBER=22 "$SCRIPT" tick >/dev/null
check "one resume per tick" 1 "$(grep -c '^dispatch' "$MOCK/calls.log" || true)"
: > "$MOCK/calls.log"
FORCE_NUMBER=21 "$SCRIPT" tick >/dev/null
check "no concurrent retries: #21 waits while #22 is resuming" 0 "$(grep -c '^dispatch' "$MOCK/calls.log" || true)"

# A limit on a run the scheduler cannot resume: report the reset time, no pause.
ANCHOR=30 KIND=notify CLASSIFICATION=$LIMIT "$SCRIPT" finish >/dev/null
check "notify: not paused" no "$(has_label 30 claude:paused-usage-limit)"
check "notify: reset time reported" yes "$(jq -r 'last.body' "$MOCK/comments_30.json" | grep -q 'Allowance returns after' && echo yes || echo no)"

# Regression (Codex, PR #5): finish must exit 0 whenever reporting worked, or the
# workflow skips posting findings and the jobs that depend on it.
for case in "success:false" "success:true" "skipped:false" "skipped:true" "auth:false" "billing:false" \
            "infrastructure:false" "error:false" "usage_limit:false"; do
  cat=${case%%:*}; retry=${case##*:}
  case "$cat" in
    success) c=$(classify "[$ok_result]" success) ;;
    skipped) c=$("$SCRIPT" classify "" success) ;;
    auth) c=$(classify "[$(asst_err authentication_failed),$err_result]") ;;
    billing) c=$(classify "[$(asst_err billing_error),$err_result]") ;;
    infrastructure) c=$(classify "[$(asst_err server_error),$err_result]") ;;
    error) c=$(classify '[{"type":"result","subtype":"error_max_turns","is_error":true}]') ;;
    usage_limit) c=$LIMIT ;;
  esac
  rc=0; ANCHOR=40 KIND=review WORKFLOW=claude-code-review.yml INPUTS='{"pr_number":"40"}' USAGE_RETRY=$retry \
    CLASSIFICATION=$c "$SCRIPT" finish >/dev/null 2>&1 || rc=$?
  check "finish exits 0 for $cat (usage_retry=$retry)" 0 "$rc"
done
before=$(jq length "$MOCK/comments_41.json" 2>/dev/null || echo 0)
ANCHOR=41 USAGE_RETRY=false CLASSIFICATION=$(classify "[$ok_result]" success) "$SCRIPT" finish >/dev/null
ANCHOR=41 USAGE_RETRY=false CLASSIFICATION=$("$SCRIPT" classify "" success) "$SCRIPT" finish >/dev/null
check "plain success and skipped runs post nothing" "$before" "$(jq length "$MOCK/comments_41.json" 2>/dev/null || echo 0)"

# Regression (Codex, 953cbca): a later successful run that finishes the paused
# work retires the recovery, so reviews are not skipped and nothing is replayed.
pause_as() {  # anchor kind workflow
  : > "$MOCK/calls.log"
  ANCHOR=$1 KIND=$2 WORKFLOW=$3 INPUTS="{\"pr_number\":\"$1\"}" USAGE_RETRY=false TASK="task on #$1" \
    CLASSIFICATION=$LIMIT "$SCRIPT" finish >/dev/null
}
succeed_as() {  # anchor kind [category]
  local c; c=$(classify "[$ok_result]" success)
  [ "${3:-success}" = error ] && c=$(classify '[{"type":"result","subtype":"error_max_turns","is_error":true}]')
  ANCHOR=$1 KIND=$2 WORKFLOW=x INPUTS='{}' USAGE_RETRY=false TASK="@claude request on PR #$1" CLASSIFICATION=$c "$SCRIPT" finish >/dev/null
}
status_of() { field .status "$(state_of "$1")"; }

: > "$MOCK/labels"   # isolate from earlier tests (no other task holds the resume slot)
pause_as 50 pr_followup claude-autofix.yml
succeed_as 50 pr_followup
check "human continuation retires the paused follow-up" "no:no" "$(has_label 50 claude:paused-usage-limit):$(has_label 50 claude:resuming)"
check "recovery state recorded as retired" retired "$(status_of 50)"
: > "$MOCK/calls.log"; FORCE_NUMBER=50 "$SCRIPT" tick >/dev/null
check "scheduler does not replay the completed request" 0 "$(grep -c '^dispatch' "$MOCK/calls.log" || true)"

pause_as 51 autofix claude-autofix.yml
succeed_as 51 pr_followup
check "a human @claude on the PR also retires a paused correction" retired "$(status_of 51)"

pause_as 52 pr_followup claude-autofix.yml
FORCE_NUMBER=52 "$SCRIPT" tick >/dev/null   # dispatched: now resuming
succeed_as 52 autofix
check "a resuming task is retired too, so it is not re-dispatched as stale" "retired:no" "$(status_of 52):$(has_label 52 claude:resuming)"

pause_as 53 implement claude.yml
succeed_as 53 implement
check "a later implementation run retires the paused implementation" retired "$(status_of 53)"

pause_as 54 review claude-code-review.yml
succeed_as 54 pr_followup
check "unrelated kind: a paused review stays paused" "paused:yes" "$(status_of 54):$(has_label 54 claude:paused-usage-limit)"
succeed_as 54 review
check "a newer review retires the paused review" retired "$(status_of 54)"

pause_as 55 pr_followup claude-autofix.yml
succeed_as 55 pr_followup error
check "a failed continuation does not retire the pause" "paused:yes" "$(status_of 55):$(has_label 55 claude:paused-usage-limit)"

pause_as 56 pr_followup claude-autofix.yml
succeed_as 57 pr_followup
check "success elsewhere does not touch this pause" paused "$(status_of 56)"

pause_as 58 pr_followup claude-autofix.yml
FORCE_NUMBER=58 "$SCRIPT" tick >/dev/null
USAGE_RETRY=true ANCHOR=58 KIND=pr_followup WORKFLOW=x INPUTS='{}' TASK=t CLASSIFICATION=$(classify "[$ok_result]" success) "$SCRIPT" finish >/dev/null
check "a finished scheduler retry records its recovery as ended" ended "$(status_of 58)"
n=$(jq length "$MOCK/comments_58.json")
succeed_as 58 pr_followup
check "a later success then posts no retirement" "$n" "$(jq length "$MOCK/comments_58.json")"

echo "== $pass passed, $fail failed"
[ "$fail" -eq 0 ]
