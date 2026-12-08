# Hosting the Windows image on Cloudflare (R2 + Worker)

The ISO lives **once** in a private bucket on a free Cloudflare account and is pulled from your own hostname
whenever a stick or a CI image is built. Nothing else needs the ISO on disk beforehand.

```
 you / import-image workflow ──► R2 bucket "fwflash-images"  (private, free 10 GB, no egress fees)
                                      ▲  bound as IMAGES
 New-FwFlashStick.ps1 -IsoUrl ─► Worker "fwflash-images" ──── https://images.example.com/windows.iso
 CI image job  (Get-FwFlashIso.ps1)      checks "Authorization: Bearer <IMAGE_TOKEN>", supports Range (resume)
```

| Part | Where | What it does |
|---|---|---|
| R2 bucket | Cloudflare | holds `windows.iso` and `windows.iso.json` (manifest: sha256, size, edition) |
| Worker | `cloudflare/worker/` | the only way in: GET/HEAD with a bearer token, Range + conditional requests, nothing cached |
| Import pipeline | `.github/workflows/import-image.yml` | source URL → SHA256 check → "is a Windows ISO with this edition" check → R2 → manifest → check through the Worker |
| Deploy | `.github/workflows/deploy-worker.yml` | tests and deploys the Worker, sets the `IMAGE_TOKEN` secret |
| Client | `Get-FwFlashIso.ps1` (used by `New-FwFlashStick.ps1 -IsoUrl` and CI) | resumable download, SHA256, local cache |

## Free-tier limits that shape the design

* **R2: 10 GB storage, no egress charge.** The multi-edition Windows 11 ISO used here is **9.05 GB (8.43 GiB)**, so
  **one image fits with ~0.95 GB to spare, two never do.** The import workflow computes the peak (other objects + new
  image + the old copy it replaces, against 10 000 000 000 bytes) and stops if it would exceed that;
  `replace_existing=true` deletes the old object first (the image is then unavailable until the upload ends). Re-importing
  a *different* ISO under the same name therefore needs `replace_existing=true` as well, because old and new copies would
  briefly coexist.
* **R2 requests:** the free tier allows 1 M writes and 10 M reads per month; an import is ~100 multipart parts.
* **Workers (free): 100 000 requests/day, 10 ms CPU per request.** Streaming the body from R2 costs no CPU time.
* Workers has a request-*body* limit on the free plan, which is why uploads go **directly to R2's S3 API** (multipart),
  never through the Worker.

## One-time setup

1. **Cloudflare account** (free). Put a domain on it (Websites → Add) or use one already there; pick a hostname
   such as `images.example.com`. A custom domain on a Worker needs the zone in the same account.
2. **R2 bucket:** *R2 → Create bucket* `fwflash-images` (private; do **not** enable the public `r2.dev` URL or a public
   custom domain – the Worker is the only reader). Enable R2 if asked (needs a payment method on file even for the
   free tier; you are not charged below the free limits).
3. **R2 API token for imports:** *R2 → Manage API tokens → Create*: permission *Object Read & Write*, scoped to the
   bucket `fwflash-images`. Note the Access Key ID and Secret Access Key.
4. **Cloudflare API token for deploying the Worker** (what `wrangler` uses in the `deploy-worker` workflow). The dashboard
   changes its layout from time to time; the names below match the *Create token* page as of December 2026 (screenshot).
   * Open *Account settings → Account API tokens* (an account-owned token keeps working if your user changes; *My Profile →
     API credentials → API tokens* also works but ties the token to your login) and choose *Create token*.
   * In the *Policies* list pick the row **Edit Cloudflare Workers** (it fills in ~13 permissions) and check that it contains
     an account-level **Workers Scripts** permission (Write/Edit) and **Zone → Workers Routes → Write**; add what is missing.
     The extra permissions are not needed and can be removed once a deploy works.
   * Resources: your account only, and **Specific zone** = the domain that carries the image hostname (not all zones).
   * Name it (e.g. `fwflash-deploy-worker`), set an **expiration** (90 days or 1 year, not "No expiration"), create it and
     copy the value now: it is shown once.
   * **No `Zone → DNS: Edit` is needed.** A Workers *custom domain* makes Cloudflare create the DNS record and certificate
     itself; the token needs **Workers Routes: Write** on the zone to attach it (Cloudflare docs: [Custom Domains][cd],
     [Workers roles and permissions][wp]). DNS Write is only for managing DNS records yourself.
   * **First deploy:** creating a Worker that does not exist yet can need the highest Workers permission (Cloudflare calls it
     Admin; Editor cannot create Workers). If the first run fails with an authentication/permission error, the message names
     the missing permission. Later deploys work with the lower one as long as they do not change the custom-domain connection.
   * If the deploy complains about the R2 binding, also add **Account → Workers R2 Storage: Edit** (not confirmed to be required).
   * The hostname **must not already have a DNS record** (A/AAAA/CNAME): a custom domain cannot be created over one, delete it first.
   * Test the token: `curl -H "Authorization: Bearer $TOKEN" https://api.cloudflare.com/client/v4/user/tokens/verify`
     (for an account-owned token use `/accounts/<account id>/tokens/verify`).

   [cd]: https://developers.cloudflare.com/workers/configuration/routing/custom-domains/
   [wp]: https://developers.cloudflare.com/workers/authorization/workers/
5. **Choose the image token.** You make this one up yourself; it is **not** issued by Cloudflare. It is the password the Worker
   checks and that builders and CI present: 32+ random characters from `A-Z a-z 0-9 . _ ~ + / = -`, e.g.

   ```powershell
   -join ((48..57 + 65..90 + 97..122) | Get-Random -Count 40 | ForEach-Object { [char]$_ })
   ```

   Keep it in a password manager: GitHub never shows a secret again. The **same value** is used in three places: the secret
   `IMAGE_TOKEN` (installed on the Worker by *deploy-worker*, also used by *import-image*'s final check), the secret
   `ISO_TOKEN` (what CI sends; GitHub cannot copy a secret to a second name, so you paste it again) and `-IsoToken` /
   `FWFLASH_IMAGE_TOKEN` on your build PC.
6. **GitHub repository settings** (*Settings → Secrets and variables → Actions*; for the two workflows that touch Cloudflare
   a GitHub *environment* named `image-import` with required reviewers is recommended – the workflows already use it):

   | Kind | Name | Value |
   |---|---|---|
   | secret | `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` | step 4; the account ID is on the Cloudflare dashboard sidebar |
   | secret | `IMAGE_TOKEN` | step 5 |
   | secret | `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` | step 3 (the import workflow builds the R2 endpoint from `CLOUDFLARE_ACCOUNT_ID`) |
   | secret | `IMPORT_SOURCE_URL` | optional, see *Importing an image* |
   | secret | `ISO_URL`, `ISO_TOKEN` | for CI's `image` job: `https://images.example.com/windows.iso` and the same value as `IMAGE_TOKEN` |
   | variable | `ISO_SHA256` | the ISO's SHA256 (printed by the import run); CI pins it |
   | variable | `CF_IMAGE_HOSTNAME` | `images.example.com` |
   | variable | `R2_BUCKET` | only if not `fwflash-images` |

7. **Deploy the Worker:** *Actions → deploy-worker → Run workflow*. Check:

   ```bash
   curl -i https://images.example.com/windows.iso                      # 401 Unauthorized
   curl -I -H "Authorization: Bearer $IMAGE_TOKEN" https://images.example.com/windows.iso   # 404 until imported
   ```

8. **Let GitHub runners through Cloudflare's bot protection.** This step is easy to miss and breaks CI silently.
   * **Symptom:** the Worker check at the end of *import-image* (and later CI's download) fails with `HTTP 403` and the
     response header `cf-mitigated: challenge` (body: "Just a moment..."). The Worker itself never answers 403, so the request
     never reached it: Cloudflare in front of it challenged a GitHub runner (a datacenter address, ASN AS8075 Microsoft, user
     agent `curl`). A request from a normal home connection is not challenged, which is why a quick `curl` from your PC
     passes while CI fails.
   * **Find the culprit:** *Security → Events*, filter **Ray ID** equals the `cf-ray` value from the job log (the part
     before `-LAX`/`-BNA`), or **Host** equals your image hostname. Open the row: **Service** says which feature acted.
     In our setup it was **two layers one after the other**: first an existing WAF **custom rule** (Managed Challenge);
     after skipping that, **Bot Fight Mode**.
   * **Custom rules / Security level / Browser integrity check:** add a custom rule at the **top** of the list with expression
     `(http.host eq "images.example.com")` and action **Skip** (tick *All remaining custom rules* and whatever the event named).
     The free plan allows 5 custom rules; if you are at the limit, edit the rule that fires and add
     `and http.host ne "images.example.com"` instead.
   * **Bot Fight Mode cannot be skipped on the free plan** (Cloudflare docs: skip/bypass rules do not apply to it; Super Bot
     Fight Mode on a paid plan can be skipped). Options: turn **Bot Fight Mode off for the zone** (what was done here; it applies
     to the whole domain, not just this hostname), host the image on a separate domain without it, or run the CI `image` job on
     a self-hosted runner. The image stays protected by the 160+ bit token; add a rate-limiting rule (Operations) if you like.
   * **Re-test in seconds** without re-importing 9 GB: *import-image → Run workflow* with `verify_only` ticked (and `sha256`);
     on failure it prints the response headers (`cf-mitigated`, `cf-ray`) and the first 300 bytes of the body.
     Docs: [Bot Fight Mode][bfm], [Skip action][skip].

   [bfm]: https://developers.cloudflare.com/bots/get-started/bot-fight-mode/
   [skip]: https://developers.cloudflare.com/waf/custom-rules/skip/

## Importing an image

Microsoft publishes no stable URL for an ISO, so the pipeline takes a **source URL you provide** (a one-time link from
the Microsoft download page – they expire after 24 h –, a Visual Studio / VLSC download link, or any HTTPS storage you
control).

*Actions → import-image → Run workflow*:

| Input | Meaning |
|---|---|
| `source_url` | the link; leave empty to use the secret `IMPORT_SOURCE_URL` (inputs are visible in the run, the secret is masked) |
| `sha256` | the hash Microsoft shows next to the download (required – the import refuses a different file) |
| `edition` | must exist inside `install.wim`/`install.esd`, default `Windows 11 Pro` |
| `object_key` | URL path of the image, default `windows.iso` |
| `replace_existing` | see the 10 GB note above |
| `verify_only` | skip download and upload and only run the Worker check against what is already in R2 (diagnosing step 8) |

It then: downloads (resumable) → verifies the SHA256 → mounts the ISO and checks `sources\install.wim|esd`, the edition
and that the only architecture listed is `x86_64` → checks the free quota → multipart upload to R2 → size check → writes
`windows.iso.json` → (if `CF_IMAGE_HOSTNAME` and `IMAGE_TOKEN` are set) proves the Worker answers 206 with the token, 401
without, and serves the new manifest. The run summary prints the hash to pin as `ISO_SHA256`. Measured for the 9.05 GB
image: download + hash ~2 min, upload ~4 min, whole run ~10 min.

The source URL can be the same Microsoft download link you already had (e.g. CI's old `ISO_URL`); such links can expire,
and the import then fails at the download with HTTP 403.

> **Licensing.** The bucket is private and the Worker only answers with your token. Do not make the URL public: this is
> your licensed Windows media, and redistributing it is not allowed.

## Using it

```powershell
$t = Read-Host -AsSecureString 'image token'          # or set FWFLASH_IMAGE_TOKEN
# hash taken from the server manifest:
.\New-FwFlashStick.ps1 -IsoUrl https://images.example.com/windows.iso -IsoToken $t -TargetDiskNumber 3 -WhatIf
# strict: pin the hash you saw at import time (recommended; a swapped object is then refused)
.\New-FwFlashStick.ps1 -IsoUrl https://images.example.com/windows.iso -IsoToken $t -IsoSha256 <hash> -TargetDiskNumber 3
# only download (e.g. to warm the cache):
.\Get-FwFlashIso.ps1 -Url https://images.example.com/windows.iso -Token $t
```

* The download resumes after a dropped connection (`<file>.part`, HTTP Range), is verified against SHA256 and cached as
  `%TEMP%\fwflash-iso\windows-<hash>.iso` (`-IsoCacheDir` changes it). A verified copy is reused without downloading.
* `-WhatIf` **does** download: the edition check needs the ISO. The cache folder must not be on the stick you are about to
  wipe (the host-disk guard refuses that).
* For CI set the secrets `ISO_URL` (the URL above) and `ISO_TOKEN` (the same value as `IMAGE_TOKEN`) and the variable
  `ISO_SHA256` – see [CI.md](CI.md). Measured on a GitHub-hosted runner: 8.43 GiB in ~3.8 min through the Worker, against ~1.1
  min from Microsoft's CDN directly; the price of a stable, non-expiring URL. A signed vendor link with no manifest and no token
  still works with `-Sha256` (the manifest is optional; HEAD falls back to a one-byte ranged GET).

## Operations

* **Rotate the token:** `wrangler secret put IMAGE_TOKEN_NEXT` (accepted in addition to `IMAGE_TOKEN`), switch clients, then
  update the `IMAGE_TOKEN` **and** `ISO_TOKEN` secrets, re-run *deploy-worker* and delete `IMAGE_TOKEN_NEXT`
  (`wrangler secret delete`). A wrong token gives HTTP 401 from the Worker ("Access denied" in `Get-FwFlashIso.ps1`).
* **New Windows build:** run *import-image* again (`replace_existing` if space is short), then update `ISO_SHA256`.
  Clients that pin the old hash get a clear error ("the pinned one") instead of a silent different image.
* **Brute-force protection:** tokens are 160+ bits, so guessing is infeasible. With Bot Fight Mode off (step 8) a
  Cloudflare WAF rate-limiting rule for `images.example.com` (free plan: one rule) is a cheap extra safety net.
* **Cost watch:** *R2 → Metrics* shows storage; a leftover `.part` multipart upload from a cancelled import can be removed
  with `aws s3api list-multipart-uploads` / `abort-multipart-upload` (R2 also expires them after 7 days by default).

## What was and was not tested

Unit level (every CI run): the Worker (`npm test` in `cloudflare/worker`), the download client against a local HTTP server
(resume, Range ignored, wrong token, hash mismatch, signed URL without manifest, HEAD refused), the builder integration and
the workflow YAML (actionlint).

End to end (December 2026, this repository): *deploy-worker* and the custom domain (401 without a token); *import-image*
of the 9.05 GB ISO into R2 including the Worker check (206 with token, 401 without, manifest matches); and CI's `image` job
downloading it from the Worker with `ISO_URL`/`ISO_TOKEN`, verifying the pinned SHA256, building the VHDX and verifying it offline.

**Not exercised:** the `replace_existing` path, token rotation with `IMAGE_TOKEN_NEXT`, the Hyper-V boot test on a self-hosted
runner, and whether the deploy token needs an R2 permission (add Workers R2 Storage: Edit only if a deploy asks for it).
