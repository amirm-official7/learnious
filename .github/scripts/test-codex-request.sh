#!/usr/bin/env bash
# Tests for request-codex-review.sh (CODEX_REVIEW_TOKEN), offline with testlib/gh.
#   bash .github/scripts/test-codex-request.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/request-codex-review.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1: expected [$2] got [$3]"; fi; }

SECRET="ghp_TestCodexTokenDoNotPrint123"   # stand-in for the real secret
setup() {  # fresh mock for PR 9 at head ccc
  export MOCK; MOCK=$(mktemp -d "$TMP/m.XXXX"); mkdir -p "$MOCK/api"; : > "$MOCK/calls.log"
  export PATH="$HERE/testlib:$PATH" REPO=o/r PR_NUMBER=9 GH_TOKEN=workflow-token RUN_URL=https://example/run \
    MOCK_CODEX_TOKEN="$SECRET" CODEX_REVIEW_TOKEN="$SECRET" MOCK_CODEX_CANNOT_COMMENT=0 RUNNER_TEMP="$MOCK" \
    GITHUB_STEP_SUMMARY="$MOCK/summary.md"
  printf '{"headRefOid":"ccc","state":"OPEN"}' > "$MOCK/pr_9.json"
  : > "$MOCK/summary.md"
}
run() { RC=0; OUTPUT=$("$SCRIPT" 2>&1) || RC=$?; }
comments() { jq -r "${1:-.[] | \"\(.user.login): \(.body)\"}" "$MOCK/api/repos__o__r__issues__9__comments.json" 2>/dev/null || true; }
codex_requests() { local n; n=$(comments '[.[] | select(.body | startswith("@codex review"))] | length'); echo "${n:-0}"; }

echo "== valid token"
setup; run
check "posts a request" 0:1 "$RC:$(codex_requests)"
check "posted as the token's user, not github-actions" jj "$(comments '.[0].user.login')"
check "request carries the commit marker" yes "$(comments '.[0].body' | grep -qF '<!-- claude-pipeline:codex-request sha=ccc -->' && echo yes || echo no)"
check "workflow token used for everything else" yes "$(grep -q '^comment 9 by jj$' "$MOCK/calls.log" && echo yes || echo no)"

echo "== no duplicate reviews"
run
check "same commit: not requested again" 0:1 "$RC:$(codex_requests)"
printf '{"headRefOid":"ddd","state":"OPEN"}' > "$MOCK/pr_9.json"; run
check "new commit: requested once more" 2 "$(codex_requests)"

setup; printf '[{"user":{"login":"chatgpt-codex-connector[bot]"},"commit_id":"ccc","id":1}]' > "$MOCK/api/repos__o__r__pulls__9__reviews.json"; run
check "Codex already reviewed this commit: no request" 0:0 "$RC:$(codex_requests)"

setup; printf '[{"user":{"login":"mallory"},"author_association":"NONE","body":"<!-- claude-pipeline:codex-request sha=ccc -->"}]' > "$MOCK/api/repos__o__r__issues__9__comments.json"; run
check "a marker from someone without write access does not suppress it" 1 "$(codex_requests)"

setup; printf '{"headRefOid":"ccc","state":"CLOSED"}' > "$MOCK/pr_9.json"; run
check "closed PR: nothing posted, not an error" 0:0 "$RC:$(codex_requests)"

echo "== large comment streams (SIGPIPE regression, Codex on 9dfb6e5)"
# Enough trusted comment text after the marker to overflow the pipe buffer, so a
# reader that quits at the first match would leave gh writing into a closed pipe.
bulk() {  # login association count -> JSON array of long comments
  jq -n --arg u "$1" --arg a "$2" --argjson n "$3" \
    '[range($n) | {user: {login: $u}, author_association: $a, body: ("filler " * 400)}]'
}
setup
jq -n '[{user: {login: "jj"}, author_association: "OWNER", body: "@codex review\n\n<!-- claude-pipeline:codex-request sha=ccc -->"}]' > "$MOCK/m.json"
bulk jj OWNER 300 > "$MOCK/b.json"   # ~840 KB after the marker
jq -s add "$MOCK/m.json" "$MOCK/b.json" > "$MOCK/api/repos__o__r__issues__9__comments.json"
run
check "marker followed by a large stream: no duplicate request" 0:1 "$RC:$(codex_requests)"

setup
jq -n '[range(20000) | {user: {login: "chatgpt-codex-connector[bot]"}, commit_id: "ccc", id: .}]' > "$MOCK/api/repos__o__r__pulls__9__reviews.json"
run
check "many Codex reviews of the head: no request" 0:0 "$RC:$(codex_requests)"

setup; export CODEX_REVIEW_TOKEN=""; run
jq --slurpfile b <(bulk github-actions[bot] NONE 300) '. + $b[0]' "$MOCK/api/repos__o__r__issues__9__comments.json" > "$MOCK/t.json" \
  && mv "$MOCK/t.json" "$MOCK/api/repos__o__r__issues__9__comments.json"
run
check "error marker followed by a large stream: error comment not repeated" 1 \
  "$(comments '[.[] | select(.body | contains("codex-token-error kind=missing"))] | length')"

setup; export MOCK_GH_FAIL='issues/9/comments'; run
check "comments unreadable: no request (fails instead of risking a duplicate)" "1:0" "$((RC != 0)):$(codex_requests)"
unset MOCK_GH_FAIL

echo "== missing token"
setup; export CODEX_REVIEW_TOKEN=""; run
check "missing: fails the step" 1 "$RC"
check "missing: error annotation" yes "$(grep -q '::error title=Codex review not requested::the `CODEX_REVIEW_TOKEN` secret is not set' <<<"$OUTPUT" && echo yes || echo no)"
check "missing: job summary" yes "$(grep -q 'not set' "$MOCK/summary.md" && echo yes || echo no)"
check "missing: one PR comment by github-actions" "github-actions[bot]" "$(comments '[.[] | select(.body | contains("codex-token-error kind=missing"))][0].user.login')"
check "missing: no request posted" 0 "$(codex_requests)"
run
check "missing again: the PR comment is not repeated" 1 "$(comments '[.[] | select(.body | contains("codex-token-error kind=missing"))] | length')"

echo "== invalid token"
setup; export CODEX_REVIEW_TOKEN="ghp_revoked"; run
check "invalid: fails the step" 1 "$RC"
check "invalid: reported as rejected" yes "$(grep -q 'was rejected by GitHub' <<<"$OUTPUT" && echo yes || echo no)"
check "invalid: no request posted" 0 "$(codex_requests)"

echo "== token without permission"
setup; export MOCK_CODEX_CANNOT_COMMENT=1; run
check "no permission: fails the step" 1 "$RC"
check "no permission: names the needed access" yes "$(grep -q 'Pull requests: Read and write' <<<"$OUTPUT" && echo yes || echo no)"

echo "== the secret never leaks"
leaks=0
for scenario in valid missing invalid permission; do
  setup
  case "$scenario" in invalid) export MOCK_CODEX_TOKEN=other ;; permission) export MOCK_CODEX_CANNOT_COMMENT=1 ;; missing) export CODEX_REVIEW_TOKEN="" ;; esac
  run
  printf '%s' "$OUTPUT" > "$MOCK/output.txt"   # stdout and stderr of the step
  if grep -rqF "$SECRET" "$MOCK/output.txt" "$MOCK/summary.md" "$MOCK/calls.log" "$MOCK/api"; then
    leaks=$((leaks + 1)); echo "  leak in scenario: $scenario"
  fi
done
check "secret absent from output, summary, comments and calls" 0 "$leaks"
check "script never enables tracing" no "$(grep -qE '^\s*set -[a-z]*x' "$SCRIPT" && echo yes || echo no)"

echo "== $pass passed, $fail failed"
[ "$fail" -eq 0 ]
