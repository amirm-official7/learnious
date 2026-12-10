#!/usr/bin/env bash
# Decide whether another automatic correction round can make progress.
# Replaces a fixed round limit: rounds continue for as long as reviewers report
# actionable findings and the corrections make progress, however many there are.
#
#   correction-progress.sh state PR          content fingerprint of the PR's files
#   correction-progress.sh collect PR HEAD   gather the history as assess input (JSON)
#   correction-progress.sh assess            decide, from that JSON on stdin
#
# History is the rounds since the last stop (a person resumes by removing
# claude:needs-human, which starts a fresh history). Each round marker records the
# reviewed commit and the content fingerprint ("state") of the PR's files then.
# The findings of a round are the reviewers' inline comments made on that commit.
#
# assess stops (and the gate labels the PR claude:needs-human) when:
#   unchanged    the last correction did not change the PR's files, yet the
#                reviewers still report findings
#   oscillation  the PR's files are back to the exact state of an earlier round
#   repeated     every current finding was already handed to Claude REPEAT_LIMIT
#                times and keeps coming back
#   no_progress  STALL_LIMIT rounds in a row resolved none of the findings
# Findings are matched across rounds by file and wording (word-set similarity),
# not by line, since lines move. Duplicate dispatches are stopped earlier, in the
# gate (handled markers per commit).
set -euo pipefail

REPEAT_LIMIT=${REPEAT_LIMIT:-2}
STALL_LIMIT=${STALL_LIMIT:-2}
FINDING_MARKER=${FINDING_MARKER:-<!-- claude-code-review-finding -->}
CODEX_BOT=${CODEX_BOT:-chatgpt-codex-connector[bot]}

# Hash of every PR file's path, blob and status: equal states mean identical PR content.
cmd_state() {
  local files
  files=$(gh api --paginate "repos/$REPO/pulls/$1/files?per_page=100" --jq '.[] | "\(.filename) \(.sha) \(.status)"')
  printf '%s\n' "$files" | LC_ALL=C sort | git hash-object --stdin | cut -c1-12
}

cmd_collect() {  # PR HEAD -> {head_sha, state, current, rounds}
  local pr=$1 head=$2 bodies state tmp
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
  bodies=$(gh api --paginate "repos/$REPO/issues/$pr/comments?per_page=100" \
    --jq '.[] | select(.user.login == "github-actions[bot]") | .body')
  { grep -oE '<!-- claude-autofix-(round|handled|stopped) [^>]*-->' <<<"$bodies" || true; } \
    | jq -cR '{kind: capture("claude-autofix-(?<k>[a-z]+)").k} + ([scan("([a-z_]+)=([^ ]+)")] | map({(.[0]): .[1]}) | add // {})' \
    > "$tmp/markers"
  # Reviewer findings on any commit, keyed by the commit they were made on.
  gh api --paginate "repos/$REPO/pulls/$pr/comments?per_page=100" \
    --jq ".[] | select(.in_reply_to_id == null and ((.user.login == \"github-actions[bot]\" and (.body | contains(\"$FINDING_MARKER\"))) or .user.login == \"$CODEX_BOT\")) | {id: (.id | tostring), sha: (.original_commit_id // .commit_id), path: (.path // \"\"), user: .user.login, body}" \
    > "$tmp/comments"
  state=$(cmd_state "$pr")
  # Files, not arguments: a long review history exceeds the per-argument limit.
  jq -n --arg head "$head" --arg state "$state" --slurpfile m "$tmp/markers" --slurpfile c "$tmp/comments" '
    ($m | (map(.kind) | rindex("stopped")) as $s | if $s == null then . else .[$s + 1:] end) as $since
    | {head_sha: $head, state: $state,
       current: [$c[] | select(.sha == $head)],
       rounds: [$since[] | select(.kind == "round") | . as $r
                | {n: (.n // "?"), sha: .sha, state: (.state // ""),
                   handled: any($since[]; .kind == "handled" and .n == $r.n and .sha == $r.sha),
                   # The findings this round was handed (late ones excluded); rounds
                   # recorded before IDs fall back to every finding on their commit.
                   findings: (if ($r.ids // "") != "" then ($r.ids | split(",")) as $ids | [$c[] | select(.id as $i | any($ids[]; . == $i))]
                              else [$c[] | select(.sha == $r.sha)] end)}]}'
}

cmd_assess() {
  jq --argjson repeat "$REPEAT_LIMIT" --argjson stall "$STALL_LIMIT" '
    def toks: ascii_downcase
      | gsub("<!--.*?-->"; " ") | gsub("<[^>]+>"; " ") | gsub("https?://[^ )]+"; " ")
      | gsub("useful\\? react with[^\n]*"; " ")
      | [scan("[a-z_][a-z0-9_]{2,}")]
      | map(select(IN("the","and","for","this","that","with","are","was","not","but","can","should",
                      "would","will","from","into","when","then","than","its","has","have","been","which",
                      "line","file","code","use","used","using","also","only","there","their","because",
                      "badge","sub","img","shields","style","flat","yellow","orange","red") | not))
      | unique;
    def prep: map(. + {t: (.body | toks)});
    def same($a; $b):
      # Same file, and half of all their words or 60% of the shorter one'"'"'s words in
      # common: rewordings of one finding match, different findings rarely do.
      # (if/else, not "and ... as $x": jq versions disagree on that precedence.)
      if $a.path != $b.path or ($a.t | length) == 0 or ($b.t | length) == 0 then false
      else
        ([$a.t[] | select(IN($b.t[]))] | length) as $i
        | ([($a.t | length), ($b.t | length)] | min) as $small
        | (($i / (($a.t + $b.t) | unique | length)) >= 0.5) or ($small >= 4 and ($i / $small) >= 0.6)
      end;
    def unmatched($xs; $ys): [$xs[] | . as $x | select(any($ys[]; same($x; .)) | not)];

    .head_sha as $head | .state as $state
    | (.current | prep) as $cur
    | [.rounds[] | .findings |= prep] as $rounds
    # Rounds Claude finished on an earlier commit (a failed round can be retried).
    | [$rounds[] | select(.handled and .sha != $head)] as $prior
    | ($prior | last) as $last
    | ([$prior[] | .findings] + [$cur]) as $seq
    | [range(1; $seq | length) | unmatched($seq[. - 1]; $seq[.]) | length] as $resolved_by_round
    | ($resolved_by_round | reverse | (map(. == 0) | index(false)) // length) as $stall_run
    | [$cur[] | . as $f | {path, title: (.body | gsub("<!--.*?-->|<[^>]+>|\\*\\*"; "") | gsub("^\\s+"; "") | split("\n")[0][:100]),
                          attempts: ([$prior[] | select(any(.findings[]; same($f; .)))] | length)}] as $tally
    | ($prior[:-1] | map(select(.state != "" and .state == $state)) | first) as $earlier
    | {current: ($cur | length),
       fresh: (unmatched($cur; [$prior[].findings[]]) | length),
       resolved: (if $last then unmatched($last.findings; $cur) | length else null end),
       repeated: [$tally[] | select(.attempts > 0)],
       stall_run: $stall_run}
    | . + (
        if .current == 0 then {decision: "stop", reason: "none", message: "No findings."}
        elif $last and $last.state != "" and $last.state == $state then
          {decision: "stop", reason: "unchanged",
           message: "The last correction (round \($last.n)) did not change the PR'"'"'s files, yet \(.current) finding(s) are still reported."}
        elif $earlier then
          {decision: "stop", reason: "oscillation",
           message: "The PR'"'"'s files are back to the exact state reviewed in round \($earlier.n): the corrections are going back and forth."}
        elif ([$tally[] | select(.attempts >= $repeat)] | length) == .current then
          {decision: "stop", reason: "repeated",
           message: "All \(.current) remaining finding(s) were already handed to Claude at least \($repeat) times and keep coming back."}
        elif $stall_run >= $stall then
          {decision: "stop", reason: "no_progress",
           message: "The last \($stall_run) correction rounds resolved none of the reported findings."}
        else {decision: "proceed", reason: "progress",
              message: "\(.current) finding(s): \(.fresh) new\(if .resolved != null then ", \(.resolved) resolved since the last round" else "" end)."}
        end)'
}

case "${1:-}" in
  state) cmd_state "${2:?PR}" ;;
  collect) cmd_collect "${2:?PR}" "${3:?HEAD}" ;;
  assess) cmd_assess ;;
  *) echo "usage: $0 state PR | collect PR HEAD | assess < input.json" >&2; exit 2 ;;
esac
