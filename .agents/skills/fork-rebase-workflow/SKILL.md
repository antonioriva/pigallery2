---
name: fork-rebase-workflow
description: >-
  Manage, sync, rebase, and troubleshoot this rebase-friendly GitHub fork (and
  bootstrap the same pattern in other repositories) using the topology:
  upstream mirror -> fork/meta -> parallel fork/* topic branches -> rebuildable
  custom integration branch. Use this skill when adding or toggling fork
  features, syncing/rebasing against upstream, resolving sync conflicts,
  extracting a clean upstream PR, or cloning this workflow to a new repo.
---

# Rebase-Friendly Fork Workflow

Maintains a public-repo fork that can rebase cleanly onto upstream at any time using a `linux-next` / Git `seen` style topic-branch architecture.

## Topology

```text
<main|master> (1:1 fast-forward mirror of upstream/<main|master> — never commit here)
  └── fork/meta (.fork/ tooling + .agents/ rules & skills — zero-conflict base)
        ├── fork/<feature-1>
        ├── fork/<feature-2>
        └── ...
              └── custom (rebuilt from fork/meta + --no-ff merges of manifest branches)
```

- Every `fork/<feature>` branches from `fork/meta`, so repo-specific rules, skills, and scripts remain available on every branch.
- Rebasing uses `git rebase --onto fork/meta <merge-base> <branch>` via [.fork/sync.sh](../../../.fork/sync.sh) so only feature commits are replayed.
- `custom` is rebuilt deterministically from `fork/meta` by merging each active branch listed in [.fork/manifest.txt](../../../.fork/manifest.txt) with `--no-ff`, preserving branch hashes and letting `git rerere` auto-resolve recurring cross-feature conflicts.

## Day-to-Day Operations

| Goal | Command |
| :--- | :--- |
| Check fork topology and lag | `git fork-sync --status` |
| Sync & rebase locally (no push) | `git fork-sync` |
| Sync & push to `origin` (`--force-with-lease`) | `git fork-sync --push` |
| Propagate `fork/meta` changes without fetching | `git fork-sync --no-fetch` |
| Rebuild `custom` after editing a feature or manifest | `git fork-sync --rebuild-only` |
| Create a new topic branch from `fork/meta` | `git fork-sync --new <feature>` |
| Resume after resolving a rebase/merge conflict | `git fork-sync --continue` |
| Clear saved state after aborting a conflict | `git fork-sync --abort` |
| Build a clean upstream PR branch (strips `fork/meta`) | `git fork-sync --pr fork/<feature>` |

## Adding, Editing, or Disabling a Feature

1. **Create**: run `git fork-sync --new <name>` (branches from `fork/meta`).
2. **Develop**: make surgical, atomic commits prefixed with `fork(<scope>): ...`; never reformat untouched lines in upstream files.
3. **Activate**: switch to `fork/meta`, add `fork/<name>` to [.fork/manifest.txt](../../../.fork/manifest.txt) in desired merge order, commit, then run `git fork-sync --rebuild-only`.
4. **Disable temporarily**: comment out `fork/<name>` in `.fork/manifest.txt` on `fork/meta`, commit, and run `git fork-sync --rebuild-only`.
5. **Drop permanently**: remove the line from `.fork/manifest.txt`, delete the branch (`git branch -D fork/<name>`), and run `git fork-sync --rebuild-only`.

## Resolving Conflicts During Sync

`.fork/sync.sh` saves `OLD_META` and the current phase in `.git/fork-sync-state`.

1. Inspect conflicted files (`git status`). For generated files or lockfiles, prefer upstream's version and regenerate.
2. With `rerere.autoupdate=true`, verify auto-resolved hunks with `git diff --cached`.
3. Stage resolved files (`git add ...`) and finish Git's active step (`git rebase --continue` or `git merge --continue`).
4. Resume the pipeline: `git fork-sync --continue` (already-rebased/merged branches are automatically skipped).
5. To abandon the sync instead: run `git rebase --abort` (or `git merge --abort`) and then `git fork-sync --abort`.

## Reusing This Workflow in Another Repository

1. Copy `.fork/` and `.agents/` onto a new `fork/meta` branch created from the clean upstream mirror (`main` or `master`).
2. Update `UPSTREAM_BRANCH` in [.fork/config](../../../.fork/config) if the repo uses `main` instead of `master`.
3. Configure local Git settings:
   ```bash
   git config rerere.enabled true
   git config rerere.autoupdate true
   git config rebase.autoSquash true
   git config alias.fork-sync '!sh -c '\''export MSYS_NO_PATHCONV=1; if [ -f .fork/sync.sh ]; then exec bash .fork/sync.sh "$@"; else git show fork/meta:.fork/sync.sh | bash -s -- "$@"; fi'\'' --'
   ```
4. Ensure `.fork/sync.sh` has executable mode (`git update-index --chmod=+x .fork/sync.sh`), commit `fork/meta`, and verify with `git fork-sync --no-fetch && git fork-sync --status`.
5. Disable unwanted upstream GitHub Actions workflows in the GitHub UI (*Actions → workflow → `...` → Disable workflow*) instead of modifying `.github/workflows/*.yml`.
