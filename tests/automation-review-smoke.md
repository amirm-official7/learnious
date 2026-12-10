# Automation Review Smoke Test

> Disposable, documentation-only file used to exercise the automated development pipeline. Safe to delete.

## The review loop

1. An issue containing an `@claude` request is opened.
2. Claude implements the request on a branch and pushes it.
3. The pipeline opens a pull request for that branch.
4. Automated reviewers (Claude and Codex) review the PR.
5. If findings are reported, the correction step pushes fixes to the same branch.
6. The loop repeats until reviews pass. A human decides whether to merge.

## Expected stages

- [ ] Issue created with an `@claude` request
- [ ] Branch created and the change committed
- [ ] Pipeline opens the pull request
- [ ] Pipeline checks run on the PR
- [ ] Automated review runs and posts feedback
- [ ] Automated correction runs if feedback requires changes
- [ ] Final state reported on the issue
- [ ] PR is left unmerged (disposable test)
