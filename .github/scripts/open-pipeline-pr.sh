#!/usr/bin/env bash
# Open the pipeline PR for an issue, and request its Claude review, so that an
# error from GitHub never loses a PR that was actually created, and recovery
# never creates a duplicate PR or a duplicate review.
#
#   open-pipeline-pr.sh open             create (or recover) the PR
#   open-pipeline-pr.sh dispatch-review N   start Claude Code Review of PR #N once
#
# Why: GitHub can create the PR and still answer with an error (run 48600637243:
# PR #12 was created at 17:05:36, then `gh pr create` failed at 17:05:42 with
# "GraphQL: Something went wrong"). After any failure we therefore look for the
# PR before deciding anything. Retrying is safe because GitHub refuses a second
# open PR for the same head and base ("A pull request already exists"), which is
# treated as confirmation too.
#
# open: env REPO NUMBER BRANCH DEFAULT_BRANCH TITLE BODY_FILE AUTO_LABEL
#       GITHUB_OUTPUT [RUN_URL] [PR_CREATE_ATTEMPTS] [PR_CREATE_BACKOFF] [PR_SETTLE]
#   outputs pr_outcome = created | recovered | existing | none, and pr_number
#   (created, recovered and existing). Exit 1 only when no PR exists, after
#   posting the reason on the issue.
# dispatch-review: env REPO DEFAULT_BRANCH [PR_CREATE_BACKOFF] [PR_SETTLE]
#   Exit 1 if the review could not be started (reported as an error).
set -euo pipefail

ATTEMPTS=${PR_CREATE_ATTEMPTS:-4}
read -r -a BACKOFF <<<"${PR_CREATE_BACKOFF:-10 30 60}"   # seconds between attempts (bounded)
read -r -a SETTLE <<<"${PR_SETTLE:-2 5 10}"              # re-checks after an error (API lag)
SLEEP=${PIPELINE_SLEEP:-sleep}                           # tests replace this
REVIEW_TITLE_PREFIX="Claude Code Review of PR #"        # run-name in claude-code-review.yml

one_line() { tr '\n\r' '  ' | cut -c1-400; }
out() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }

# Open PR from exactly this branch into the default branch, or empty.
find_exact() {
  gh pr list -R "$REPO" --state open --limit 100 --json number,headRefName,baseRefName \
    --jq "[.[] | select(.headRefName == \"$BRANCH\" and .baseRefName == \"$DEFAULT_BRANCH\")][0].number // empty"
}
# Any open pipeline PR for this issue (the pre-create duplicate check).
find_for_issue() {
  gh pr list -R "$REPO" --state open --limit 100 --json number,headRefName \
    --jq "[.[] | select(.headRefName == \"$BRANCH\" or (.headRefName | startswith(\"claude/issue-$NUMBER-\")))][0].number // empty"
}
# After an error: look again, waiting for the API to catch up. A failed lookup
# counts as "not seen"; the next create attempt is still safe (see above).
settle_lookup() {  # [extra delays...]
  local d n
  for d in 0 "${SETTLE[@]}" "$@"; do
    [ "$d" = 0 ] || $SLEEP "$d"
    n=$(find_exact 2>/dev/null || true)
    if [ -n "$n" ]; then echo "$n"; return 0; fi
  done
  return 1
}

# transient | exists | not_permitted | no_commits | permanent
classify_error() {
  local m=$1
  shopt -s nocasematch
  if [[ $m =~ (a\ pull\ request\ already\ exists) ]]; then echo exists
  elif [[ $m =~ (not\ permitted\ to\ create\ or\ approve\ pull\ requests) ]]; then echo not_permitted
  elif [[ $m =~ (no\ commits\ between) ]]; then echo no_commits
  elif [[ $m =~ (something\ went\ wrong|http\ 5[0-9][0-9]|\ 50[0234]\ |bad\ gateway|service\ unavailable|gateway\ time-?out|timed?\ ?out|timeout|connection\ (reset|refused)|unexpected\ eof|tls\ handshake|secondary\ rate\ limit|submitted\ too\ quickly|was\ abused|could\ not\ resolve\ host) ]]; then echo transient
  else echo permanent
  fi
  shopt -u nocasematch
}

fail_open() {  # message for the issue
  echo "::error title=Pull request not opened::$1"
  gh issue comment "$NUMBER" -R "$REPO" --body "$1${RUN_URL:+ [Run]($RUN_URL)}" >/dev/null || true
  exit 1
}

confirmed() {  # number how
  local n=$1 how=$2 labels
  # Label the PR (gh adds labels in a second call, which the error may have cut off).
  labels=$(gh pr view "$n" -R "$REPO" --json labels --jq '[.labels[].name] | join(",")' 2>/dev/null || echo "?")
  case ",$labels," in
    *",$AUTO_LABEL,"*) ;;
    *) gh pr edit "$n" -R "$REPO" --add-label "$AUTO_LABEL" >/dev/null 2>&1 \
         || echo "::warning::Could not add $AUTO_LABEL to PR #$n." ;;
  esac
  if [ "$how" = recovered ]; then
    echo "::warning title=Pull request recovered::GitHub reported an error, but PR #$n was created for $BRANCH; continuing with it."
    [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "GitHub reported an error while opening the PR, but PR #$n exists for \`$BRANCH\`; the pipeline continued with it." >> "$GITHUB_STEP_SUMMARY"
  fi
  echo "PR #$n ($how) for $BRANCH."
  out pr_outcome "$how"; out pr_number "$n"
  exit 0
}

cmd_open() {
  local existing n attempt=1 err msg kind url
  existing=$(find_for_issue)
  if [ -n "$existing" ]; then
    echo "PR #$existing already exists for issue #$NUMBER; not opening another."
    out pr_outcome existing; out pr_number "$existing"; exit 0
  fi
  err=$(mktemp)
  while :; do
    if url=$(gh pr create -R "$REPO" --base "$DEFAULT_BRANCH" --head "$BRANCH" \
          --title "$TITLE" --body-file "$BODY_FILE" --label "$AUTO_LABEL" 2>"$err"); then
      n=$(grep -oE '/pull/[0-9]+' <<<"$url" | tail -1 | cut -d/ -f3 || true)
      [ -n "$n" ] || n=$(settle_lookup || true)
      [ -n "$n" ] || fail_open "GitHub reported success for \`$BRANCH\` but no PR can be found. Check the PRs before re-running."
      confirmed "$n" created
    fi
    msg=$(one_line < "$err")
    echo "::warning::Opening the PR, attempt $attempt/$ATTEMPTS failed: $msg"
    # Ambiguous: GitHub may have created it anyway.
    if n=$(settle_lookup); then confirmed "$n" recovered; fi
    kind=$(classify_error "$msg")
    case "$kind" in
      exists)
        # GitHub itself confirms the PR; give the list API longer to show it.
        if n=$(settle_lookup "${BACKOFF[@]}"); then confirmed "$n" recovered; fi
        fail_open "GitHub says a PR from \`$BRANCH\` already exists, but it cannot be found (closed, or a different base?). Not opening another. Check the PRs for this branch." ;;
      not_permitted)
        fail_open "Claude pushed \`$BRANCH\`, but the workflow is not allowed to open pull requests. Enable *Settings → Actions → General → Allow GitHub Actions to create and approve pull requests*, or open it manually." ;;
      no_commits)
        echo "Branch $BRANCH has no new commits."; out pr_outcome none; exit 0 ;;
      transient)
        if [ "$attempt" -ge "$ATTEMPTS" ]; then
          fail_open "Claude pushed \`$BRANCH\`, but GitHub kept failing to open the pull request ($ATTEMPTS attempts; last error: $msg). No PR exists for it, so nothing was duplicated. Re-run the workflow or open the PR manually."
        fi
        local wait=${BACKOFF[$((attempt - 1))]:-${BACKOFF[${#BACKOFF[@]}-1]}}
        echo "Transient GitHub error; retrying in ${wait}s."
        $SLEEP "$wait"
        attempt=$((attempt + 1)) ;;
      *)
        fail_open "Claude pushed \`$BRANCH\`, but GitHub refused to open the pull request: $msg. No PR exists for it." ;;
    esac
  done
}

# Start the Claude review once. Dispatches are recognised by run-name, so an
# error after GitHub accepted the dispatch does not lead to a second one (and
# claude-code-review.yml cancels an older run for the same PR anyway).
cmd_dispatch_review() {
  local pr=$1 t0 attempt=1 err msg d
  [[ "$pr" =~ ^[0-9]+$ ]] || { echo "::error::Invalid PR number '$pr'"; exit 1; }
  # Small margin for clock skew between the runner and GitHub.
  t0=$(date -u -d '-60 seconds' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-60S +%Y-%m-%dT%H:%M:%SZ)
  err=$(mktemp)
  started() {
    gh api "repos/$REPO/actions/workflows/claude-code-review.yml/runs?event=workflow_dispatch&per_page=30" \
      --jq "[.workflow_runs[] | select(.display_title == \"$REVIEW_TITLE_PREFIX$pr\" and .created_at >= \"$t0\")] | length" 2>/dev/null || echo 0
  }
  while :; do
    if gh workflow run claude-code-review.yml -R "$REPO" --ref "$DEFAULT_BRANCH" -f pr_number="$pr" 2>"$err"; then
      echo "Claude Code Review of PR #$pr requested."; return 0
    fi
    msg=$(one_line < "$err")
    echo "::warning::Requesting Claude Code Review, attempt $attempt/$ATTEMPTS failed: $msg"
    for d in 0 "${SETTLE[@]}"; do
      [ "$d" = 0 ] || $SLEEP "$d"
      if [ "$(started)" -gt 0 ]; then echo "The review run was started despite the error."; return 0; fi
    done
    if [ "$(classify_error "$msg")" != transient ] || [ "$attempt" -ge "$ATTEMPTS" ]; then
      echo "::error title=Claude Code Review not requested::Could not start Claude Code Review of PR #$pr: $msg. Run it from the Actions tab (pr_number=$pr)."
      return 1
    fi
    $SLEEP "${BACKOFF[$((attempt - 1))]:-${BACKOFF[${#BACKOFF[@]}-1]}}"
    attempt=$((attempt + 1))
  done
}

case "${1:-}" in
  open) cmd_open ;;
  dispatch-review) cmd_dispatch_review "${2:-}" ;;
  classify-error) classify_error "${2:-}" ;;
  *) echo "usage: $0 open | dispatch-review PR | classify-error MESSAGE" >&2; exit 2 ;;
esac
