# FWFLASH – scripted Windows USB stick for a headless NVMe firmware flash

Turns a Windows 10/11 ISO into a bootable USB stick (or a VHDX for testing) that boots on a
headless PC, configures itself without any console interaction and is then reachable by Remote
Desktop (NLA) over the LAN or Tailscale. A human then runs the vendor GUI (Lexar DiskMaster) over RDP.

Target in mind: HP ProDesk 600 G4 (UEFI, Secure Boot possible), one Lexar NM620 NVMe, normally
running Proxmox VE. Automating DiskMaster / flashing / anything on the Proxmox side is out of scope.

> **Status.** The code was written and unit/flow-tested with mocks on PowerShell 7 (Linux). Nothing
> that needs Windows (partitioning, DISM, `bcdboot`, VHDX, Hyper-V) has been executed yet.
> Run `Test-FwFlashVhdx.ps1` first (below) and treat the first real stick as a test.
> Windows To Go as a Microsoft feature was removed in Windows 10 2004; this builds the same layout
> Rufus builds and is **not supported by Microsoft** (details: [docs/RESEARCH.md](docs/RESEARCH.md)).

| File | Purpose |
|---|---|
| `New-FwFlashStick.ps1` | the builder |
| `Test-FwFlashVhdx.ps1` | optional Hyper-V integration test (skips if Hyper-V is missing) |
| `templates/unattend.xml`, `templates/firstlogon.ps1` | templates with `{{PLACEHOLDER}}`s |
| `tests/*.Tests.ps1` | Pester 5 tests |
| `docs/RESEARCH.md` | findings and sources behind the design |
| `Test-FwFlashImage.ps1` | offline verification of a built VHDX (layout, boot files, registry, rendered files) |
| `.github/workflows/ci.yml`, `docs/CI.md` | automated lint/test/build/release |

## Prerequisites

* Build PC: Windows 10/11 Pro x64, **elevated** Windows PowerShell 5.1 (or PowerShell 7), DISM and
  Storage modules (inbox), `bcdboot.exe`. No other modules (Pester 5 only for the tests).
* A Windows 10/11 x64 ISO containing `sources\install.wim` (preferred) or `install.esd`.
* **A USB SSD (or NVMe in a USB enclosure) on a direct USB 3 port.** Ordinary flash sticks are
  often far too slow to run Windows from; if the stick is flagged *removable*, Windows may also
  treat it as a "portable OS" (no Store, no Reset). It still boots.
* Optional: Tailscale MSI (download from <https://pkgs.tailscale.com/stable/#windows>; the
  builder checks its Authenticode signature), a Tailscale auth key, the DiskMaster ZIP and firmware
  file (`-PayloadDir`).
* Allow the script to run: `Set-ExecutionPolicy -Scope Process Bypass`.

## Safety rules (built in, not optional)

The builder touches a physical disk **only if all of these hold**: `BusType` is `USB`; not `IsBoot`;
not `IsSystem`; it does not host the running OS, the page file, the ISO, the payload/MSI or the temp
folder; size between 16 and 512 GB (decimal GB). `-Force` relaxes **only** the size window (8 GB
minimum, no maximum). A USB disk that reports another bus type is refused – this cannot be bypassed.

Before a wipe you see number, model, serial, size and partitions and must **type the serial number**
(skippable only with `-Confirm:$false`). The disk is re-read by `UniqueId` immediately before
`Clear-Disk`; any difference aborts. `-WhatIf` runs every check and prints every action but writes
nothing (the ISO is mounted read-only for the edition check and dismounted again).

Secrets (`-AdminPassword`, `-TailscaleAuthKey`) are `SecureString` only and are never printed or put in
`BUILDINFO.txt`. **The finished stick holds both in plaintext** (`C:\Setup\firstlogon.ps1`,
`C:\Setup\fwflash.config.json`) – see [Cleanup](#cleanup).

> **CI:** GitHub Actions lint, Pester (5.1 + pwsh), image build + offline verification and optional Hyper-V boot test, tagged releases: [docs/CI.md](docs/CI.md).
>
> **Step-by-step test plan for a Windows 11 PC + external USB SSD: [docs/TESTING.md](docs/TESTING.md).**

## Build (path A: this tool does everything)

Dry run first – changes nothing:

```powershell
Get-Disk | Format-Table Number, FriendlyName, BusType, Size, IsBoot, IsSystem
.\New-FwFlashStick.ps1 -IsoPath D:\Win11_25H2_English_x64.iso -TargetDiskNumber 3 -WhatIf
```

The real build (prompts for the admin password; asks you to type the disk serial):

```powershell
$ts = Read-Host -AsSecureString 'Tailscale auth key'
.\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -TargetDiskNumber 3 `
    -TailscaleAuthKey $ts -TailscaleMsiPath .\tailscale-setup-amd64.msi `
    -PayloadDir .\DiskMasterPayload -NtfyTopic my-secret-topic
```

Useful options: `-Edition 'Windows 11 Pro'` (exact name; the available ones are listed on mismatch),
`-ComputerName FWFLASH`, `-AdminUser fwadmin`, `-Locale en-US -InputLocale de-DE -TimeZone 'W. Europe Standard Time'`
(the UI language must exist in the image; a warning is printed otherwise), `-TailscaleHostname fwflash`.

Layout written: GPT with a 300 MB FAT32 EFI system partition (deliberately **unlabeled**), 128 MB MSR,
NTFS Windows partition. Then `Expand-WindowsImage`, host `bcdboot ... /f UEFI` (`/offline` when the host
supports it, never `/bootex` – 2023-CA boot files may not boot on a 2018 firmware), WinRE disabled, offline
registry tweaks (SAN policy 1 = internal disks online, BitLocker auto-encryption off), then the rendered
`\Windows\Panther\unattend.xml`, `\Setup\firstlogon.ps1`, optional `\Setup\tailscale.msi`,
`\Setup\DiskMaster\*` and `\Setup\BUILDINFO.txt`.

### VHDX (for testing)

```powershell
.\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -VhdxPath C:\vm\fwflash.vhdx -VhdxSizeGB 64
```

### Integration test in Hyper-V (optional)

```powershell
.\Test-FwFlashVhdx.ps1 -IsoPath D:\Win11.iso            # add -TailscaleAuthKey/-TailscaleMsiPath to test Tailscale too
```

Builds a VHDX, boots a Gen2 VM (Secure Boot `MicrosoftWindows`, 4 GB), waits up to 30 min for
`C:\Setup\ip.txt` through PowerShell Direct and checks RDP/NLA, firewall `RemoteAddress`, `wuauserv`,
hibernate, the startup task and Tailscale. Use `-KeepVm` to keep the VM for debugging.

## Build (path B: Rufus "Windows To Go" + `-PostProcessOnly`)

Fallback if you prefer Rufus for imaging, or if path A fails on your hardware/ISO. Rufus (v4.x) settings:

1. Device: the USB SSD. Boot selection: the ISO. **Image option: Windows To Go.**
2. Partition scheme **GPT**, target system **UEFI (non CSM)**, file system NTFS.
3. In the *Windows User Experience* dialog **untick everything** – in particular
   **"Prevent Windows To Go from accessing internal disks"** (it would hide the NVMe), and leave
   **"Use 'Windows CA 2023' signed bootloaders"** unticked for the ProDesk. (Rufus' own local account
   has an empty password, which would block RDP – this tool replaces that.)
4. Let Rufus finish, note the **drive letter of the big NTFS partition**, then:

```powershell
.\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -PostProcessOnly -WindowsDriveLetter E `
    -TailscaleAuthKey $ts -TailscaleMsiPath .\tailscale-setup-amd64.msi
```

`-PostProcessOnly` applies the same safety checks to the disk behind `E:` (must be USB or a VHDX, not the
running system), sets the offline registry values (this also reverts SAN policy 4 if the Rufus box was left
ticked) and injects the rendered files. It does **not** touch the partitions or boot files. `-Edition` is
only recorded in `BUILDINFO.txt`, not verified.

## HP ProDesk 600 G4 – BIOS (F10)

* **Boot order:** USB drive first; UEFI boot on, legacy/CSM off. Secure Boot may stay on (the stock
  Microsoft-signed boot manager is used). If the stick does not boot with Secure Boot on, turn it off to
  narrow the problem down.
* **Wake-on-LAN from power-off (S5):** enable *S5 Wake on LAN* (on HP business BIOSes typically under
  *Advanced → Power-On Options*; the label can differ by BIOS version), and keep the NIC linked.
  The first-logon script also enables magic-packet wake in the Windows driver, best effort, and turns
  Fast Startup off so a shutdown is a real power-off.
* Disable *Fast Boot*, and consider *After Power Loss → Power On* for a headless box.
* With only the NVMe installed besides the stick, nothing else is needed. Take a backup first: a firmware
  flash can fail.

## Using it

1. Put the stick into the ProDesk, boot. First boot (specialize + OOBE + first-logon) takes several minutes.
2. Find the machine: `C:\Setup\ip.txt` is regenerated at every boot with LAN IP, Tailscale IP, MAC and
   the NVMe firmware version; with `-NtfyTopic` the same text is pushed to `ntfy.sh/<topic>`
   (**anyone who knows the topic can read it – use a long random one**), or look at your DHCP leases.
3. Connect (NLA, user `fwadmin` or your `-AdminUser`):

```powershell
mstsc /v:fwflash          # Tailscale MagicDNS name (or the LAN IP / FWFLASH if name resolution works)
```

RDP is only reachable from the local subnet and `100.64.0.0/10` (Tailscale).

4. Run DiskMaster; put the firmware file into its `updatefile` folder (both are in `C:\Setup\DiskMaster\` if you used `-PayloadDir`).
5. **Power-cycle the disk after the flash** – a restart is not enough, shut down completely:

```powershell
shutdown /s /t 0
```

then power on with the power button or a Wake-on-LAN magic packet to the MAC from `ip.txt`
(e.g. from another machine on the same LAN; WoL does not travel through Tailscale by itself). The
startup task runs on every boot, brings the internal disks online again and re-joins Tailscale if needed.

## What the first-logon script configures

RDP + NLA; RDP firewall rules (all rules of the *Remote Desktop* group, language independent) limited to
`LocalSubnet` and `100.64.0.0/10`; network profile Private; no sleep/hibernate/Fast Startup; Windows
Update blocked (`NoAutoUpdate`, `wuauserv` and `UsoSvc` disabled – Windows may re-enable services over time);
internal disks online (`Set-StorageSetting -NewDiskPolicy OnlineAll` **plus** explicit `Set-Disk -IsOffline $false`,
because the policy only affects disks not seen before); Wake-on-LAN; silent Tailscale MSI install
(`TS_UNATTENDEDMODE=always TS_ALLOWINCOMINGCONNECTIONS=always TS_INSTALLUPDATES=never TS_NOLAUNCH=yes`); a SYSTEM
startup task `FwFlash-Startup`; removal of `C:\Windows\Panther\unattend.xml`. Logs: `C:\Setup\firstlogon.log`,
`C:\Setup\startup.log` (neither contains secrets).

The templates were reconstructed (the originals were not in the repo); what was fixed or added, and why, is in [docs/CHANGES.md](docs/CHANGES.md).

## Cleanup

The stick contains the admin password and the Tailscale key in plaintext. When done:

1. **Revoke the Tailscale auth key** and remove the machine `fwflash` in the Tailscale admin console.
   Prefer a short-expiry, tagged key generated just for this stick.
2. **Wipe the stick** (double-check the number!):

```powershell
Get-Disk | Format-Table Number, FriendlyName, BusType, Size
Clear-Disk -Number 3 -RemoveData -RemoveOEM -Confirm:$false
```

   (or `diskpart` → `select disk 3` → `clean all`). Delete the build PC's copies of the MSI/payload if they are no longer needed.
3. Re-enable Proxmox boot: remove the stick, restore the BIOS boot order.

## Troubleshooting

| Symptom | Check |
|---|---|
| Builder refuses the disk | Read the listed reasons. USB-SSD enclosures that report a bus type other than `USB` are refused on purpose; check `Get-Disk \| ft Number, BusType`. Use a different enclosure or path B with a stick that reports `USB`. |
| Stick does not boot | Boot menu (F9) → pick the *UEFI* entry; try Secure Boot off; use a USB 3 port directly; try a USB SSD instead of a flash stick. |
| Boots but OOBE pages appear | Setup did not read the answer file: look at `C:\Windows\Panther\setupact.log` / `setuperr.log`. Wrong `-Locale` for the image is the usual cause. Microsoft does not document this combination for 24H2/25H2 Pro, so a changed page is possible. |
| No `C:\Setup\ip.txt` | Console/RDP is not available yet – check the DHCP leases for MAC/hostname `FWFLASH`; once connected read `C:\Setup\firstlogon.log`. |
| RDP refused | Connecting from outside LocalSubnet/Tailscale is blocked on purpose; the account must have a non-blank password (this tool enforces ≥ 8 characters). |
| Tailscale not connected | `C:\Setup\startup.log`; `& "$env:ProgramFiles\Tailscale\tailscale.exe" status`. A used one-off key cannot register a *new* node; Tailscale issue #16849 (nodes logged out after reboot) is still open upstream. |
| NVMe not visible in DiskMaster | `Get-Disk`; run `Get-Disk \| Where IsOffline \| Set-Disk -IsOffline $false`. Check `startup.log`. |
| Windows Update came back | Windows can re-enable services; re-run the `wuauserv` lines of `firstlogon.ps1`. |

## Tests

```powershell
Invoke-Pester ./tests          # Pester 5; no real disk is ever touched (everything is mocked)
```

The flow tests run the builder against mocked Storage/DISM cmdlets (the `Test-Prerequisite` call is
removed from a temporary copy). Everything environment-specific is only covered by the VHDX test.
