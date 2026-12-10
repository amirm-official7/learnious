# Claude automation pipeline

```
@claude on an issue (person with write access)
  └─ claude.yml: Claude implements on claude/issue-N-<timestamp>
       ├─ question needed? → asks on the issue, labels it claude:awaiting-clarification, stops
       └─ branch has commits and no open PR for the issue? → opens ONE PR (label claude:auto)
            ├─ claude-code-review.yml (dispatched) → inline findings → claude-autofix.yml
            └─ "@codex review" comment → Codex review → claude-autofix.yml
                 └─ claude-autofix.yml: Claude fixes findings, pushes, requests new reviews
                      (no fixed round limit: continues while the corrections make
                       progress; otherwise labels claude:needs-human)
```

Nothing in the pipeline merges or deploys. A person reviews and merges every PR.

## Workflows

| File | Role |
| --- | --- |
| `workflows/claude.yml` | Entry point: `@claude` mentions and answers to Claude's questions. Opens the PR. |
| `workflows/claude-code-review.yml` | Claude Code Review on human PRs and on dispatch for pipeline PRs; hands findings on `claude/*` PRs to autofix. |
| `workflows/claude-autofix.yml` | Gate (limits, duplicates, findings) and the correction run. Relays Codex reviews. |
| `workflows/claude-usage-resume.yml` | Every 15 minutes: resumes at most one task paused by a usage limit. |
| `workflows/pipeline-checks.yml` | On PRs touching `.github/`: static checks and offline tests. |
| `scripts/claude-usage.sh` | Usage-limit detection, checkpoint, pause/resume state, scheduler. |
| `scripts/request-codex-review.sh` | Posts `@codex review` with `CODEX_REVIEW_TOKEN`. It is the only code that sees that token. |
| `scripts/open-pipeline-pr.sh` | Opens the issue's PR and starts its Claude review, recovering from ambiguous GitHub errors. |
| `scripts/correction-progress.sh` | Decides whether another correction round can make progress (replaces the round limit). |
| `scripts/validate-pipeline.sh` | Validation (syntax, references, policy) plus `test-claude-usage.sh`. |

All Claude runs use the existing `CLAUDE_CODE_OAUTH_TOKEN` secret (your Claude subscription).

## Safeguards

- **Who can trigger:** only users whose association is OWNER, MEMBER or COLLABORATOR, and never a bot.
  The action also checks write access. Review and autofix runs allow one bot, `github-actions[bot]`,
  which is how this repository's own workflows dispatch them.
- **No loops:** the PR is opened and commented on with `GITHUB_TOKEN`, whose events do not start workflows.
  Claude's pushes do not trigger reviews (bot sender). Each next step is dispatched explicitly. The
  autofix gate has no fixed round limit. It stops the cycle when the corrections stop making progress
  (see *Correction rounds*), judged from markers that only `github-actions[bot]` can write.
- **No duplicates:** one PR per issue (checked before opening; later `@claude` requests on the issue go to
  the open PR). One correction runs at a time per PR. Each round posts a marker when it starts and a
  *handled* marker when Claude finishes it. Findings already handled for a commit are not handed over
  again. A round that failed is retried by the next review dispatch, and a failed round is not counted
  as an attempt.
- **Follow-ups keep the request:** a follow-up records the exact comment that asked for it (issue
  comment, inline review comment or review). Claude gets its text, file and line, also after a
  usage-limit pause. Only comments from people with write access are used.
- **No merge or deploy:** no workflow merges, and Claude cannot run `gh pr merge`, `gh release`,
  `gh workflow` or force-push.
- **One writer per PR:** a human `@claude` run on a PR and automatic corrections share one per-PR lock
  (`claude-<number>`). They queue behind each other instead of pushing to the branch at the same time.
- **Clarification:** Claude asks on the issue (or the PR if it has no issue) and waits. Reply in a comment
  there; no `@claude` needed. The exception is a person's own PR (a branch that does not start with
  `claude/`). There the question asks for a reply that mentions `@claude`, because only a mention
  continues work on such a branch. Before a PR exists, the reply starts a resume run on the issue; once a PR
  exists, it goes to that PR. The waiting label is removed only after Claude has handled the reply, so a
  failed run keeps waiting. This holds on the issue path and the PR path. If a reply seems to be
  ignored, comment again: a queued run can be replaced by a newer one.
- **Queued requests:** if a second request on an issue waits while the first run opens a PR, it is handed
  to that PR once it gets its turn, instead of being implemented again on a new branch.

## Opening the pull request

GitHub can create a PR and still answer with an error. In run 48600637243, PR #12 was created at
17:05:36, then `gh pr create` failed at 17:05:42 with "GraphQL: Something went wrong". The old step
stopped there: neither reviewer was requested and the issue got a misleading comment. Now
`open-pipeline-pr.sh` handles it.

- **Before creating:** an open PR for the issue means nothing is created (unchanged).
- **After any error:** it looks for an open PR from the branch into the default branch, re-checking
  after `PR_SETTLE` (2, 5, 10 s) for API lag. If the PR is there, the run continues with it
  (`pr_outcome=recovered`). It adds the `claude:auto` label if the error cut that off, shows a
  warning, and requests both reviewers.
- **Transient errors** ("Something went wrong", HTTP 5xx, timeouts, secondary rate limits) are retried
  up to `PR_CREATE_ATTEMPTS` (4) times, waiting `PR_CREATE_BACKOFF` (10, 30, 60 s) between attempts.
  Other errors are not retried. *Not permitted* points to the Actions setting. *No commits* is not an
  error. Anything else is reported as it is.
- **No duplicate PRs:** retrying is safe because GitHub refuses a second open PR for the same head and
  base. "A pull request already exists" counts as confirmation: the script looks longer, and if it
  still cannot see the PR it reports that and creates nothing.
- **No duplicate reviews:** reviews are requested only for a PR this run created or recovered, never
  for one that already existed. Codex is requested by the next step (once per commit, see below), and
  is set up before the Claude review is started, so a failed Claude dispatch does not lose it. A
  Claude review dispatch that errors is checked against the runs list before any retry. Dispatched
  runs are named `Claude Code Review of PR #N`, so one GitHub accepted is never sent twice, and
  `claude-code-review.yml` cancels an older run for the same PR anyway.
- **Only when no PR exists** does the step fail, with one accurate comment on the issue.
## Correction rounds

There is **no fixed round limit**. A PR gets as many correction rounds as it needs, while reviewers
report actionable findings and the corrections make progress. A high round count alone never stops it.
Before each round, the gate (`correction-progress.sh`) looks at the rounds since the last stop. Each
round marker records the reviewed commit and a fingerprint of the PR's files (`state=`). The findings
of a round are the reviewer comments made on that commit. Findings are matched across rounds by file
and wording (word-set similarity: half of all words, or 60% of the shorter finding's words), not by
line, so a reworded finding still counts as the same one.

| Stops when | Reason |
|---|---|
| The last correction did not change the PR's files, but findings remain | `unchanged` |
| The PR's files are back to the exact state of an earlier round | `oscillation` |
| Every current finding was already handed to Claude twice (`REPEAT_LIMIT`) and keeps coming back | `repeated` |
| Two rounds in a row (`STALL_LIMIT`) resolved none of the findings | `no_progress` |
| A finished round made no commit at all (checked right after the round) | `no_change` |

- **A stop** labels the PR `claude:needs-human` and posts the reason with a
  `<!-- claude-autofix-stopped … -->` marker, listing the findings that came back.
- **To continue:** fix it by hand, mention `@claude` with instructions, or remove the label. History
  starts again after the stop marker, so the automatic corrections get a fresh start. Round numbers
  keep counting.
- **Changing approach:** a finding that came back once gets one more try. Claude is told which
  findings came back and asked to find the root cause, take a different approach, or explain why the
  finding is not actionable.
- **Unchanged:**
  - Duplicate dispatches are stopped by the handled markers.
  - A failed round is retried and not counted as an attempt.
  - Usage-limit retries finish their round without a new progress check.
  - Clarifications and follow-ups always run.

## Codex review requests

Codex reviews a new PR automatically. After Claude pushes new work (a correction, a follow-up or saved
progress), the pipeline asks for a new review by commenting `@codex review`.

- **Where the token is used.** The steps that decide a review is needed (`claude.yml` *Ask for
  clarification, or open the pull request*, `claude-autofix.yml` *Report…*) only output the PR number
  (`codex_pr`). A dedicated **Request Codex review** step then receives `CODEX_REVIEW_TOKEN` and runs
  `request-codex-review.sh`, loaded from the workflow's own commit (never from a PR branch). It runs
  after Claude has finished. The token is never in Claude's environment, in job or workflow `env`, or
  in the log: the script never traces or prints it, and GitHub masks it. Everything else, including
  reads and failure reports, uses `GITHUB_TOKEN`. `test-workflow-steps.sh` enforces this confinement.
- **No duplicates.** One request per PR commit. Nothing is posted if a request for the current head
  already exists (from someone with write access, or the token's user), or if Codex has already
  reviewed that commit. Lookups read the whole API response before searching it. A reader that stops
  early (`grep -q`, `head`) would make `gh` fail with SIGPIPE under `pipefail` and turn a match into a
  miss. A failed lookup stops the step instead of posting. `test-workflow-steps.sh` bans that pattern
  in all pipeline code.
- **No loops.** Unlike `GITHUB_TOKEN` comments, a comment made with a personal token starts workflows.
  Each request carries `<!-- claude-pipeline:codex-request sha=… -->`, and `claude.yml` ignores
  comments with that marker, so a request can never start a Claude run, even on an item waiting for
  clarification. Codex reviews still feed back only through the gated correction workflow, which
  stops when the corrections make no progress.
- **Missing or invalid token.** The request step reports it clearly, with an error annotation, a
  job-summary entry and one PR comment per problem (missing, rejected, or without permission). It
  then stops without failing the pipeline (`continue-on-error`): Claude Code Review, corrections,
  clarification and usage-limit recovery carry on.

## Usage-limit recovery

When a Claude run stops because the subscription's allowance is used up, the task is paused and
resumed automatically after the allowance resets. Nothing waits on a runner in between.

**Detection.** After every Claude run, `claude-usage.sh classify` reads the action's execution file
(the Agent SDK's messages) and puts the run in one category:

| Category | Signals | What happens |
| --- | --- | --- |
| `usage_limit` | `rate_limit_event` with status `rejected` (`five_hour`, `seven_day`, `seven_day_opus`, `seven_day_sonnet`, other per-model limits), assistant error `rate_limit`, or the SDK's limit text ("You've hit your…") | Pause and resume. The job stays green. |
| `auth` | `authentication_failed`, `oauth_org_not_allowed`, `account_on_hold`, `verification_required` | Comment, failed job, no retry |
| `billing` | `billing_error`, out-of-credits messages | Comment, failed job, no retry |
| `infrastructure` | `overloaded`, `server_error`, no output at all | Comment, failed job, no retry |
| `error` | Any other failed run (for example `error_max_turns`) | Comment, failed job, no retry |
| `skipped` | The action exited cleanly without running Claude, for example on a PR that changes the workflow file (it must match `main`), or a fork | A notice only. Not a failure. |

A run that finished successfully counts as a success, even if it saw limit events along the way
(for example a 429 that was retried).

**When to resume.** The task resumes after the latest reset time reported for every limit that was
rejected, plus 2 minutes. So if both the five-hour and the weekly Opus limits were hit, it waits for
the later one. If no reset time was reported, or it is already past, it retries after 30 min, 1 h,
2 h, 4 h, then every 6 h. The scheduler checks every 15 minutes, so a task resumes up to about
15 minutes after its time (longer if GitHub delays scheduled runs).

**What is preserved.**
- Commits Claude made, plus a `WIP: checkpoint before Claude usage-limit pause` commit of any
  uncommitted changes. They are pushed to the task's `claude/` branch with `GITHUB_TOKEN`, which does
  not trigger workflows. The checkpoint keeps its own output outside the repository (in `RUNNER_TEMP`), so
  the commit contains only Claude's work. A clean work tree produces no checkpoint commit.
- The branch, the workflow and inputs to re-run, and the correction round. These are stored in a
  pipeline comment on the issue or PR (`<!-- claude-usage-state:v1 … -->`).
- Review findings. They stay on the PR, and a resumed correction round reads them from the commit
  that was reviewed, even if a checkpoint commit sits on top.

**How it resumes.** The resumed run is told it was interrupted. It also gets the PR head from before
the interrupted run (`base_sha`). So if the work was saved by a checkpoint and the resumed run adds
nothing, new reviews are still requested for the saved work. Implementations check out the
existing branch and review `git log`/diff, then continue instead of starting over. A correction
round finishes the same round. An interrupted review runs again.

| Interrupted run | Resumed as |
| --- | --- |
| `@claude` implementation of an issue (or a clarification resume) | `claude.yml` dispatch on the same branch. If a PR exists by then, it goes to that PR. |
| `@claude` on a pipeline PR | `claude-autofix.yml`, `mode=followup` |
| Correction round | `claude-autofix.yml` with `retry_round`. It finishes the same round: no new round is started or counted. |
| Claude Code Review | `claude-code-review.yml` |
| `@claude` on a person's own (non-`claude/`) PR | Not resumable: the comment states when the allowance returns, so you can mention @claude again |

**Duplicates, concurrency and loops.**
- One scheduler at a time (concurrency group), and it dispatches at most one task per run. It
  dispatches nothing while another resumed task is still running, because they share one allowance.
- A task moves from `claude:paused-usage-limit` to `claude:resuming` when it is dispatched, so later
  runs of the scheduler cannot dispatch it again.
- While a PR is paused or resuming, new reviews and correction rounds for it are skipped.
- A task stops retrying after 8 resume attempts or 9 days, whichever comes first. If a resumed run
  never reports back within 3 hours, it is dispatched again at most twice. Either way the item gets
  `claude:needs-human`.
- Only the latest pause on an issue or PR is resumed.
- If a later run finishes the paused work, for example a person's `@claude`, the recovery is retired.
  The labels are cleared and the state is recorded as `retired`, so reviews are no longer skipped and
  the scheduler does not replay it. A run retires only a paused task it covers. An implementation
  retires an implementation. A PR follow-up and a correction retire each other. A review is retired
  only by another review. Failed runs retire nothing. A finished scheduler retry records its state as
  `ended`.

**Never paid, never a different model.** No workflow passes an API key, a `--model`, a
`--fallback-model` or a `fallbackModel` setting, and `validate-pipeline.sh` enforces this. The
pipeline never enables extra usage. If the account already has extra usage turned on and a run drew
on it (`isUsingOverage` in the SDK events), the pipeline posts a warning. It cannot turn extra usage
off: do that in the Claude account settings.

**Monitoring.**
- Each pause, resume and outcome is a comment on the issue or PR. It shows the task, the limits and
  their reset times, when the task resumes, the attempt number and the saved progress.
- Labels: `claude:paused-usage-limit`, `claude:resuming`, `claude:needs-human`.
- The issue **"Claude pipeline: usage-limit status"** (label `claude:status`) is created when the
  first task pauses. The scheduler keeps its table of paused tasks up to date.
- To resume a task immediately, run *Claude Usage-Limit Resume* manually with the issue or PR number.

**Validation.** `bash .github/scripts/validate-pipeline.sh` runs locally and as *Pipeline Checks* on
PRs. It checks YAML, the shell syntax of every step, step and job references, the inputs the
scheduler sends, values cut short by an unquoted ` #`, and the policy rules. It then runs:
- `test-claude-usage.sh`: detection, scheduling, checkpointing and `finish`/`tick` against a mocked
  GitHub.
- `test-workflow-steps.sh`: workflow shell steps extracted from the YAML and run against a
  fixture-backed `gh` (`testlib/gh`). It includes regression tests for each review finding and the
  `CODEX_REVIEW_TOKEN` confinement audit.
- `test-pr-create.sh`: PR creation with the run-48600637243 error, API lag, transient and
  permanent errors, existing PRs and review dispatch. It checks that only one PR and one review run
  ever exist.
- `test-correction-progress.sh`: the progress decision. It covers no count limit (26th round),
  reworded and Codex-formatted repeats, stalls, oscillation, unchanged files, failed rounds and
  matching precision. `test-workflow-steps.sh` runs the real gate and report steps for the same cases.
- `test-codex-request.sh`: the Codex request with a valid, missing, rejected or under-privileged
  token. It covers duplicates, and checks that the secret never appears in output, summaries or
  comments.

**Expected on this PR:** *Claude Code Review* shows the action skipping itself, because the PR
changes the workflow file. This is classified as `skipped` and does not fail the job.

## One-time setup (outside this PR)

1. **Settings → Actions → General → Workflow permissions:** enable
   *Allow GitHub Actions to create and approve pull requests* (needed to open the PR with `GITHUB_TOKEN`).
2. **Codex:** install the Codex GitHub integration for this repository and turn on **automatic code reviews**
   in Codex settings. They cover new PRs; the pipeline requests the later reviews (see *Codex review
   requests*).
3. **`CODEX_REVIEW_TOKEN`** (Actions secret): a fine-grained personal access token of a user who has
   Codex connected, limited to this repository, with **Pull requests: Read and write** (the read-only
   *Metadata* permission is added automatically). Codex ignores `@codex review` from
   `github-actions[bot]`, so requests are posted as this user.
4. **Recommended:** protect `main` with a required human review.
5. If the Codex bot login differs, set the repository variable `CODEX_BOT_LOGIN`
   (default `chatgpt-codex-connector[bot]`).

## Limitations

- Findings are counted from inline review comments on the PR's current commit: Claude Code Review's
  (posted by `github-actions[bot]` with a `claude-code-review-finding` marker) and Codex's. Claude reviews
  read-only and returns findings as structured output; the workflow posts them, because the action's own
  inline-comment tool is not available in dispatched runs. A finding GitHub will not attach to a file is
  listed in the summary comment only and does not start a correction round.
- Workflow changes only take effect after they are merged to `main`.
- Usage-limit detection relies on the Agent SDK's `rate_limit_event` messages and error codes, and on
  its limit text as a fallback. If a future SDK changes them, runs are classified as `error` (failed,
  not retried) rather than retried by mistake.
- GitHub disables scheduled workflows in public repositories after 60 days without activity.
  Re-enable *Claude Usage-Limit Resume* in the Actions tab if that happens.
