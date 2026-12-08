# Fork Maintenance Workflow

This fork uses a rebase-friendly topic-branch topology modeled after `linux-next` / Git's `seen`:

```text
master (1:1 fast-forward mirror of upstream/master — NEVER commit here)
  └── fork/meta (.fork/ tooling + .agents/rules/ — zero-conflict base)
        ├── fork/<feature-1>
        ├── fork/<feature-2>
        └── ...
              └── custom (rebuilt from fork/meta + --no-ff merges of manifest branches)
```

## One-time local Git setup

```bash
git config rerere.enabled true
git config rerere.autoupdate true
git config rebase.autoSquash true
git config alias.fork-sync '!sh -c '\''export MSYS_NO_PATHCONV=1; if [ -f .fork/sync.sh ]; then exec bash .fork/sync.sh "$@"; else git show fork/meta:.fork/sync.sh | bash -s -- "$@"; fi'\'' --'
```

## Day-to-day commands

- **Check status**:
  ```bash
  git fork-sync --status
  ```
- **Sync with upstream (local only)**:
  ```bash
  git fork-sync
  ```
- **Sync with upstream and push to `origin` (`--force-with-lease`)**:
  ```bash
  git fork-sync --push
  ```
- **Start a new feature branch**:
  ```bash
  git fork-sync --new my-feature
  ```
  Then add `fork/my-feature` to `.fork/manifest.txt` on `fork/meta` and run `git fork-sync --rebuild-only`.
- **Propagate updates made on `fork/meta` (without fetching upstream)**:
  ```bash
  git fork-sync --no-fetch
  ```
- **Temporarily disable a feature**:
  Comment out its line in `.fork/manifest.txt` on `fork/meta`, commit, and run `git fork-sync --rebuild-only`.
- **Resume after a conflict**:
  1. Resolve conflicts and stage files (`git add ...`)
  2. Finish Git's operation (`git rebase --continue` or `git merge --continue`)
  3. Resume sync: `git fork-sync --continue`
- **Prepare a clean upstream PR** (strips `fork/meta` commits):
  ```bash
  git fork-sync --pr fork/my-feature
  ```

## GitHub Actions on the fork

Do **not** modify `.github/workflows/*.yml` from upstream (it causes continuous rebase conflicts). Instead, disable unwanted upstream workflows (such as `CI` and `Docker rebuild`) directly in GitHub's UI under **Actions → <workflow> → `...` → Disable workflow**.
