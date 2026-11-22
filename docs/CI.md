# GitHub Actions: automated build and test

Workflow: [`.github/workflows/ci.yml`](../.github/workflows/ci.yml). What it does and what it deliberately does not.

## What you get

| Job | Runs on | What it proves |
|---|---|---|
| `lint` | ubuntu | every `.ps1`/`.psd1` parses; PSScriptAnalyzer incl. **Windows PowerShell 5.1 syntax compatibility** (`PSUseCompatibleSyntax`) |
| `unit` | windows-latest (**Windows PowerShell 5.1** and pwsh) + ubuntu (pwsh) | the 119 Pester tests: parameters, escaping, templates, disk guards, mocked `-WhatIf`/abort flows |
| `image` | windows-latest, or your own runner | builds a real VHDX from **your ISO** with the tool (Windows PowerShell 5.1), then `Test-FwFlashImage.ps1` verifies it offline (layout, boot files, BCD, registry, rendered unattend/firstlogon, no secrets in `BUILDINFO.txt`); then, **only if Hyper-V is usable**, boots it in a Gen2 VM via `Test-FwFlashVhdx.ps1` |
| `release` | ubuntu, on a `v*` tag | publishes `fwflash-<tag>.zip` + `SHA256SUMS`, with a table saying what was actually tested |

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
2. Host your Windows 11 ISO somewhere only you can read, e.g. a private Azure blob/S3 object, and create a time-limited
   read link (SAS / presigned URL, valid for as long as you want CI to work, e.g. 12 months).
   Microsoft offers no stable download URL for a Pro ISO, so the workflow cannot fetch it itself.
3. Repository → *Settings → Secrets and variables → Actions*:
   * **Secret** `ISO_URL` – the direct HTTPS link to the ISO.
   * **Variable** `ISO_SHA256` – SHA256 of the ISO (`Get-FileHash C:\iso\Win11_x64.iso`).
   * Optional **Variable** `ISO_EDITION` – exact image name if not `Windows 11 Pro`.
4. Without `ISO_URL`/`ISO_SHA256` the `image` job still runs but skips with a notice; lint and unit tests always run.

The ISO is cached by SHA256 (`actions/cache`, ~5–6 GB of the 10 GB per-repo cache limit); a cache miss re-downloads it.

## Hyper-V boot test

* **GitHub-hosted runners:** whether Hyper-V/nested virtualization works on `windows-latest` is *unconfirmed*; community reports say
  no, and enabling the feature needs a reboot a hosted job cannot do. The job probes and, if unusable, reports
  `Boot test: skipped` (with a notice). The offline verification still runs and covers the build, boot files and configuration,
  but **not** that Windows actually boots and finishes unattended setup.
* **To run the boot test:** register a self-hosted runner on your Windows 11 Pro PC (Hyper-V enabled, *Default Switch* present),
  give it a custom label, e.g. `fwflash-hyperv`, and set the repository variable `IMAGE_TEST_RUNNER=fwflash-hyperv`
  (one label only). Treat self-hosted runners with care: only use them on a **private** repo (a pull request from a fork could run code on your PC).
  Needs ~40 GB free disk.

## Releasing

```bash
git tag v1.0.0 && git push origin v1.0.0
```

The release job only runs on `v*` tags and only if lint, unit and image did not fail. Its notes state truthfully whether the image
was built and whether the Hyper-V boot test passed or was skipped; a release with "skipped" has **not** been boot-tested by CI –
do the manual stages of [TESTING.md](TESTING.md).

## Caveats

* The workflow has not been run yet (no GitHub access from the authoring environment). The first run may need small fixes, e.g. runner
  disk space for the VHDX build, or Windows PowerShell 5.1 differences; the job logs show which step failed.
* Third-party actions used: `actions/checkout@v4`, `actions/cache@v4`, `actions/upload-artifact@v4` (pin to commit SHAs if your policy requires).
* Run lint locally: `Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1`.
