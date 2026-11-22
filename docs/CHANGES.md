# Template notes: what was reconstructed and what was fixed

The original `templates/unattend.xml` and `templates/firstlogon.ps1` were **not present** in the
repository when this work started, so both were **reconstructed from the task description** and then
turned into templates. They are therefore not a byte-for-byte continuation of your originals: if you
have the originals, diff them against these and tell me about differences.

## Placeholders

| Template | Placeholders | Escaping by the builder |
|---|---|---|
| `unattend.xml` | `COMPUTER_NAME`, `ADMIN_USER`, `ADMIN_PASSWORD` (used twice: account + AutoLogon), `LOCALE`, `INPUT_LOCALE`, `TIME_ZONE` | XML (`& < > " '`), control characters rejected |
| `firstlogon.ps1` | `TAILSCALE_AUTHKEY`, `TAILSCALE_HOSTNAME`, `NTFY_TOPIC` | PowerShell single-quoted literal (`'` and the typographic quotes U+2018..U+201B doubled), line breaks rejected |

Substitution is single-pass (a value that looks like `{{X}}` is inserted literally); a placeholder
without a value, or a typo in a template, fails the build before any disk is touched.

## Deliberate fixes and additions (kept behaviour unless listed)

1. **Disks online:** `Set-StorageSetting -NewDiskPolicy OnlineAll` only affects disks Windows has not seen
   before (Microsoft docs). A disk that is already known/offline stays offline, so the script now also runs
   `Set-Disk -IsOffline $false -IsReadOnly $false` on non-USB, non-boot disks – at first logon **and** at
   every boot from the startup task.
2. **Firewall group:** rules are selected by the language-independent group `@FirewallAPI.dll,-28752`
   (not the localized display group) and **all** rules of the group are enabled and restricted (Private/Domain
   and Public profiles; the Tailscale adapter is usually "Public").
3. **Tailscale auth key replay:** the startup task used to run `tailscale up --authkey ...` at every boot.
   It now does so only when `BackendState` is not `Running`, so a single-use key is not replayed on a healthy
   node; `--reset` and `--timeout=90s` are added (`up` fails if non-default flags are not restated; the timeout
   stops a hang without internet). `--unattended` is kept (required on Windows, see RESEARCH item 5).
4. **Key hygiene:** auth key output is masked in logs; the startup script reads its values from
   `C:\Setup\fwflash.config.json` (ACL: SYSTEM + Administrators) instead of having secrets pasted into code.
5. **`ip.txt` always written:** a first version as soon as the LAN is up (before Tailscale), a second after
   Tailscale; the script is also run once at the end of first logon so the file exists without a reboot.
6. **BitLocker:** `PreventDeviceEncryption=true` in `oobeSystem` (and offline in the registry by the builder).
7. **OOBE:** removed `HideLocalAccountScreen` (documented as Windows Server only). `SkipMachineOOBE` is not used
   (Microsoft: do not use).
8. **Answer file cleanup:** `C:\Windows\Panther\unattend.xml` is deleted at the end of first logon.
9. **Idempotence:** `C:\Setup\firstlogon.done` marker; each step is wrapped so one failure does not stop the rest,
   and the log (`firstlogon.log`) shows `[ OK ]` / `[FAIL]` per step.
10. **No `wmic` and no PowerShell 2.0** in the scripts (both are gone from Windows 11 24H2+).

## Known limitations

* `wuauserv` is put back to *Manual* by Windows' update-health service (WaaSMedicSvc); seen in the Hyper-V boot test on 2026-11-22 (the first-logon step logged OK, `UsoSvc` stayed Disabled). The guard that matters is the policy `NoAutoUpdate=1` (set by the same step): Manual means on demand only, nothing scans or installs by itself. The boot test therefore checks the policy, `UsoSvc` and that `wuauserv` is not running, not its start type.
* The auth key is stored on the stick (needed so the startup task can re-join after a reboot). Use a
  short-expiry, tagged key and wipe the stick.
