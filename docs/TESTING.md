# Preparing and testing on your Windows 11 PC with an external USB SSD

A staged guide. Each stage has a **go / no-go** check; do not continue past a failed stage, send the
output instead. Nothing in stages 1–3 can touch your USB SSD. Stage 4 erases it.

> Why staged: the code has only been tested with mocks on Linux. Stages 1–3 find the problems that cost
> nothing; stage 4 is the first time the disk code really runs.

| Stage | What | Touches the SSD? | Time |
|---|---|---|---|
| 0 | Prepare PC, ISO, files | no | 20–40 min |
| 1 | Pester tests on Windows | no | 5 min |
| 2 | `-WhatIf` against the SSD | no (read-only) | 5 min |
| 3 | VHDX build + Hyper-V boot test | no | 45–90 min |
| 4 | Build the real stick | **erases it** | 20–90 min |
| 5 | First boot (Hyper-V-like check on a PC) | no | 30 min |
| 6 | Verify over RDP, power-cycle / WoL | no | 20 min |
| 7 | Cleanup | wipes it | 5 min |
| 8 | HP BIOS / firmware flash on the ProDesk (optional) | no (changes the ProDesk) | 30 min |

---

## Stage 0 – Prepare

### 0.1 PC requirements

* Windows 11 **Pro** (Hyper-V needs Pro/Enterprise; Home can still do stages 1, 2, 4 but not 3).
* Free disk space: ~15 GB for the ISO + ~30 GB for the test VHDX (dynamic, 64 GB max).
* The USB SSD on a **direct USB 3 port** (no hub). Nothing else you care about on it – it will be erased.
* Close File Explorer windows showing the SSD; disconnect other external drives so there is no mix-up.

### 0.2 Elevated Windows PowerShell 5.1 (important)

Start menu → *Windows PowerShell* (the blue one, **not** "PowerShell 7") → right-click → **Run as administrator**.
Using 5.1 matters: the target is 5.1-compatible and this is the only place that is actually checked.

```powershell
$PSVersionTable.PSVersion                                   # expect 5.1.x
([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrator')   # expect True
Get-Command Get-Disk, Expand-WindowsImage, Mount-DiskImage, Write-VolumeCache, bcdboot.exe | Select-Object Name   # all five listed
(& bcdboot.exe /? | Out-String) -match '/offline'           # True or False – both are fine, the tool adapts
Set-ExecutionPolicy -Scope Process Bypass -Force
```

### 0.3 Get the repo onto the PC

Copy the whole `work` folder (e.g. to `C:\fwflash`). If it came as a ZIP:

```powershell
cd C:\fwflash
Get-ChildItem -Recurse | Unblock-File
```

### 0.4 Windows 11 ISO

Download the ISO directly from Microsoft's "Download Windows 11 Disk Image (ISO) for x64 devices"
page (multi-edition ISO, English International is fine). **Avoid ISOs produced by the Media Creation Tool**
(they contain `install.esd`, which Rufus warns about and this tool has not verified).
Put the ISO on your **internal** drive, e.g. `C:\iso\Win11_x64.iso` – never on the USB SSD.

See which editions it contains (the tool needs the exact name; default `Windows 11 Pro`):

```powershell
$m = Mount-DiskImage -ImagePath C:\iso\Win11_x64.iso -StorageType ISO -Access ReadOnly -PassThru
$d = ($m | Get-Volume).DriveLetter
Get-WindowsImage -ImagePath "${d}:\sources\install.wim" | Format-Table ImageIndex, ImageName
Dismount-DiskImage -ImagePath C:\iso\Win11_x64.iso
```

If the edition is not named exactly `Windows 11 Pro`, pass `-Edition '<name>'` below.

### 0.5 Optional: Tailscale

Skip this for the very first run (stages 1–3 and a build without Tailscale prove most things). Add it once the
basics work.

* MSI: download `tailscale-setup-<version>-amd64.msi` from <https://pkgs.tailscale.com/stable/#windows> into `C:\fwflash\payload\`.
* Auth key: Tailscale admin console → Settings → Keys → *Generate auth key*. For a test use **one-off**,
  **expiry 1 day**, optionally tagged/pre-approved. (Trade-off: a one-off key is consumed by the first join; if the node
  is later logged out the stick cannot re-join without a new key.) You will revoke it in stage 7.
* Keep the key out of history: paste it only at the `Read-Host -AsSecureString` prompt.

### 0.6 Optional: payload

Put the DiskMaster ZIP and the NM620 firmware file into `C:\fwflash\payload\diskmaster\` (they are copied to
`C:\Setup\DiskMaster\` on the stick). Not needed for the tests.

---

## Stage 1 – Run the unit tests on Windows

Windows PowerShell 5.1 ships Pester 3.4, but the tests need Pester 5:

```powershell
Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser -Force -SkipPublisherCheck
Import-Module Pester -MinimumVersion 5.5
(Get-Module Pester).Version                                  # 5.x
cd C:\fwflash
Invoke-Pester .\tests -Output Detailed
```

**Go:** `Failed: 0` (119 tests passed on Linux). These tests mock every disk cmdlet, so they cannot hurt anything.
**No-go:** any failure. The tests were only run on Linux so far, so a failure may be a test that differs on
Windows rather than a tool bug – send me the failing test names and messages.

---

## Stage 2 – Identify the SSD and run the dry run

### 2.1 Identify the disk number – carefully

```powershell
Get-Disk | Format-Table Number, FriendlyName, SerialNumber, BusType, @{n='SizeGB';e={[math]::Round($_.Size/1e9,1)}}, IsBoot, IsSystem, PartitionStyle
```

Do it **twice**: once with the SSD unplugged, once plugged in. The new row is your SSD. Expected: `BusType = USB`,
`IsBoot = False`, `IsSystem = False`, size 16–512 GB. Write down **Number** and **SerialNumber**.

* If the SSD shows `BusType` other than `USB` (some enclosures/UASP bridges do), the tool refuses it on purpose and you
  cannot bypass that. Tell me the value you see (`Get-Disk -Number N | Format-List *`); I will decide whether a safe rule change is
  appropriate rather than weakening it blindly.
* If the SSD is bigger than 512 GB the tool refuses unless you add `-Force` (which only relaxes size).

### 2.2 Dry run

Replace `3` with your number:

```powershell
cd C:\fwflash
.\New-FwFlashStick.ps1 -IsoPath C:\iso\Win11_x64.iso -TargetDiskNumber 3 -WhatIf
```

It asks for no password under `-WhatIf`. **Go:** it prints, in order,

1. `Templates rendered and validated ...`
2. the **TARGET DISK** block (number, model, serial, size, partitions) – confirm it is your SSD,
3. `Image: Windows 11 Pro (index N) from install.wim`,
4. a series of `What if:` lines (re-read by UniqueId + Clear-Disk, GPT layout, Expand-WindowsImage, bcdboot, offline registry tweaks,
   unattend/firstlogon, BUILDINFO),
5. a summary saying *WhatIf - all checks passed, nothing was written*.

Then verify nothing changed: `Get-Disk -Number 3 | Get-Partition` is the same as before, and no `fwflash-*` folder is left in `$env:TEMP`.

Also try the guards (all must **fail with a clear message**, which is the pass condition):

```powershell
.\New-FwFlashStick.ps1 -IsoPath C:\iso\Win11_x64.iso -TargetDiskNumber 0 -WhatIf     # your system disk -> refused
.\New-FwFlashStick.ps1 -IsoPath C:\iso\Win11_x64.iso -TargetDiskNumber 3 -WhatIf -Edition 'Windows 11 Nope'   # lists real editions
```

**No-go:** the system disk is not refused, or `-WhatIf` changed anything. Stop and send me the output.

---

## Stage 3 – VHDX build and Hyper-V boot test (no real disk involved)

This is the best test of the unattend/first-logon logic and the image/boot files, because a VM can be restarted
and inspected without risk.

### 3.1 Enable Hyper-V (once)

```powershell
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All
```

Reboot when asked. After the reboot confirm `Get-VMSwitch -Name 'Default Switch'` exists.
(Without Hyper-V `Test-FwFlashVhdx.ps1` prints `SKIPPED` and exits 0; you can still build a VHDX with the builder.)

> You can also run this stage from GitHub: *Actions → boot-test → Run workflow* on a self-hosted runner on this PC (setup in [CI.md](CI.md)).

### 3.2 Run the integration test

```powershell
cd C:\fwflash
.\Test-FwFlashVhdx.ps1 -IsoPath C:\iso\Win11_x64.iso -KeepVm
```

`-KeepVm` keeps the VM and VHDX so you can look at them if something fails (delete them yourself later).
It builds a VHDX, creates a Gen2 VM (4 GB, Secure Boot template `MicrosoftWindows`), boots it and waits up to 30 minutes for
`C:\Setup\ip.txt`. Watch the VM at any time: `vmconnect localhost fwflash-test-<timestamp>`.

First boot normally takes 5–15 minutes (specialize, OOBE, first logon, script).

**Go:** the final table is all `PASS`:

| Check | Meaning |
|---|---|
| `C:\Setup\ip.txt appears within timeout` | the unattended install completed and the startup script ran |
| first-logon script completed | `firstlogon.done` exists |
| RDP enabled / NLA required | registry values |
| RDP firewall rules ... / RemoteAddress = LocalSubnet + 100.64.0.0/10 | Windows reports the CIDR as `100.64.0.0/255.192.0.0`; the test accepts both |
| `wuauserv` disabled | Windows may re-enable it later; at this point it should be Disabled |
| hibernate off | |
| startup task present (boot trigger, SYSTEM) | |

With Tailscale (optional, repeat later): add
`-TailscaleMsiPath C:\fwflash\payload\tailscale-setup-amd64.msi -TailscaleAuthKey (Read-Host -AsSecureString)` – the VM then
also needs internet via the Default Switch, and the node appears in the admin console.

**If `ip.txt` never appears:**

1. `vmconnect localhost <vm>`: do you see OOBE pages (language, account, network)? → the answer file was not processed; see
   the troubleshooting table in the README. Note which page.
2. Do you see the logon screen or a desktop? Re-run the test with a password you know, so you can log in to the kept VM:
   `.\Test-FwFlashVhdx.ps1 -IsoPath C:\iso\Win11_x64.iso -KeepVm -AdminPassword (Read-Host -AsSecureString)` (user `fwadmin`).
3. Inside the VM read `C:\Setup\firstlogon.log`, `C:\Setup\startup.log`, `C:\Windows\Panther\setupact.log` and `setuperr.log`.
4. Does it fail before Windows starts (no boot device, boot loop)? → boot-file problem, send me the VM's **Firmware** boot messages
   and the builder output.

**No-go:** any `FAIL` or no boot. Send me the result table plus the logs (these three logs contain no secrets; **do not send
`firstlogon.ps1`, `fwflash.config.json` or `unattend.xml`**).

Cleanup if you kept the VM:

```powershell
Stop-VM fwflash-test-* -TurnOff -Force; Remove-VM fwflash-test-* -Force
Remove-Item "$env:TEMP\fwflash-vhdx-test" -Recurse -Force
```

---

## Stage 4 – Build the real stick

Only after stages 1–3 are green (stage 3 can be skipped without Hyper-V, at higher risk).

1. Re-run the identification in **2.1** – disk numbers change when devices are plugged/unplugged. Confirm model and serial.
2. Build (admin password: ≥ 8 characters, you will type it twice; remember it, it is what you log in with):

```powershell
cd C:\fwflash
.\New-FwFlashStick.ps1 -IsoPath C:\iso\Win11_x64.iso -TargetDiskNumber 3
```

   With Tailscale/payload add `-TailscaleMsiPath … -TailscaleAuthKey (Read-Host -AsSecureString) -PayloadDir C:\fwflash\payload\diskmaster -NtfyTopic <long-random-topic>`.

3. The tool shows the target block and asks you to **type the serial number**. Type it exactly as shown (case-insensitive). Anything
   else aborts without changing anything.
4. Expected duration: partitioning seconds; `Expand-WindowsImage` 10–40 min on a decent USB SSD. **More than ~1 hour means the
   enclosure/port is too slow** to run Windows from comfortably – try another port or enclosure.
5. **Go:** it ends with the SUMMARY block (layout `ESP … | MSR 128 MB | Windows X:`), and `BUILDINFO.txt` exists:

```powershell
Get-Disk -Number 3 | Get-Partition | Format-Table PartitionNumber, Type, @{n='GB';e={[math]::Round($_.Size/1GB,2)}}
```

   The partition drive letters are released at the end, so Explorer will not show the stick; that is expected.
   Note any `WARNING:` – e.g. *"reports itself as REMOVABLE media"* is only informational (it still boots; Store/Reset may be unavailable).

**No-go:** an error. Copy the full error text (secrets are masked automatically) – the disk can safely be re-built by simply re-running.

### Rufus alternative (only if stage 4 fails)

README, path B. Then `-PostProcessOnly -WindowsDriveLetter X` (the drive letter of Rufus' big NTFS partition, which you can see in Explorer).

---

## Stage 5 – First boot

You have two options. Prefer **B** if you have the ProDesk.

### A. On this same Windows 11 PC (convenient, but read the cautions)

This boots the stick on your daily machine. The stick brings internal disks **online read/write**, so:

* Do a *full* shutdown first so Fast Startup/hibernation cannot leave the internal NTFS volume in a "dirty" hibernated state:
  `shutdown /s /full /t 0`.
* If your internal drive is BitLocker-protected, have the recovery key at hand
  (`manage-bde -protectors -get C:` **before** you start; store the key somewhere that is not this PC). Do **not** change
  Secure Boot/BIOS security settings; use the one-time boot menu (F12/Esc/F9, vendor-dependent) to pick the USB SSD.
* Nothing in the stick's scripts writes to the internal disk, but Windows may show it in Explorer. Do not click *Format*/*Initialize*.

### B. On the ProDesk 600 G4

* Easiest and safest first run: **remove the Proxmox NVMe** (or use a spare SSD), so nothing real is visible. Once it works, repeat with
  the Lexar NM620 installed – the stick will bring it online (which is the point), so make sure you have a backup.
* BIOS (F10): boot USB first, UEFI on / legacy off; see README for S5 Wake-on-LAN. Connect Ethernet (DHCP).
* Power on and **wait ~10–15 minutes** for first boot. There is no screen output you need to interact with.

### Find the machine

* LAN IP: your router's DHCP leases (hostname `FWFLASH`, MAC of the ProDesk NIC), or with `-NtfyTopic` the push on your phone
  (`ntfy` app / `https://ntfy.sh/<topic>`).
* Tailscale name `fwflash` (if configured).

If it never appears, shut it down, plug the stick into your PC and read the logs directly off it:

```powershell
Get-Disk -Number 3 | Get-Partition | Where-Object Type -eq Basic | Add-PartitionAccessPath -AssignDriveLetter   # note the letter, e.g. E:
Get-ChildItem E:\Setup
Get-Content E:\Setup\firstlogon.log, E:\Setup\startup.log -ErrorAction SilentlyContinue
Get-Content E:\Windows\Panther\setuperr.log -ErrorAction SilentlyContinue
```

(`ip.txt`, the two logs and the Panther logs are safe to share; `firstlogon.ps1`, `fwflash.config.json` and the unattend file are not.)

---

## Stage 6 – Verify over RDP, power-cycle

```powershell
mstsc /v:fwflash        # or /v:<LAN IP>;  user: fwadmin (or your -AdminUser), the password you typed in stage 4
```

Inside the session, in an elevated PowerShell:

```powershell
Get-Content C:\Setup\ip.txt                        # LAN IP, Tailscale IP, MAC, NVMe model + firmware
Get-Content C:\Setup\firstlogon.log | Select-String 'FAIL'   # expect no output
Get-Disk | Format-Table Number, FriendlyName, BusType, IsOffline, IsReadOnly, IsBoot    # NVMe present and IsOffline = False
manage-bde -status C:                              # expect "Fully Decrypted"
(Get-Service wuauserv).StartType                   # Disabled
Get-ScheduledTask FwFlash-Startup | Select-Object TaskName, State
Test-Path C:\Windows\Panther\unattend.xml          # False (removed)
```

Check RDP is restricted: from a machine **outside** the LAN/Tailscale (e.g. phone hotspot with a port forward – skip if you have no such setup) it must not
connect; from the LAN and from Tailscale it must.

**Power-cycle test** (this is exactly what the disk flash needs):

```powershell
shutdown /s /t 0
```

Wait until the machine is off, then start it with the power button, and from another LAN machine with a WoL tool using the MAC from `ip.txt`.
After boot: `fwflash` reachable again, `C:\Setup\ip.txt` has a new timestamp, the NVMe is online without you touching it.
If WoL does not work, check the BIOS *S5 Wake on LAN* setting and that the NIC LEDs stay on when the machine is off.

**Done criteria** (the original acceptance list): stick boots unattended; RDP/NLA works over LAN (and Tailscale, if configured);
`C:\Setup\ip.txt` present; internal NVMe visible and online; no BitLocker encryption; shutdown + WoL cycle works.

---

## Stage 7 – Cleanup

1. Tailscale admin console: **revoke the auth key** and delete the machine `fwflash`.
2. Wipe the stick (it holds the admin password and key in plaintext) – check the number first:

```powershell
Get-Disk | Format-Table Number, FriendlyName, BusType, @{n='SizeGB';e={[math]::Round($_.Size/1e9,1)}}
Clear-Disk -Number 3 -RemoveData -RemoveOEM -Confirm:$false
```

3. Delete test leftovers (`C:\vm`, `$env:TEMP\fwflash-vhdx-test`, the MSI/payload copies you do not need).
4. Restore the ProDesk BIOS boot order and reinstall the Proxmox NVMe if you removed it.

---

## Stage 8 – HP BIOS / firmware on the ProDesk (optional, risky)

Only after stages 5 and 6 worked on the ProDesk itself. This is the one stage that can brick hardware.

1. **Build PC:** `.\Get-HpFirmwarePayload.ps1 -OutputDir .\hp-fw` and build the stick with `-HpFirmwareDir .\hp-fw`
   (see the README section "HP firmware update"). Stop if the fetcher reports any mismatch.
2. **Before you start:** write down the F10 settings (boot order, VT-x/VT-d, S5 Wake on LAN, power-on after
   power loss); use a UPS or stable mains; keep a monitor and keyboard ready; know the Windows+B recovery steps.
3. **Report:** `fwupdate.ps1` (no mode) shows board `83EF`, installed vs offered BIOS and "Payload integrity: OK".
   Go / no-go: a different board ID or integrity failures mean stop.
4. **Gates:** `fwupdate.ps1 -Mode Flash -WhatIf` must print "Gates passed" and the exact command, and start nothing.
5. **Flash:** `fwupdate.ps1 -Mode Flash`, type the phrase. Expect exit code 3010 ("STAGED").
   Then `shutdown /r /t 5` and wait several minutes without touching power. The machine may restart more than once;
   the stick must stay first in the boot order.
6. **Verify:** reconnect and run `fwupdate.ps1 -Mode Verify`: it should say VERIFIED and list any BIOS settings that
   changed. Restore those in F10 setup. If it says NOT APPLIED the flash did not run: do not repeat blindly,
   send me `C:\Setup\fwupdate-logs\*` instead.
7. Save the output of `HpFirmwareUpdRec64.exe /?` from `C:\Setup\HpFirmware\bios\sp156656\` somewhere: it is HP's
   authoritative switch list and is what the research could not read.

## What to send me if something fails

* Which stage and step, the exact command, and the full console output (secrets are masked by the tool).
* Stage 1: names of failing tests. Stage 2: `Get-Disk -Number N | Format-List *`. Stage 3/5: the Hyper-V or on-stick logs listed above
  and what the screen showed.
* Never send `firstlogon.ps1`, `fwflash.config.json`, `unattend.xml`, the auth key or the password.
