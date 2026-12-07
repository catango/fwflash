# fwflash

## Environment

- Disposable Debian on WSL2 (created by vibe-env). Windows is not reachable from here.
- Repos live under `~/projects`. This project is `~/projects/fwflash`.
- You have no root. Do not use `sudo` or `apt`. Install tools and runtimes with
  mise: add them to `.mise.toml`, then run `mise install`.
- `git` and `gh` are logged in. Never print or read credentials.
- If Docker was set up it is rootless (`docker context use rootless`).

## Working rules

- Work in small steps and commit often with clear messages.
- Delete branches after merging, on GitHub and locally: `gh pr merge --delete-branch`,
  then `git switch main && git pull --prune && git branch -d <branch>`.
- Anything not pushed is lost when the environment is destroyed. Push before
  you finish: `git push`.
- Keep this file up to date with build, test and run commands.

## Commands

Run from the repo root; tools and env come from `.mise.toml`.

```bash
mise install            # node, pwsh (PowerShell 7), actionlint
mise run setup          # Pester + PSScriptAnalyzer into .psmodules/ (Install-Module does not work here)
mise run test           # Pester, all of tests/ (needs no Windows: disk/DISM cmdlets are mocked)
mise run lint           # PSScriptAnalyzer with the CI settings + actionlint on .github/workflows
mise run test-worker    # node tests of the Cloudflare Worker (cloudflare/worker)
```

- The scripts target Windows PowerShell 5.1; CI runs the tests on 5.1, pwsh/Windows and pwsh/Linux.
  Anything that needs real Windows (partitioning, DISM, VHDX, Hyper-V) cannot run here: only CI covers it.
- Image host (Cloudflare R2 + Worker, `-IsoUrl`): see docs/CLOUDFLARE.md. CI has no ISO unless the secrets
  `ISO_URL`/`ISO_TOKEN` and variable `ISO_SHA256` are set.
- No libicu here, so `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1` is set by mise; use `mise exec -- pwsh` for ad-hoc runs.
