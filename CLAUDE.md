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

<!-- Fill in: install, test, lint, run -->
