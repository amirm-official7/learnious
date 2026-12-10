#!/usr/bin/env bash
# Tests for open-pipeline-pr.sh: ambiguous PR-creation failures (run 48600637243),
# bounded retries, and no duplicate PRs or review requests. Offline (testlib/gh).
#   bash .github/scripts/test-pr-create.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/open-pipeline-pr.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1: expected [$2] got [$3]"; fi; }

INCIDENT="pull request create failed: GraphQL: Something went wrong while executing your query on 2026-12-10T17:05:42Z. Please include \`C7D3:1B5FBB:40ED76:44F1A8:6B1ADBDD\` when reporting this issue."
setup() {
  export MOCK; MOCK=$(mktemp -d "$TMP/m.XXXX"); mkdir -p "$MOCK/api"; : > "$MOCK/calls.log"; : > "$MOCK/sleeps"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "$1" >> "$MOCK/sleeps"' > "$MOCK/fake-sleep"; chmod +x "$MOCK/fake-sleep"
  export PATH="$HERE/testlib:$PATH" REPO=o/r NUMBER=11 BRANCH=claude/issue-11-20261210-1704 DEFAULT_BRANCH=main \
    TITLE="Fix it (#11)" BODY_FILE="$MOCK/pr.md" AUTO_LABEL=claude:auto GITHUB_OUTPUT="$MOCK/out" \
    GITHUB_STEP_SUMMARY="$MOCK/summary" RUN_URL=https://example/run PIPELINE_SLEEP="$MOCK/fake-sleep" \
    PR_CREATE_ATTEMPTS=4 PR_CREATE_BACKOFF="10 30 60" PR_SETTLE="2 5" MOCK_PR_LIST_LAG=0
  echo "Closes #11" > "$BODY_FILE"; : > "$GITHUB_OUTPUT"
}
script() { printf '%s\n' "${@:2}" > "$MOCK/$1"; }          # script FILE line...
run() { RC=0; OUTPUT=$("$SCRIPT" "$@" 2>&1) || RC=$?; }
output() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT" | tail -1; }
creates() { grep -c '^pr create [0-9]' "$MOCK/calls.log" || true; }       # PRs actually created
attempts() { grep -c '^pr create' "$MOCK/calls.log" || true; }            # create calls
issue_comments() { jq length "$MOCK/api/repos__o__r__issues__11__comments.json" 2>/dev/null || echo 0; }
sleeps() { tr '\n' ' ' < "$MOCK/sleeps" | sed 's/ $//'; }
dispatches() { grep -c '^dispatch claude-code-review.yml' "$MOCK/calls.log" || true; }

echo "== normal creation"
setup; run open
check "creates the PR" "0:created:12" "$RC:$(output pr_outcome):$(output pr_number)"
check "one PR, one call" "1:1" "$(creates):$(attempts)"
check "labelled at creation; no extra label call" 0 "$(grep -c '^label 12' "$MOCK/calls.log" || true)"
check "no retries, no waiting" "" "$(sleeps)"

echo "== run 48600637243: GitHub errors after creating the PR"
setup; script pr_create_script "ghost:$INCIDENT"; run open
check "recovers the created PR" "0:recovered:12" "$RC:$(output pr_outcome):$(output pr_number)"
check "no second PR and no second create call" "1:1" "$(creates):$(attempts)"
check "adds the label the error cut off" 1 "$(grep -c '^label 12 claude:auto$' "$MOCK/calls.log" || true)"
check "no misleading failure comment on the issue" 0 "$(issue_comments)"
check "warns that the PR was recovered" yes "$(grep -q '::warning title=Pull request recovered::' <<<"$OUTPUT" && echo yes || echo no)"
check "found immediately: no backoff" "" "$(sleeps)"

echo "== the created PR shows up late in the list (API lag)"
setup; export MOCK_PR_LIST_LAG=2; script pr_create_script "ghost:$INCIDENT"; run open
check "re-checks until it appears" "0:recovered:12" "$RC:$(output pr_outcome):$(output pr_number)"
check "waited only the settle delays" "2 5" "$(sleeps)"
check "never retried the create" "1:1" "$(creates):$(attempts)"

setup; export MOCK_PR_LIST_LAG=4; script pr_create_script "ghost:$INCIDENT"; run open
check "still hidden after settling: the retry is refused as a duplicate, then the PR is found" "0:recovered:12" "$RC:$(output pr_outcome):$(output pr_number)"
check "GitHub refused the second PR; only one exists" "1:2" "$(creates):$(attempts)"

setup; export MOCK_PR_LIST_LAG=100; script pr_create_script "ghost:$INCIDENT"; run open
check "never visible: fails without creating another PR" "1:1" "$RC:$(creates)"
check "and says it already exists" yes "$(jq -r '.[0].body' "$MOCK/api/repos__o__r__issues__11__comments.json" | grep -q 'already exists' && echo yes || echo no)"
check "no reviews requested for an unconfirmed PR" "" "$(output pr_number)"

echo "== transient errors are retried with bounded backoff"
setup; script pr_create_script "fail:HTTP 502: Bad Gateway" "fail:$INCIDENT"; run open
check "created on the third attempt" "0:created:12" "$RC:$(output pr_outcome):$(output pr_number)"
check "one PR" 1 "$(creates)"
check "backoff between attempts (after each settle check)" "2 5 10 2 5 30" "$(sleeps)"

setup; script pr_create_script "fail:HTTP 503: Service Unavailable" "fail:HTTP 503" "fail:HTTP 503" "fail:HTTP 503" "fail:HTTP 503"
run open
check "gives up after PR_CREATE_ATTEMPTS" "1:4:0" "$RC:$(attempts):$(creates)"
check "the issue gets the reason, once" 1 "$(issue_comments)"
check "the reason is accurate" yes "$(jq -r '.[0].body' "$MOCK/api/repos__o__r__issues__11__comments.json" | grep -q 'kept failing to open the pull request (4 attempts' && echo yes || echo no)"
check "bounded waits: backoff 10 30 60 only" "10 30 60" "$(grep -vxE '2|5' "$MOCK/sleeps" | tr '\n' ' ' | sed 's/ $//')"

echo "== permanent errors are not retried"
setup; script pr_create_script "fail:pull request create failed: GraphQL: GitHub Actions is not permitted to create or approve pull requests (createPullRequest)"
run open
check "not permitted: one attempt, fails" "1:1" "$RC:$(attempts)"
check "not permitted: points to the setting" yes "$(jq -r '.[0].body' "$MOCK/api/repos__o__r__issues__11__comments.json" | grep -q 'Allow GitHub Actions to create and approve pull requests' && echo yes || echo no)"
setup; script pr_create_script "fail:HTTP 422: Validation Failed"; run open
check "other rejection: one attempt, fails" "1:1" "$RC:$(attempts)"
setup; script pr_create_script "fail:pull request create failed: GraphQL: No commits between main and $BRANCH"; run open
check "no commits: nothing to open, not an error" "0:none" "$RC:$(output pr_outcome)"

echo "== existing PRs are never duplicated"
setup; echo '[{"number":10,"headRefName":"claude/issue-11-20261210-1600","baseRefName":"main","state":"OPEN"}]' > "$MOCK/pr_list.json"; run open
check "a PR for the issue exists: reported, nothing created" "0:existing:10:0" "$RC:$(output pr_outcome):$(output pr_number):$(attempts)"
setup; echo '[{"number":10,"headRefName":"claude/issue-111-x","baseRefName":"main","state":"OPEN"}]' > "$MOCK/pr_list.json"; run open
check "a PR for issue #111 is not mistaken for #11" "0:created" "$RC:$(output pr_outcome)"

echo "== Claude review dispatch"
setup; run dispatch-review 12
check "dispatches once" "0:1" "$RC:$(dispatches)"
setup; script dispatch_script "ghost:HTTP 502: Bad Gateway"; run dispatch-review 12
check "accepted despite the error: not dispatched again" "0:1" "$RC:$(dispatches)"
setup; script dispatch_script "fail:HTTP 502: Bad Gateway"; run dispatch-review 12
check "transient failure: retried once, one run" "0:1" "$RC:$(dispatches)"
setup; mkdir -p "$MOCK/api"; echo '{"workflow_runs":[{"display_title":"Claude Code Review of PR #12","created_at":"2020-01-01T00:00:00Z"}]}' \
  > "$MOCK/api/repos__o__r__actions__workflows__claude-code-review.yml__runs.json"
script dispatch_script "fail:HTTP 502: Bad Gateway"; run dispatch-review 12
check "an old run of the same PR does not count as this dispatch" "0:1" "$RC:$(dispatches)"
setup; script dispatch_script "fail:HTTP 502" "fail:HTTP 502" "fail:HTTP 502" "fail:HTTP 502" "fail:HTTP 502"; run dispatch-review 12
check "bounded: gives up after the attempts, with an error" "1:0:4" "$RC:$(dispatches):$(grep -c '^dispatch failed' "$MOCK/calls.log")"
check "error names the manual fallback" yes "$(grep -q '::error title=Claude Code Review not requested::.*pr_number=12' <<<"$OUTPUT" && echo yes || echo no)"
setup; script dispatch_script "fail:HTTP 404: workflow not found"; run dispatch-review 12
check "permanent dispatch error: not retried" "1:1" "$RC:$(grep -c '^dispatch failed' "$MOCK/calls.log")"
setup; run dispatch-review "12; rm -rf /"
check "rejects a non-numeric PR" "1:0" "$RC:$(dispatches)"

echo "== $pass passed, $fail failed"
[ "$fail" -eq 0 ]
