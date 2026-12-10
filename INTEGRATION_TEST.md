# Integration Test

## Purpose of this Repository

Learnious is a project repository (see `README.md`). At this stage it contains
minimal content: a README and GitHub Actions configuration under `.github/`.

## Purpose of this File

This file was created to verify the automated development pipeline end to end:

1. An issue is opened that mentions `@claude`.
2. Claude Code runs via GitHub Actions and makes the requested change.
3. The change is committed to a separate branch.
4. A pull request is opened against `main` for human review (not merged automatically).
