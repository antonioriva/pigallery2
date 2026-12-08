---
description: Fork maintenance rules and rebase-friendly conventions for this PiGallery2 fork.
---

# Fork Maintenance Rules

This repository is a personal fork of `bpatrik/pigallery2` designed to rebase cleanly onto `upstream/master` at any time.

## Branch Topology

- `master`: Pure 1:1 fast-forward mirror of `upstream/master`. **Never commit directly to `master`.**
- `fork/meta`: Base branch for all fork customizations. Contains only fork-owned files (`.fork/`, `.agents/`) so it rebases onto `master` with zero conflicts.
- `fork/<feature>`: Independent topic branches created from `fork/meta`. One logical feature per branch, kept clean with atomic commits (use `git commit --fixup` + `autosquash` instead of fixup noise).
- `custom`: Rebuildable integration branch assembled by `.fork/sync.sh` (`git checkout -B custom fork/meta` + `git merge --no-ff` for every active branch in `.fork/manifest.txt`). **Never commit feature work directly to `custom`.**

## Minimizing Rebase Conflicts

1. **Before modifying core files**, check whether the goal can be achieved via PiGallery2 settings, custom CSS themes (`Gallery.Themes`), or an external extension (`docs/development/extensions.md`).
2. **Surgical diffs only**: Never reformat, reorder imports, or change whitespace/EOF newlines on untouched lines in upstream files. Disable auto-format-on-save on upstream files if your editor rewrites untouched lines.
3. **Isolate new code in new files**: Put custom logic/components/styles in new files and keep hooks inside upstream files as small as possible.
4. **Never edit upstream `.github/workflows/*.yml`**: Disable unwanted upstream workflows via the GitHub UI instead.
5. **Commit prefixes**: Prefix fork commits clearly (e.g., `fork(<scope>): ...`) so they stand out in `git log`.
6. **Generated files and lockfiles**: On conflict during rebase, accept upstream's version and regenerate rather than hand-merging.

## Sync & PR Workflow

- Always use `git fork-sync` (`.fork/sync.sh`) to update `master`, rebase `fork/meta` and active `fork/*` branches (`--onto`), and rebuild `custom`.
- When adding or removing a feature branch, update `.fork/manifest.txt` on `fork/meta`.
- Before opening a PR to upstream, strip `fork/meta` commits via `git fork-sync --pr fork/<feature>`.
