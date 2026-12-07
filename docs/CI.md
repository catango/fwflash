# GitHub Actions: automated build and test

Workflow: [`.github/workflows/ci.yml`](../.github/workflows/ci.yml). What it does and what it deliberately does not.

## What you get

| Job | Runs on | What it proves |
|---|---|---|
| `lint` | ubuntu | every `.ps1`/`.psd1` parses; PSScriptAnalyzer incl. **Windows PowerShell 5.1 syntax compatibility** (`PSUseCompatibleSyntax`) |
| `unit` | windows-latest (**Windows PowerShell 5.1** and pwsh) + ubuntu (pwsh) | the Pester tests: parameters, escaping, templates, disk guards, mocked `-WhatIf`/abort flows |
| `image` | windows-latest, or your own runner | builds a real VHDX from **your ISO** with the tool (Windows PowerShell 5.1, including the HP firmware payload), then `Test-FwFlashImage.ps1` verifies it offline (layout, boot files, BCD, registry, rendered unattend/firstlogon, no secrets in `BUILDINFO.txt`); then, **only if Hyper-V is usable**, boots it in a Gen2 VM via `Test-FwFlashVhdx.ps1` |
| `firmware` | windows-latest | downloads the **real HP package** (sp156656), verifies it against HP's CVA and BIOS list, unpacks it with `expand.exe`, and proves the on-stick runner **refuses to flash** a machine that is not the ProDesk (a hosted VM has another board ID). Needs internet access to `ftp.hp.com` and no secrets |
| `release` | ubuntu, on a `v*` tag | publishes `fwflash-<tag>.zip` + `SHA256SUMS`, with a table saying what was actually tested |
| `boot-test` (separate workflow, manual) | your self-hosted Windows runner with Hyper-V | on demand: build → offline verify → boot in a Gen2 VM → assert; **fails** instead of skipping when Hyper-V is missing |

The image job uses a random throw-away password (masked in logs) and no Tailscale key.

## "So I can simply flash it" – how this fits

You asked for the *tested tool + checksums* output. The flow is:

1. Push / tag → CI builds and tests. A green run (and a release whose notes say *image built… passed*) means this exact
   version builds a bootable, correctly configured image from your ISO.
2. On your Windows 11 PC download the release ZIP, check `SHA256SUMS`, then flash with **one command** (README):

```powershell
Get-FileHash .\fwflash-v1.0.0.zip    # compare with SHA256SUMS
Expand-Archive .\fwflash-v1.0.0.zip C:\ ; cd C:\fwflash-v1.0.0
.\New-FwFlashStick.ps1 -IsoPath C:\iso\Win11_x64.iso -TargetDiskNumber 3 -TailscaleAuthKey $ts -TailscaleMsiPath ... 
```

The finished stick contains your password and Tailscale key in plaintext, so it is built **on your PC with your secrets**, never in
GitHub. CI therefore does not publish an image: it could not contain your secrets safely, it would redistribute a Windows
image built from an ISO you cannot publish, and it is ~7+ GB (more than the free/Pro storage quotas).
If you later want a downloadable secret-free base image, that is a separate feature (raw export + `-PostProcessOnly`).

## One-time setup

1. Put the repo on GitHub (**private** is strongly recommended).
2. Host your Windows 11 ISO in a private Cloudflare R2 bucket behind a token-gated Worker and import it with the
   `import-image` workflow – one-time setup in [CLOUDFLARE.md](CLOUDFLARE.md). Microsoft offers no stable download URL for a
   Pro ISO, so the workflow cannot fetch it from Microsoft itself.
3. Repository → *Settings → Secrets and variables → Actions*:
   * **Secret** `ISO_URL` – the image URL, e.g. `https://images.example.com/windows.iso`.
   * **Secret** `ISO_TOKEN` – the bearer token of the image Worker (`IMAGE_TOKEN`; leave unset for a signed/public URL).
   * **Variable** `ISO_SHA256` – SHA256 of the ISO (printed by the import run; or `Get-FileHash C:\iso\Win11_x64.iso`). CI pins it,
     so a swapped object in the bucket fails the build.
   * Optional **Variable** `ISO_EDITION` – exact image name if not `Windows 11 Pro`.
4. **Alternative for a self-hosted runner:** set the variable `ISO_PATH` to the ISO's path *on the runner machine*
   (e.g. `D:\iso\Win11_x64.iso`). It takes precedence over `ISO_URL`, nothing is downloaded or cached, and the
   file is never modified or deleted. `ISO_SHA256` is then optional but recommended (a warning is printed without it).
   On a GitHub-hosted runner `ISO_PATH` makes the job fail ("ISO_PATH not found") – leave it unset there.
5. Without `ISO_PATH` or `ISO_URL`+`ISO_SHA256` the `image` job still runs but skips with a notice; lint and unit tests always run.

The job downloads the ISO with `Get-FwFlashIso.ps1` (resumable, SHA256-verified). There is no `actions/cache` step any more: R2 has no egress fee,
and the ~5–6 GB it used to take is left free in the 10 GB per-repo cache limit. The `worker` job runs the Worker's tests (`npm test`).

## Hyper-V boot test

* **GitHub-hosted runners:** whether Hyper-V/nested virtualization works on `windows-latest` is *unconfirmed*; community reports say
  no, and enabling the feature needs a reboot a hosted job cannot do. The job probes and, if unusable, reports
  `Boot test: skipped` (with a notice). The offline verification still runs and covers the build, boot files and configuration,
  but **not** that Windows actually boots and finishes unattended setup.
* **To run the boot test:** register a self-hosted runner on your Windows 11 Pro PC (Hyper-V enabled, *Default Switch* present),
  give it a custom label, e.g. `fwflash-hyperv`, and set the repository variable `IMAGE_TEST_RUNNER=fwflash-hyperv`
  (one label only). Treat self-hosted runners with care: only use them on a **private** repo (a pull request from a fork could run code on your PC).
  Needs ~40 GB free disk.

## Manual boot test (`boot-test.yml`)

For the Hyper-V boot test without wiring it into every push: *Actions → boot-test → Run workflow*.

One-time runner setup (your Windows 11 Pro PC): enable Hyper-V (`Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All`,
reboot), then *Settings → Actions → Runners → New self-hosted runner → Windows* and give it the label `fwflash-hyperv`
(or any single label). **Private repository only.** Run the runner interactively or as a service; the builder needs an
**elevated** account (service as Local System, or an administrator account).

Inputs: `runner_label` (default `fwflash-hyperv`), `iso_path` (path on the runner; empty = variable `ISO_PATH`), `edition`
(empty = variable `ISO_EDITION`, else `Windows 11 Pro`), `timeout_minutes` (default 40), `keep_vm`.

Steps: check Hyper-V + *Default Switch* + free disk (≥ 40 GB) → resolve/verify ISO → random throw-away password (masked) →
build VHDX → offline verification → boot a Gen2 VM (4 GB, Secure Boot `MicrosoftWindows`) and wait for `C:\Setup\ip.txt` →
assert RDP/NLA, firewall scope, `wuauserv`, hibernate, startup task → table in the run summary → cleanup (unless `keep_vm`).
Tailscale is not part of this run (it needs a real auth key; use `Test-FwFlashVhdx.ps1 -TailscaleAuthKey` by hand).

## Releasing

```bash
git tag v1.0.0 && git push origin v1.0.0
```

The release job only runs on `v*` tags and only if lint, unit and image did not fail. Its notes state truthfully whether the image
was built and whether the Hyper-V boot test passed or was skipped; a release with "skipped" has **not** been boot-tested by CI –
do the manual stages of [TESTING.md](TESTING.md).

## Caveats

* Both workflows have not been run yet (no GitHub access from the authoring environment). The first run may need small fixes, e.g. runner
  disk space for the VHDX build, or Windows PowerShell 5.1 differences; the job logs show which step failed.
* Third-party actions used: `actions/checkout@v4`, `actions/cache@v4`, `actions/upload-artifact@v4` (pin to commit SHAs if your policy requires).
* Run lint locally: `Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1`.
