#!/usr/bin/env bash
# Usage-limit recovery for the Claude pipeline. See .github/AUTOMATION.md.
#
#   classify FILE [OUTCOME]  Classify a claude-code-action run from its execution
#                            file (JSON array of Agent SDK messages). Prints JSON.
#   next-resume ATTEMPT RESET_EPOCH NOW
#                            When to retry: the latest reported reset plus a buffer,
#                            or a bounded backoff when no reset time is known.
#   checkpoint BRANCH        Commit and push uncommitted work on a claude/ branch.
#   finish                   After a run: pause on a usage limit, or report the
#                            outcome (environment variables below).
#   tick                     Scheduler: resume at most one task that is due.
#
# Workflows load this file from the workflow's own commit, never from a PR branch.
set -euo pipefail

PAUSED_LABEL="claude:paused-usage-limit"
RESUMING_LABEL="claude:resuming"
NEEDS_HUMAN_LABEL="claude:needs-human"
STATUS_LABEL="claude:status"
STATE_MARKER="<!-- claude-usage-state:v1 "
MAX_ATTEMPTS=${MAX_ATTEMPTS:-8}
MAX_PAUSE_SECONDS=${MAX_PAUSE_SECONDS:-777600}  # 9 days: a weekly reset plus margin
RESET_BUFFER_SECONDS=120
STALE_RESUME_SECONDS=${STALE_RESUME_SECONDS:-10800}  # 3 h without a report
BACKOFF_SECONDS=(1800 3600 7200 14400 21600)  # no reset time: 30 min .. 6 h

now() { date -u +%s; }
fmt_time() { jq -rn --argjson t "$1" '$t | strftime("%Y-%m-%d %H:%M UTC")'; }

# ---------------------------------------------------------------- classify
classify() {
  local file=${1:-} outcome=${2:-}
  local msgs='[]'
  if [ -n "$file" ] && [ -s "$file" ] && jq -e 'type == "array"' "$file" >/dev/null 2>&1; then
    msgs=$(cat "$file")
  fi
  jq -c --arg outcome "$outcome" --argjson now "$(now)" '
    def epoch: if . == null then null elif . > 100000000000 then (. / 1000 | floor) else . end;
    . as $m
    | [ $m[] | select(.type == "rate_limit_event") | .rate_limit_info ] as $rl
    # Latest event per limit type decides whether that limit is still rejected.
    | ( $rl | map(select(.rateLimitType != null)) | group_by(.rateLimitType) | map(last)
        | map(select(.status == "rejected")) ) as $typed
    | ( $rl | map(select(.rateLimitType == null and .status == "rejected")) ) as $untyped
    | ( $typed + $untyped
        | map({type: (.rateLimitType // "unknown"), resets_at: (.resetsAt | epoch)}) ) as $limits
    | ( [ $m[] | select(.type == "assistant" and .error != null) | .error ]
        + [ $m[] | select(.type == "system" and .subtype == "api_retry") | .error ] ) as $errors
    | ( [ $m[] | select(.type == "result") ] | last ) as $result
    | ( [ $result.result?, ($result.errors? // [] | .[]?),
          ( [ $m[] | select(.type == "assistant") | .message.content[]? | select(.type == "text") | .text ] | last ) ]
        | map(select(type == "string")) | join("\n") ) as $text
    | ( $text | test("(You.ve hit your|You.ve reached your|usage limit reached)"; "i") ) as $limit_text
    | ( [ $text | scan("limit reached\\|([0-9]{10,13})") | .[0] | tonumber | epoch ] ) as $text_resets
    | ( [ $rl[] | select(.isUsingOverage == true or .overageInUse == true) ] | length > 0 ) as $overage
    # A run that finished is a success even if it saw limit events on the way
    # (for example a retried 429). Only a failed run is classified further.
    | ( $result == null or $result.is_error == true or ($outcome != "" and $outcome != "success") ) as $failed
    | ( ($errors | last) as $last_error
        # The action exited cleanly without running Claude: it skips itself, for
        # example when a PR changes the workflow file (it must match the default
        # branch), or for forks. Nothing ran, so nothing failed.
        | if ($m | length) == 0 and $outcome == "success" then "skipped"
          elif ($failed | not) then "success"
          elif any($errors[]; . == "authentication_failed" or . == "oauth_org_not_allowed"
                 or . == "account_on_hold" or . == "verification_required") then "auth"
          elif any($errors[]; . == "billing_error")
               or ($text | test("out of usage credits|out of extra usage|requires usage credits|add funds"; "i")) then "billing"
          elif ($limits | length > 0) or $limit_text or $last_error == "rate_limit" then "usage_limit"
          elif ($m | length) == 0 or $result == null then "infrastructure"
          elif any($errors[]; . == "overloaded" or . == "server_error" or . == "cloud_credential_error") then "infrastructure"
          else "error" end ) as $category
    # Wait for every rejected allowance: the latest known reset wins. Past or
    # missing reset times are ignored; then the bounded backoff applies.
    | ( [ ($limits[] | .resets_at), $text_resets[] ] | map(select(. != null and . > $now)) | max ) as $reset
    | {
        category: $category,
        resume_at: (if $category == "usage_limit" then $reset else null end),
        limits: (if $category == "usage_limit" then $limits else [] end),
        overage: $overage,
        detail: ( if $category == "usage_limit" then "usage limit"
                  else ($errors | last // $result.subtype // (if ($m | length) == 0 then "no output" else "" end)) end ),
        session_id: ([ $m[] | .session_id? | select(. != null) ] | last)
      }
  ' <<<"$msgs"
}

# ------------------------------------------------------------- next-resume
next_resume() {
  local attempt=$1 reset=${2:-} t=${3:-$(now)}
  if [[ "$reset" =~ ^[0-9]+$ ]] && [ "$reset" -gt "$t" ]; then
    echo $((reset + RESET_BUFFER_SECONDS))
  else
    local i=$((attempt - 1)); [ "$i" -lt 0 ] && i=0
    [ "$i" -ge "${#BACKOFF_SECONDS[@]}" ] && i=$((${#BACKOFF_SECONDS[@]} - 1))
    echo $((t + BACKOFF_SECONDS[i]))
  fi
}

# -------------------------------------------------------------- checkpoint
checkpoint() {
  local branch=${1:-}
  if [ -z "$branch" ]; then branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true); fi
  if [[ "$branch" != claude/* ]]; then echo "No claude/ branch to checkpoint."; return 0; fi
  if [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)" != "$branch" ]; then
    echo "Workspace is not on $branch; nothing to checkpoint."; return 0
  fi
  git add -A
  if ! git diff --cached --quiet; then
    git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
      commit -q -m "WIP: checkpoint before Claude usage-limit pause" \
      -m "Uncommitted work saved by the pipeline. The resumed run reviews and continues it."
  fi
  # Push with the workflow token (the Claude App token is already revoked).
  # GITHUB_TOKEN pushes do not start workflows, so this cannot loop.
  local remote=${CHECKPOINT_REMOTE:-"https://x-access-token:${GH_TOKEN}@github.com/${REPO}.git"}
  # Never write into the worktree here: it is the content being checkpointed.
  local err; err=$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/checkpoint-err.XXXXXX")
  if git -c credential.helper= push -q "$remote" "HEAD:refs/heads/$branch" 2>"$err"; then
    echo "checkpoint_sha=$(git rev-parse HEAD)"
  else
    echo "Checkpoint push failed (workflow files cannot be pushed with GITHUB_TOKEN):" >&2
    sed 's/x-access-token:[^@]*@/x-access-token:***@/g' "$err" >&2
    echo "checkpoint_sha="
  fi
  rm -f "$err"
}

# ------------------------------------------------------------ GitHub state
latest_state() {  # latest state JSON on issue/PR $1, or empty
  gh api --paginate "repos/$REPO/issues/$1/comments?per_page=100" \
    --jq ".[] | select(.user.login == \"github-actions[bot]\") | .body | select(startswith(\"$STATE_MARKER\")) | capture(\"^<!-- claude-usage-state:v1 (?<b>[A-Za-z0-9+/=]+) -->\").b" \
    | tail -1 | { read -r b || true; [ -n "${b:-}" ] && printf '%s' "$b" | jq -Rr '@base64d' || true; }
}

ensure_labels() {
  gh label create "$PAUSED_LABEL" -R "$REPO" --color fbca04 --description "Paused by a Claude usage limit; resumes automatically" --force >/dev/null
  gh label create "$RESUMING_LABEL" -R "$REPO" --color 0e8a16 --description "Resumed after a Claude usage limit" --force >/dev/null
  gh label create "$NEEDS_HUMAN_LABEL" -R "$REPO" --color b60205 --description "Automation stopped; needs a human" --force >/dev/null
}

set_labels() {  # number add-label|"" remove-labels...
  local n=$1 add=$2; shift 2
  local r; for r in "$@"; do gh issue edit "$n" -R "$REPO" --remove-label "$r" >/dev/null 2>&1 || true; done
  if [ -n "$add" ]; then gh issue edit "$n" -R "$REPO" --add-label "$add" >/dev/null; fi
}

post_state() {  # number state-json human-markdown
  local b; b=$(jq -c . <<<"$2" | jq -Rr '@base64')
  printf '%s%s -->\n%s\n' "$STATE_MARKER" "$b" "$3" > state-comment.md
  gh issue comment "$1" -R "$REPO" --body-file state-comment.md >/dev/null
  rm -f state-comment.md
}

limits_text() {
  jq -r 'if (.limits | length) == 0 then "not reported"
         else [.limits[] | "\(.type)" + (if .resets_at then " (resets \(.resets_at | strftime("%Y-%m-%d %H:%M UTC")))" else " (no reset time)" end)] | join(", ") end' <<<"$1"
}

# covers SUCCEEDED_KIND PAUSED_KIND: does a successful run of the first kind
# complete the paused task of the second kind on the same issue/PR?
#   implement   <- implement                (the issue's implementation)
#   pr_followup <- pr_followup, autofix     (both carry out requests on the PR)
#   autofix     <- autofix, pr_followup
#   review      <- review                   (a newer review supersedes it)
covers() {
  case "$2" in
    implement) [ "$1" = implement ] ;;
    pr_followup|autofix) [ "$1" = pr_followup ] || [ "$1" = autofix ] ;;
    review) [ "$1" = review ] ;;
    *) return 1 ;;
  esac
}

# ------------------------------------------------------------------ finish
# Env: REPO GH_TOKEN ANCHOR KIND WORKFLOW INPUTS(JSON) BRANCH CLASSIFICATION(JSON)
#      USAGE_RETRY CHECKPOINT_SHA RUN_URL TASK
finish() {
  local category; category=$(jq -r .category <<<"$CLASSIFICATION")
  local overage; overage=$(jq -r .overage <<<"$CLASSIFICATION")
  ensure_labels
  if [ "$overage" = "true" ]; then
    gh issue comment "$ANCHOR" -R "$REPO" --body "**Warning:** this Claude run drew on extra usage (paid credits) that is enabled on the account. The pipeline never enables or selects paid usage, and it cannot turn it off. Disable extra usage in your Claude account settings to keep runs on the plan's allowance. [Run]($RUN_URL)" >/dev/null
  fi

  if [ "$category" = "usage_limit" ] && [ "$KIND" = "notify" ]; then
    # Nothing the scheduler can resume (for example @claude on a person's own PR).
    local reset; reset=$(jq -r '.resume_at // empty' <<<"$CLASSIFICATION")
    gh issue comment "$ANCHOR" -R "$REPO" --body "**Paused: Claude usage limit** ($TASK). Limits: $(limits_text "$CLASSIFICATION"). $( [ -n "$reset" ] && echo "Allowance returns after **$(fmt_time "$reset")**." || echo "No reset time was reported.") This request cannot be resumed automatically; mention @claude again after that time. [Run]($RUN_URL)" >/dev/null
    return 0
  fi

  if [ "$category" = "usage_limit" ]; then
    local prev attempt first t reset resume
    prev=$(latest_state "$ANCHOR")
    t=$(now)
    attempt=1; first=$t
    if [ "${USAGE_RETRY:-false}" = "true" ] && [ -n "$prev" ]; then
      attempt=$(( $(jq -r '.attempt // 0' <<<"$prev") + 1 ))
      first=$(jq -r ".first_paused_at // $t" <<<"$prev")
    fi
    reset=$(jq -r '.resume_at // empty' <<<"$CLASSIFICATION")
    resume=$(next_resume "$attempt" "$reset" "$t")

    if [ "$attempt" -gt "$MAX_ATTEMPTS" ] || [ $((resume - first)) -gt "$MAX_PAUSE_SECONDS" ]; then
      set_labels "$ANCHOR" "$NEEDS_HUMAN_LABEL" "$PAUSED_LABEL" "$RESUMING_LABEL"
      gh issue comment "$ANCHOR" -R "$REPO" --body "**Stopped retrying after Claude usage limits** ($TASK). $((attempt - 1)) resume attempt(s) since $(fmt_time "$first") did not get through, so the task needs a human. Committed work stays on \`${BRANCH:-n/a}\`. Mention @claude to continue. [Run]($RUN_URL)" >/dev/null
      echo "Retry budget exhausted."; return 0
    fi

    local state inputs=${INPUTS:-}
    [ -n "$inputs" ] || inputs='{}'
    state=$(jq -n --arg kind "$KIND" --arg workflow "$WORKFLOW" --argjson inputs "$inputs" \
      --arg branch "${BRANCH:-}" --arg task "$TASK" --arg run "$RUN_URL" --arg cp "${CHECKPOINT_SHA:-}" \
      --argjson attempt "$attempt" --argjson first "$first" --argjson resume "$resume" --argjson t "$t" \
      --argjson c "$CLASSIFICATION" \
      '{v:1, status:"paused", kind:$kind, workflow:$workflow, inputs:$inputs, branch:$branch, task:$task,
        attempt:$attempt, first_paused_at:$first, paused_at:$t, resume_at:$resume,
        reset_reported:($c.resume_at != null), limits:$c.limits, checkpoint:$cp, run:$run, stale_count:0}')
    local how="the latest reported reset, plus 2 minutes"
    [ -z "$reset" ] && how="no reset time was reported, so a bounded backoff applies"
    local progress="No uncommitted work."
    [ -n "${CHECKPOINT_SHA:-}" ] && progress="Work saved as \`${CHECKPOINT_SHA:0:7}\` on \`$BRANCH\`."
    [ -z "${CHECKPOINT_SHA:-}" ] && [ -n "${BRANCH:-}" ] && progress="Committed work stays on \`$BRANCH\`."
    post_state "$ANCHOR" "$state" "### Paused: Claude usage limit

| | |
| --- | --- |
| Task | $TASK |
| Limits | $(limits_text "$CLASSIFICATION") |
| Resumes after | **$(fmt_time "$resume")** ($how) |
| Attempt | $attempt of $MAX_ATTEMPTS |
| Progress | $progress |

The task continues from where it stopped once the scheduler's next check (every 15 minutes) passes this time. Usage-limit pauses do not count toward the 3-round correction limit. The pipeline never switches to paid usage or changes model. [Run]($RUN_URL)"
    set_labels "$ANCHOR" "$PAUSED_LABEL" "$RESUMING_LABEL"
    echo "Paused until $(fmt_time "$resume")."
    return 0
  fi

  # Not a usage limit.
  local detail msg="" prev
  detail=$(jq -r '.detail // ""' <<<"$CLASSIFICATION")
  case "$category" in
    success)
      [ "${USAGE_RETRY:-false}" = "true" ] && msg="**Resumed after the usage limit and finished:** $TASK. [Run]($RUN_URL)" ;;
    skipped)
      echo "::notice::Claude did not run (the action skipped itself, for example because this PR changes the workflow file)."
      [ "${USAGE_RETRY:-false}" = "true" ] && msg="Resume after the usage limit did not start Claude (the action skipped the run): $TASK. Mention @claude to continue. [Run]($RUN_URL)" ;;
    auth)
      msg="**Claude authentication failed** ($detail): $TASK. This is not a usage limit and will not be retried. Check the \`CLAUDE_CODE_OAUTH_TOKEN\` secret (\`claude setup-token\`), then mention @claude. [Run]($RUN_URL)" ;;
    billing)
      msg="**Claude reported a billing or usage-credit problem** ($detail): $TASK. It will not be retried, and the pipeline never enables paid usage. [Run]($RUN_URL)" ;;
    infrastructure)
      msg="**Infrastructure error** (${detail:-setup failed}): $TASK. This is not a usage limit and will not be retried automatically. Re-run the workflow or mention @claude. [Run]($RUN_URL)" ;;
    error)
      msg="**Claude run failed** (${detail:-error}): $TASK. This is not a usage limit and will not be retried automatically. [Run]($RUN_URL)" ;;
  esac

  prev=$(latest_state "$ANCHOR")
  if [ "${USAGE_RETRY:-false}" = "true" ]; then
    # The resumed task has reported back, whatever the outcome: end its
    # recovery, recording that in the state so nothing acts on it again.
    set_labels "$ANCHOR" "" "$PAUSED_LABEL" "$RESUMING_LABEL"
    if [ -n "$prev" ]; then
      post_state "$ANCHOR" "$(jq --argjson t "$(now)" '.status = "ended" | .ended_at = $t' <<<"$prev")" "${msg:-Resumed task reported back: $TASK. [Run]($RUN_URL)}"
      msg=""
    fi
  elif [ "$category" = "success" ] && [ -n "$prev" ] && covers "$KIND" "$(jq -r .kind <<<"$prev")" \
       && jq -e '.status == "paused" or .status == "resuming"' <<<"$prev" >/dev/null; then
    # A later run (for example a person's @claude) finished the paused work.
    # Retire the recovery so reviews are no longer skipped and the scheduler
    # does not replay completed work.
    set_labels "$ANCHOR" "" "$PAUSED_LABEL" "$RESUMING_LABEL"
    post_state "$ANCHOR" "$(jq --argjson t "$(now)" --arg by "$TASK" '.status = "retired" | .retired_at = $t | .retired_by = $by' <<<"$prev")" \
      "**Usage-limit recovery retired:** $TASK finished, so the paused $(jq -r .task <<<"$prev") will not be resumed. [Run]($RUN_URL)"
  fi
  if [ -n "$msg" ]; then gh issue comment "$ANCHOR" -R "$REPO" --body "$msg" >/dev/null; fi
  # Reporting succeeded. The workflow decides separately whether the run failed.
  return 0
}

# -------------------------------------------------------------------- tick
# Env: REPO GH_TOKEN [FORCE_NUMBER] RUN_URL
tick() {
  ensure_labels
  local default_branch t; default_branch=$(gh api "repos/$REPO" --jq .default_branch); t=$(now)
  local numbers
  numbers=$( { gh api --paginate "repos/$REPO/issues?state=open&labels=$PAUSED_LABEL&per_page=100" --jq '.[].number'
               gh api --paginate "repos/$REPO/issues?state=open&labels=$RESUMING_LABEL&per_page=100" --jq '.[].number'; } | sort -un)
  local active=0 due=() rows="" n state status
  for n in $numbers; do
    state=$(latest_state "$n")
    if [ -z "$state" ]; then echo "#$n has a pause label but no state; skipping."; continue; fi
    status=$(jq -r .status <<<"$state")
    if [ "$status" = "resuming" ]; then
      if [ $((t - $(jq -r '.dispatched_at // 0' <<<"$state"))) -lt "$STALE_RESUME_SECONDS" ]; then
        active=$((active + 1))
      else
        # The resumed run never reported back (cancelled or lost). Retry, bounded.
        local stale; stale=$(( $(jq -r '.stale_count // 0' <<<"$state") + 1 ))
        if [ "$stale" -gt 2 ]; then
          set_labels "$n" "$NEEDS_HUMAN_LABEL" "$PAUSED_LABEL" "$RESUMING_LABEL"
          gh issue comment "$n" -R "$REPO" --body "Resumed runs for this task did not report back $stale times; automatic resumption stopped. [Scheduler run]($RUN_URL)" >/dev/null
          continue
        fi
        state=$(jq --argjson t "$t" --argjson s "$stale" '.status = "paused" | .resume_at = $t | .stale_count = $s' <<<"$state")
        post_state "$n" "$state" "The resumed run did not report back within 3 hours; scheduling it again (retry $stale of 2)."
        set_labels "$n" "$PAUSED_LABEL" "$RESUMING_LABEL"
        status=paused
      fi
    fi
    if [ "$status" = "paused" ]; then
      local at; at=$(jq -r .resume_at <<<"$state")
      if [ "$at" -le "$t" ] || [ "${FORCE_NUMBER:-}" = "$n" ]; then due+=("$at:$n"); fi
    fi
    rows+="| #$n | $(jq -r .task <<<"$state" | tr '|' '/') | $status | $(limits_text "$state") | $(fmt_time "$(jq -r .resume_at <<<"$state")") | $(jq -r .attempt <<<"$state")/$MAX_ATTEMPTS |"$'\n'
  done

  update_status_issue "$rows"

  # One resumed task at a time: they share the same account allowance.
  if [ "$active" -gt 0 ]; then echo "A resumed task is still running; waiting."; return 0; fi
  if [ "${#due[@]}" -eq 0 ]; then echo "Nothing due."; return 0; fi
  n=$(printf '%s\n' "${due[@]}" | sort -n | awk -F: 'NR == 1 {print $2}')  # awk reads all: no SIGPIPE
  state=$(latest_state "$n")
  local wf args=()
  wf=$(jq -r .workflow <<<"$state")
  case "$wf" in claude.yml|claude-autofix.yml|claude-code-review.yml) ;; *) echo "Unknown workflow $wf"; return 1 ;; esac
  while IFS=$'\t' read -r k v; do
    [[ "$k" =~ ^[a-z_]+$ ]] || continue
    args+=(-f "$k=$v")
  done < <(jq -r '.inputs | to_entries[] | select(.value != "" and .value != null) | "\(.key)\t\(.value)"' <<<"$state")
  gh workflow run "$wf" -R "$REPO" --ref "$default_branch" "${args[@]}" -f usage_retry=true
  state=$(jq --argjson t "$t" '.status = "resuming" | .dispatched_at = $t' <<<"$state")
  post_state "$n" "$state" "### Resuming after Claude usage limit

Continuing: $(jq -r .task <<<"$state") (attempt $(jq -r .attempt <<<"$state") of $MAX_ATTEMPTS). Work continues from \`$(jq -r '.branch // "n/a"' <<<"$state")\`; completed work is not redone. [Scheduler run]($RUN_URL)"
  set_labels "$n" "$RESUMING_LABEL" "$PAUSED_LABEL"
  echo "Dispatched $wf for #$n."
}

update_status_issue() {
  local rows=$1 issue body
  issue=$(gh api "repos/$REPO/issues?state=open&labels=$STATUS_LABEL&per_page=1" --jq '.[0].number // empty')
  if [ -z "$rows" ]; then
    body="No Claude tasks are paused for usage limits.

_Updated by the usage-limit scheduler. Last check: $(fmt_time "$(now)")._"
  else
    body="Claude tasks paused by usage limits. Each resumes automatically after its time; one at a time.

| Item | Task | Status | Limits | Resumes after | Attempt |
| --- | --- | --- | --- | --- | --- |
$rows
_Updated by the usage-limit scheduler. Last check: $(fmt_time "$(now)")._"
  fi
  if [ -z "$issue" ]; then
    [ -z "$rows" ] && return 0
    gh label create "$STATUS_LABEL" -R "$REPO" --color 1d76db --description "Claude pipeline status board" --force >/dev/null
    gh issue create -R "$REPO" --title "Claude pipeline: usage-limit status" --label "$STATUS_LABEL" --body "$body" >/dev/null
  else
    gh issue edit "$issue" -R "$REPO" --body "$body" >/dev/null
  fi
}

cmd=${1:-}; shift || true
case "$cmd" in
  classify) classify "$@" ;;
  next-resume) next_resume "$@" ;;
  checkpoint) checkpoint "$@" ;;
  finish) finish ;;
  tick) tick ;;
  *) echo "usage: $0 classify|next-resume|checkpoint|finish|tick" >&2; exit 2 ;;
esac
