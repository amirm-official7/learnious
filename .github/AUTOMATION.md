# Claude automation pipeline

```
@claude on an issue (person with write access)
  └─ claude.yml: Claude implements on claude/issue-N-<timestamp>
       ├─ question needed? → asks on the issue, labels it claude:awaiting-clarification, stops
       └─ branch has commits and no open PR for the issue? → opens ONE PR (label claude:auto)
            ├─ claude-code-review.yml (dispatched) → inline findings → claude-autofix.yml
            └─ "@codex review" comment → Codex review → claude-autofix.yml
                 └─ claude-autofix.yml: Claude fixes findings, pushes, requests new reviews
                      (at most 3 rounds per PR, then labels claude:needs-human)
```

Nothing in the pipeline merges or deploys. A person reviews and merges every PR.

## Workflows

| File | Role |
| --- | --- |
| `workflows/claude.yml` | Entry point: `@claude` mentions and answers to Claude's questions. Opens the PR. |
| `workflows/claude-code-review.yml` | Claude Code Review on human PRs and on dispatch for pipeline PRs; hands findings on `claude/*` PRs to autofix. |
| `workflows/claude-autofix.yml` | Gate (limits, duplicates, findings) and the correction run. Relays Codex reviews. |

All Claude runs use the existing `CLAUDE_CODE_OAUTH_TOKEN` secret (your Claude subscription).

## Safeguards

- **Who can trigger:** only users whose association is OWNER, MEMBER or COLLABORATOR, and never a bot.
  The action also checks write access. Review and autofix runs allow one bot, `github-actions[bot]`,
  which is how this repository's own workflows dispatch them.
- **No loops:** the PR is opened and commented on with `GITHUB_TOKEN`, whose events do not start workflows.
  Claude's pushes do not trigger reviews (bot sender). Each next step is dispatched explicitly, and the
  autofix gate allows at most 3 review-driven rounds per PR, counted from markers that only
  `github-actions[bot]` can write.
- **No duplicates:** one PR per issue (checked before opening; later `@claude` requests on the issue go to
  the open PR). Findings already handed to Claude for a commit are not handed over again. One correction
  runs at a time per PR.
- **No merge or deploy:** no workflow merges, and Claude cannot run `gh pr merge`, `gh release`,
  `gh workflow` or force-push.
- **Clarification:** Claude asks on the issue (or the PR if it has no issue) and waits. Reply in a comment
  there; no `@claude` needed. Before a PR exists, the reply starts a resume run on the issue; once a PR
  exists, it goes to that PR. The waiting label is removed only after Claude has handled the reply, so a
  failed run keeps waiting. If a reply seems to be ignored, comment again: a queued run can be replaced
  by a newer one.
- **Queued requests:** if a second request on an issue waits while the first run opens a PR, it is handed
  to that PR once it gets its turn, instead of being implemented again on a new branch.

## One-time setup (outside this PR)

1. **Settings → Actions → General → Workflow permissions:** enable
   *Allow GitHub Actions to create and approve pull requests* (needed to open the PR with `GITHUB_TOKEN`).
2. **Codex:** install the Codex GitHub integration for this repository and turn on **automatic code reviews**
   in Codex settings. The pipeline also comments `@codex review`; Codex may ignore mentions from bots, in
   which case only the automatic review on PR creation runs.
3. **Recommended:** protect `main` with a required human review.
4. If the Codex bot login differs, set the repository variable `CODEX_BOT_LOGIN`
   (default `chatgpt-codex-connector[bot]`).

## Limitations

- Findings are counted from inline review comments on the PR's current commit: Claude Code Review's
  (posted by `github-actions[bot]` with a `claude-code-review-finding` marker) and Codex's. Claude reviews
  read-only and returns findings as structured output; the workflow posts them, because the action's own
  inline-comment tool is not available in dispatched runs. A finding GitHub will not attach to a file is
  listed in the summary comment only and does not start a correction round.
- Workflow changes only take effect after they are merged to `main`.
