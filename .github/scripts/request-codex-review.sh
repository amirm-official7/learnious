#!/usr/bin/env bash
# Ask Codex to review a pull request by commenting "@codex review" as the user
# behind CODEX_REVIEW_TOKEN. Codex ignores mentions from github-actions[bot], so
# this comment has to come from a user who has Codex connected.
#
# Env:
#   CODEX_REVIEW_TOKEN  the secret; used ONLY for the two calls marked [codex]
#   GH_TOKEN            the workflow's GITHUB_TOKEN, for reads and failure reports
#   REPO PR_NUMBER RUN_URL [CODEX_BOT]
#
# One request per PR commit: a request already made for the PR's current head,
# or a Codex review of that head, means nothing is posted. The request carries a
# marker that claude.yml ignores, so it never starts a Claude run (comments made
# with a personal token do trigger workflows, unlike GITHUB_TOKEN ones).
#
# Lookups read the whole API response into a variable before searching it.
# Never pipe gh into an early-exit reader (grep -q, head): with pipefail, gh's
# SIGPIPE turns a match into "not found", and a duplicate would be posted.
#
# Exit status: 0 when a request was posted or not needed, 1 when the token is
# missing, invalid or lacks permission (reported as an error annotation, in the
# job summary and once per PR as a comment).
set -euo pipefail
set +x  # never trace: the token must not reach the log

REQUEST_MARKER="<!-- claude-pipeline:codex-request"
ERROR_MARKER="<!-- claude-pipeline:codex-token-error"
CODEX_BOT=${CODEX_BOT:-chatgpt-codex-connector[bot]}
[[ "${PR_NUMBER:-}" =~ ^[0-9]+$ ]] || { echo "::error::Invalid PR number for the Codex review request"; exit 1; }

report() {  # kind message
  local kind=$1 msg=$2
  echo "::error title=Codex review not requested::$msg"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && printf '### Codex review not requested\n\n%s\n' "$msg" >> "$GITHUB_STEP_SUMMARY"
  # One comment per PR and kind, posted with GITHUB_TOKEN (never the secret).
  # If the comments cannot be read, do not comment (it might be a repeat).
  local bodies
  if bodies=$(gh api --paginate "repos/$REPO/issues/$PR_NUMBER/comments?per_page=100" \
       --jq ".[] | select(.user.login == \"github-actions[bot]\") | .body" 2>/dev/null) \
     && ! grep -qF -- "$ERROR_MARKER kind=$kind -->" <<<"$bodies"; then
    printf '%s kind=%s -->\n**Codex review not requested:** %s\n\nClaude Code Review and the rest of the pipeline continue. [Run](%s)\n' \
      "$ERROR_MARKER" "$kind" "$msg" "${RUN_URL:-}" > "${RUNNER_TEMP:-/tmp}/codex-error.md"
    gh pr comment "$PR_NUMBER" -R "$REPO" --body-file "${RUNNER_TEMP:-/tmp}/codex-error.md" >/dev/null || true
  fi
  exit 1
}

head=$(gh pr view "$PR_NUMBER" -R "$REPO" --json headRefOid,state --jq 'select(.state == "OPEN") | .headRefOid')
[ -n "$head" ] || { echo "PR #$PR_NUMBER is not open; no Codex review requested."; exit 0; }

# Already requested for this commit by someone with write access (or the token's
# user), or Codex has already reviewed it: do not ask twice. A failed lookup
# stops the script (set -e) rather than risk a duplicate.
trusted=$(gh api --paginate "repos/$REPO/issues/$PR_NUMBER/comments?per_page=100" \
  --jq ".[] | select(.author_association == \"OWNER\" or .author_association == \"MEMBER\" or .author_association == \"COLLABORATOR\") | .body")
if grep -qF -- "$REQUEST_MARKER sha=$head -->" <<<"$trusted"; then
  echo "Codex review already requested for ${head:0:7}."; exit 0
fi
reviewed=$(gh api --paginate "repos/$REPO/pulls/$PR_NUMBER/reviews?per_page=100" \
  --jq ".[] | select(.user.login == \"$CODEX_BOT\" and .commit_id == \"$head\") | .id")
if [ -n "$reviewed" ]; then
  echo "Codex already reviewed ${head:0:7}."; exit 0
fi

if [ -z "${CODEX_REVIEW_TOKEN:-}" ]; then
  report missing "the \`CODEX_REVIEW_TOKEN\` secret is not set (or not available to this workflow). Add it under *Settings → Secrets and variables → Actions*; see \`.github/AUTOMATION.md\`."
fi

# [codex] Check the token before using it, without printing anything from it.
if ! login=$(GH_TOKEN="$CODEX_REVIEW_TOKEN" gh api user --jq .login 2>/dev/null) || [ -z "$login" ]; then
  report invalid "\`CODEX_REVIEW_TOKEN\` was rejected by GitHub (invalid, expired or revoked). Create a new token as described in \`.github/AUTOMATION.md\` and update the secret."
fi

printf '@codex review\n\n%s sha=%s -->\n' "$REQUEST_MARKER" "$head" > "${RUNNER_TEMP:-/tmp}/codex-request.md"
# [codex] Post the request as the token's user.
if ! GH_TOKEN="$CODEX_REVIEW_TOKEN" gh pr comment "$PR_NUMBER" -R "$REPO" --body-file "${RUNNER_TEMP:-/tmp}/codex-request.md" >/dev/null 2>&1; then
  report permission "\`CODEX_REVIEW_TOKEN\` (user \`$login\`) cannot comment on PR #$PR_NUMBER. Give it access to this repository with *Pull requests: Read and write*."
fi
echo "Requested a Codex review of ${head:0:7} as $login."
