# Research: DISM + bcdboot Windows 10/11 USB/VHDX builder (headless, HP ProDesk 600 G4)

Research date: 2026-11-22. Method: Microsoft Learn pages, Rufus source read directly from
`raw.githubusercontent.com/pbatard/rufus/master` (wue.c, format.c, drive.c, rufus.c, rufus.h,
res/loc/rufus.loc, wiki Usage-Notes/FAQ), Tailscale docs plus Tailscale source (`cmd/tailscale/cli/up.go`,
`ipn/ipnlocal/local.go`, `util/syspolicy/pkey/pkey.go`), Tailscale GitHub issues, and the
`cschneegans/unattend-generator` source (last commit 2026-11-20).

Nothing here was executed on Windows. No boot test of any image was possible from this environment.
"Verified" means verified in a document or in source code; "inferred" means reasoned from verified facts;
"unverified" means a claim from a secondary source or a gap.

Version anchors: Rufus latest release is **v4.16 (published 2026-11-17)**; the source read is `master` on
2026-11-22 (may be slightly ahead of the tag). Tailscale stable is **1.104.7** (MSI Last-Modified
2026-11-12). Windows 11 current feature releases are 24H2 and 25H2 (shared 26100-servicing branch; 25H2 ISO
reports build 26200).

---

## Summary table

| # | Item | Verdict | What the tool implements |
|---|------|---------|--------------------------|
| 1 | Booting a DISM-applied Windows from USB | **Contradicts the "needs Rufus" assumption.** Rufus's Windows To Go (WTG) path is itself just "apply WIM + bcdboot + `recoveryenabled no` (+ optional SAN policy) + unattend in `Windows\Panther`". It does not set `PortableOperatingSystem`, inject drivers or edit the registry. A plain DISM+bcdboot build replicates it exactly. Reliability depends on the *drive* (random-I/O speed, direct USB 3 port), not on a hidden Rufus trick. WTG as a Microsoft feature was **removed in Windows 10 2004** (deprecated in 1903); it still works unofficially. | GPT disk: ESP 260 MB FAT32 (no label, first) + MSR 128 MB + NTFS; `Expand-WindowsImage`; host `bcdboot X:\Windows /f UEFI /s ESP /offline`; `bcdedit ... recoveryenabled no`; unattend to `Windows\Panther\unattend.xml`. Warn about slow media. |
| 2 | Internal disk visibility | Documented mechanism is **SAN policy 4 (OfflineInternal)**, written by `dism /Apply-Unattend` (offlineServicing) or the registry value `Partmgr\Parameters\SanPolicy`. A DISM-only image has the client default (1, OnlineAll) so internal SATA and NVMe disks come **online**. Whether `PortableOperatingSystem=1` forces offline is **not documented** (unverified). | Do not apply SAN 4. Set `SanPolicy=1` explicitly offline (harmless) and add a first-logon `Get-Disk | Where IsOffline | Set-Disk -IsOffline $false -IsReadOnly $false`. |
| 3 | Auto BitLocker / device encryption | Microsoft docs: needs TPM + Secure Boot (Modern Standby/HSTI/DMA requirement **removed in 24H2**); fully "protected" only after Microsoft-account / Entra sign-in; Microsoft's two pages disagree on whether local-account-only devices get encrypted (clear key) or not. Does not encrypt external/USB (removable) drives. `PreventDeviceEncryption` is **still documented and honoured** (the "ignored in 24H2" note applies to the DMA `AllowedBuses` key, not this). Rufus's WTG dialog has **no** BitLocker option. | Offline: `HKLM\SYSTEM\ControlSet001\Control\BitLocker\PreventDeviceEncryption = 1 (DWORD)` plus unattend component `Microsoft-Windows-SecureStartup-FilterDriver/PreventDeviceEncryption=true`. |
| 4 | Fully skipping OOBE with unattend | Yes in principle: `UserAccounts/LocalAccounts` skips the account page "in all versions of Windows" (MS doc); `HideEULAPage`, `HideOnlineAccountScreens`, `HideWirelessSetupInOOBE`, `ProtectYourPC=3`, locale settings in `oobeSystem` cover the rest; `SkipMachineOOBE` must not be used. `HideLocalAccountScreen` is Server-only. No official 24H2/25H2 confirmation exists, and the Pro "personal use vs work" page is an open question. Rufus's own WTG unattend does **not** do this (no AutoLogon, no HideOnlineAccountScreens). | Own `unattend.xml` (components listed in section 4) copied to `Windows\Panther\unattend.xml`; scripts written directly onto the offline image. |
| 5 | Tailscale MSI | Properties verified (list in section 5). `TS_HIDEUNATTENDED` and `TS_AUTHKEY` do **not exist**. Unattended mode **is required** on Windows for a pre-login/headless node. MSI URL pattern verified; `?mode=json` verified. | `msiexec /i tailscale-setup-<ver>-amd64.msi /qn /norestart TS_UNATTENDEDMODE=always TS_ALLOWINCOMINGCONNECTIONS=always TS_NOLAUNCH=1 TS_INSTALLUPDATES=always`, then `tailscale up --unattended --auth-key=file:... --hostname=...` at first logon, guarded by a status check. |

Cross-cutting findings that matter to the design:

* **RDP will not work with the blank password that Rufus uses** for its local account. Windows default policy
  "Accounts: Limit local account use of blank passwords to console logon only" is Enabled (verified). The tool
  must set a non-blank password.
* **Windows 11 24H2+ has no `wmic` and no PowerShell 2.0** (Microsoft removed-features page). First-logon scripts
  must use PowerShell 5.1 cmdlets/CIM only.
* **Secure Boot / certificate trap:** recent `bcdboot` (Windows 11 24H2/25H2 build >= 26100.8037) supports
  `/offline` and `/bootex`. Without care, a patched host can place 2023-CA-signed boot files on the stick.
  The ProDesk 600 G4 is a 2018 machine; its firmware almost certainly lacks the Windows UEFI CA 2023 in DB
  (inference). Use `/offline` **without** `/bootex` (exactly what Rufus does by default).

---

## 1. Booting a DISM-applied Windows from USB (WTG, BCD, partitioning, Rufus's steps)

### Findings

**Status of Windows To Go (verified):**
* Learn "Windows To Go feature overview": "*Windows To Go is removed in Windows 10, version 2004 and later
  operating systems. The feature does not support feature updates and therefore does not enable you to stay
  current. It also requires a specific type of USB that is no longer supported by many OEMs.*" Page `ms.date`
  2022-10-28 (archived).
* Learn "Features and functionality removed in Windows client" (ms.date 2026-08-25), row: "*Windows To Go -
  Windows To Go was announced as deprecated in Windows 10, version 1903 and is removed in this release. -
  Support removed: 2004*".
* Officially it was only for Windows 10 Enterprise/Education on *certified* USB drives (IronKey Workspace
  W300/W500/W700, Kingston DT Workspace, Super Talent Express RC4/RC8, WD My Passport Enterprise); "*Using a USB
  drive that has not been certified is not supported.*" There is no Microsoft WTG creator on Windows 11. A
  Microsoft Tech Community thread (surfaced by search, not fetched) describes it as officially deprecated but
  technically still possible. So everything below is **unsupported by Microsoft**; it works because the
  Windows image format and boot path are the same as for an internal disk.

**Microsoft's own manual WTG provisioning (verified, "Deploy Windows To Go in your organization", ms.date
2022-11-23, archived):**
* Partitioning (PowerShell variant): `Initialize-Disk -PartitionStyle MBR`; 350 MB active FAT32 system
  partition + NTFS OS partition; `Set-Partition -NoDefaultDriveLetter $TRUE` on the OS partition (so the stick's
  volumes do not auto-mount in a host Windows). MBR is chosen "*to allow Windows To Go to boot from UEFI and
  legacy systems*" (WTG FAQ).
* `dism.exe /apply-image /imagefile:...wim /index:1 /applydir:W:\`
* `W:\Windows\System32\bcdboot.exe W:\Windows /f ALL /s S:`
* SAN policy 4 via `san_policy.xml` (offlineServicing, component `Microsoft-Windows-PartitionManager`,
  `<SanPolicy>4</SanPolicy>`) applied with `Dism.exe /Image:W:\ /Apply-Unattend:W:\san_policy.xml`
* Unattend with `Microsoft-Windows-WinRE-RecoveryAgent/UninstallWindowsRE=true` copied to
  `W:\Windows\System32\sysprep\unattend.xml` (Rufus instead uses `bcdedit ... recoveryenabled no`).
* Note in the doc: use the deployment tools of the same Windows version as the image.
* **No `PortableOperatingSystem` BCD element or registry value is set anywhere in the procedure.**

**PortableOperatingSystem (partially verified):**
* It is a registry value `HKLM\SYSTEM\CurrentControlSet\Control\PortableOperatingSystem` (DWORD). Learn KB2778881
  ("Windows 8 incorrectly reported as WTG", ms.date 2026-02-12): "*Locate ... `HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control`
  ... PortableOperatingSystem Dword ... Change the value data to 0 (The default value is 1)*" and, as a way to
  check, "*ensure the Hard Drive the OS is installed to isn't seen as a Removable Drive, which may indicate to
  the OS that it's running in a Windows To Go scenario.*" Symptoms when set wrongly: Refresh/Reset fails ("*Your PC
  can't be refreshed because it's running Windows To Go*"), "*Microsoft Store isn't available on Windows To Go
  Workspaces*", WTG control panel unavailable.
* WTG FAQ: `Win32_OperatingSystem.PortableOperatingSystem` "*is true ... when the operating system was booted
  from an external USB device*".
* **Not documented (unverified):** what sets the value (almost certainly winload/kernel based on the boot device
  being flagged removable - inferred from the KB's removable-drive remark). No BCD element named
  `portableos` was found in the BCDEdit reference or `bcdedit /set` docs. Rufus source has **zero** occurrences
  of `PortableOperatingSystem`/`portableos` (grep over wue.c, format.c, vhd.c, drive.c, rufus.c, rufus.h).
  Consequence: a removable-flagged USB flash drive will probably boot as a "portable OS" (Store/Reset
  limitations) with *any* build method including Rufus; a USB SSD that reports as fixed will not.
* Windows To Go drives got `NODEFAULTDRIVELETTER` and the `SanPolicy=4` registry value - the latter is why
  forum posts see both `SanPolicy=4` and `PortableOperatingSystem=1` together (anecdotal).

**Every step Rufus performs in its WTG path (verified in source; Rufus master 2026-11-22):**
Files: `format.c: FormatThread()`, `drive.c: CreatePartition()`, `wue.c: SetupWinToGo(), CreateUnattendXml(),
ApplyWindowsCustomization()`, `rufus.c: BootCheck()`.

1. **Preconditions** (`rufus.c` ~1602-1700): file system must be NTFS; if media is not FIXED and target is
   UEFI+GPT and the *host* build < 15000, refuse (needs 2 mounted partitions on removable media; supported since
   Windows 10 1703). Index of the install image is chosen (`SetWinToGoIndex`); if image build < 15000 and media is
   REMOVABLE, warn "Windows will most likely freeze during boot". For 1809 images (build 17763) a notice about the
   `WppRecorder.sys` BSOD bug is shown (Rufus wiki FAQ: BSOD `DRIVER UNLOADED WITHOUT CANCELLING OPERATION` on
   USB-accessed media; irrelevant for 24H2/25H2).
2. **Partition layout** (`format.c` L1478: `XP_ESP | XP_MSR` when WTG + UEFI + GPT; `drive.c` ~2340-2420):
   * 1 MB leading offset; **ESP first** (`esp_size = 260 MB`, name "EFI System Partition") when media is FIXED or
     host build > 15000, otherwise ESP last;
   * **MSR 128 MB** ("Microsoft Reserved Partition") - Rufus wiki: "*Microsoft requires every GPT drive that
     Windows will run from to have an MSR*"; Learn "Windows and GPT FAQ": "*Every GPT disk must contain an MSR.
     The order of partitions on the disk should be ESP (if any), OEM (if any) and MSR followed by primary data
     partition(s)*", MSR is 32 MB on disks < 16 GB, otherwise 128 MB;
   * main NTFS "Main Data Partition" takes the rest.
   * For MBR/BIOS targets there is no ESP/MSR; `bcdboot` writes boot files to the main partition.
3. **Apply the image** with wimlib/Microsoft WIM API to the main volume (`WimApplyImage`) - the DISM equivalent.
4. **Format the ESP**: FAT32, cluster 1024 B (sector <= 1024) or 4096 B, **no volume label** ("*Boy do you NOT want
   to specify a label here, and spend HOURS figuring out why your EFI partition cannot boot*"), large-FAT32 path,
   then mount it. Rufus wiki: "*Windows To Go will not boot on GPT drives unless you installed BCD on a FAT
   formatted EFI system partition (which should be created without a label!)*" and notes a 4Kn drive needs a ~300 MB ESP.
5. **Create `ESP\EFI\Microsoft\Boot`** (bcdboot cannot create it, per Rufus comment) and run the *host's* bcdboot
   (not the target's: "the one from the drive produces problems (#558)"):
   `<Sysnative>\bcdboot.exe X:\Windows /v [/offline] [/bootex] /f UEFI|BIOS|ALL /s <ESP>`
   (`/offline` is added when the host bcdboot supports it; `/bootex` only if the option "Use 'Windows CA 2023' signed
   bootloaders" is ticked **and** `X:\Windows\Boot\EFI_EX` exists). `/f` is `ALL`/`BIOS` only if the ISO has BIOS bootmgr.
6. **Optional SAN policy**: if the "internal disks" option is ticked,
   `dism.exe /Image:X:\ /Apply-Unattend:"<generated xml>"` (applies only the offlineServicing section:
   `Microsoft-Windows-PartitionManager/SanPolicy = 4`). Rufus comment: crucial so that, e.g., a Windows 11 To Go boot
   does not silently upgrade ReFS 3.4 volumes to 3.7.
7. **Disable WinRE**: `bcdedit.exe /store <ESP>\EFI\Microsoft\Boot\BCD /set {default} recoveryenabled no`
   (comment: "as opposed to the technet guide above we use bcdedit rather than 'unattend.xml' to disable the
   recovery environment").
8. **Unattend** (only if at least one Windows User Experience box is ticked; with none ticked `CreateUnattendXml`
   returns NULL and nothing is written): create `X:\Windows\Panther` and copy the XML to
   `X:\Windows\Panther\unattend.xml` (`ApplyWindowsCustomization`, `UNATTEND_WINDOWS_TO_GO` branch).
9. Unmount ESP.

What Rufus does **not** do in WTG mode: set `PortableOperatingSystem`; edit the BCD beyond `recoveryenabled no`;
load/edit offline registry hives (the only offline change is the DISM-applied SAN policy); inject USB/storage
drivers; disable hibernation/pagefile/Fast Startup (except the optional Win11 "QoL" first-logon `HiberbootEnabled=0`);
offer the BitLocker option (see item 3); set AutoLogon; install anything.

**Rufus "Windows User Experience" dialog in WTG mode (verified, `rufus.c` ~1620-1670, `rufus.loc`):**
Title "Windows User Experience", prompt "Customize Windows installation?". Options offered for WTG, in order, with
exact current labels:
1. `Prevent Windows To Go from accessing internal disks` (MSG_332; tooltip: "You should leave this option enabled,
   unless you are okay with 'Windows To Go' accessing internal disks and silently performing irreversible file system
   upgrades.") - **ticked by default** (`UNATTEND_DEFAULT_SELECTION_MASK` includes it).
2. `Remove requirement for an online Microsoft account` (MSG_330; only if image build >= 22500; tooltip: network MUST be
   disconnected during installation) - default on. Implemented as `reg add HKLM\Software\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f`
   in a **specialize** RunSynchronous.
3. `Create a local account with username:` (MSG_333) - empty password, marked change-at-next-logon.
4. `Set regional options to the same values as this user's` (MSG_334).
5. `Disable data collection (Skip privacy questions)` (MSG_331) - `HideEULAPage=true`, `ProtectYourPC=3`.
6. Windows 11 only: `QoL improvements (Don't force Copilot, OneDrive, Outlook, Fast Startup, etc.)` (MSG_324).
7. Windows 11 build >= 26200 and bcdboot with `/offline`: `Use 'Windows CA 2023' signed bootloaders (Requires a
   compatible target PC)` (MSG_350).
8. Expert mode only: `Restrict Windows to S-Mode (INCOMPATIBLE with online account bypass)`.
(The option "Remove requirement for 4GB+ RAM, Secure Boot and TPM 2.0", "Disable BitLocker automatic device
encryption" (MSG_335) and silent-install flags only exist in the **installer** dialog, not in WTG.)

### Answer to "is plain DISM+bcdboot reliable on a normal USB flash drive / USB SSD?"

* **Mechanically yes** - it is what Rufus does (verified). Nothing in the Rufus path is unreproducible by
  `Expand-WindowsImage` + `bcdboot` + `bcdedit`.
* **Reliability is dominated by the media**, per Rufus FAQ: "*If your Windows To Go creation process takes more than
  20 minutes, then it means that the media you are trying to use is ill-suited to actually run Windows ... you will
  need to go purchase an SSD-based USB drive, that has a random access write speed ... that is actually high enough*".
  Microsoft: USB 3 port, direct (no hubs), "*recommend USB drives that are a minimum of 20 GB*"; "*External USB Hubs - Not
  supported*". A typical consumer flash stick is a poor choice; a USB SSD / NVMe-in-enclosure is the realistic target
  (a April-2026 third-party guide reports >3 h creation even with an NVMe enclosure - unverified timing).
* **USB boot-start drivers:** I found **no** Microsoft statement that USB mass-storage boot drivers must be injected
  or that special BCD/registry flags are required, and Rufus does neither (verified absence). The inbox Windows
  image boots from USB on WTG-certified hardware, so I infer no extra drivers are needed on a mainstream Intel xHCI
  platform like the ProDesk 600 G4. This is **inferred and untested**; the tool should be validated on the real
  machine (see open uncertainties).
* **FIXED vs REMOVABLE:** Rufus wiki: "*most USB HDD drivers have the FIXED attribute whereas most USB flash drives have
  the REMOVABLE attribute ... this is a hardware feature of the drive*". Since Windows 10 1703, Windows can mount
  several partitions on removable media, so ESP+MSR+NTFS on a removable stick works for 24H2/25H2 images (Rufus only
  blocks/warns for builds < 15000).
* **Partition layout choice:** Microsoft's manual WTG uses MBR + FAT32 active (+`/f ALL`) for BIOS+UEFI portability.
  Rufus uses GPT+ESP+MSR+NTFS for UEFI-only. For a UEFI HP ProDesk with Secure Boot, **GPT** is the right choice
  (Learn BitLocker doc and GPT FAQ: UEFI boot partition must be on GPT; "Windows does not support booting UEFI from
  MBR disks").
* Third-party confirmation (pureinfotech, 2026-04-14) that Rufus WTG with a Windows 11 Pro ISO works, with a caveat
  that Secure Boot may need to be disabled on some UEFI machines (unverified cause; plausible cause is the 2023 CA
  boot-file issue above or firmware-specific behaviour).
* `Expand-WindowsImage`: "*This cmdlet does not apply to virtual hard disk (VHD) files*" (as `-ImagePath`); applying to a
  mounted VHDX *volume* is fine. Parameters: `-ImagePath -Index|-Name -ApplyPath [-Verify] [-Compact] [-SupportEa] [-ScratchDirectory] [-LogPath]`.
  Rufus wiki: "*The Windows To Go option may not be available with all images, especially the ones created with the
  Windows 10 Media Creation Tool*" because MCT WIMs can be incompatible with the Microsoft WIM API (log line "This
  WIM version is NOT compatible with Windows To Go"). Whether `Expand-WindowsImage` accepts `install.esd` was **not
  verified** here; prefer ISO `install.wim`.

### Sources
* https://learn.microsoft.com/en-us/windows/deployment/planning/windows-to-go-overview (canonical: .../previous-versions/windows/it-pro/windows-10/deployment/windows-to-go/windows-to-go-overview)
* https://learn.microsoft.com/en-us/windows/deployment/planning/windows-to-go-frequently-asked-questions
* https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/deployment/windows-to-go/deploy-windows-to-go
* https://learn.microsoft.com/en-us/windows/whats-new/removed-features
* https://learn.microsoft.com/en-us/troubleshoot/windows-client/setup-upgrade-and-drivers/windows-8-incorrectly-reported-as-wtg-installation
* https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/windows-and-gpt-faq
* https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/bcdboot-command-line-options-techref-di
* https://learn.microsoft.com/en-us/powershell/module/dism/expand-windowsimage
* https://raw.githubusercontent.com/pbatard/rufus/master/src/wue.c , format.c , drive.c , rufus.c , rufus.h , https://raw.githubusercontent.com/pbatard/rufus/master/res/loc/rufus.loc
* https://github.com/pbatard/rufus/wiki/Usage-Notes (section "Windows To Go"), https://github.com/pbatard/rufus/wiki/FAQ
* https://pureinfotech.com/create-windows-to-go-rufus-windows-11-usb/ (third-party, 2026-04-14)

### Implementation (concrete, for the PowerShell builder)

```powershell
# Disk: GPT. Order matters: ESP, MSR, then Windows.
Clear-Disk -Number $n -RemoveData -RemoveOEM -Confirm:$false
Initialize-Disk -Number $n -PartitionStyle GPT
$esp = New-Partition -DiskNumber $n -Size 260MB -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'   # 300MB if 4Kn
Format-Volume -Partition $esp -FileSystem FAT32 -Confirm:$false          # NO -NewFileSystemLabel
New-Partition -DiskNumber $n -Size 128MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' | Out-Null  # MSR
$win = New-Partition -DiskNumber $n -UseMaximumSize -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
Format-Volume -Partition $win -FileSystem NTFS -NewFileSystemLabel 'Windows' -Confirm:$false
# Give both a temporary drive letter ($E: ESP, $W: Windows); do NOT leave letters on the stick afterwards if you
# want WTG-like behaviour: Set-Partition -NoDefaultDriveLetter $true on the OS partition (optional, MS does it).

Expand-WindowsImage -ImagePath $wim -Index $idx -ApplyPath 'W:\' -Verify     # run from PS 5.1 elevated

# bcdboot from the HOST. Prefer /offline when supported (host >= 26100.8037); never /bootex unless target firmware has the 2023 CA.
New-Item -ItemType Directory -Force 'E:\EFI\Microsoft\Boot' | Out-Null
bcdboot W:\Windows /f UEFI /s E: /v /offline        # fall back to without /offline on older hosts
bcdedit /store E:\EFI\Microsoft\Boot\BCD /set '{default}' recoveryenabled no
```

Detect `/offline` support by parsing `bcdboot /?` output for `/offline` (Rufus does the equivalent via `bcdboot_supports_ex`).
Verify afterwards: `E:\EFI\Boot\bootx64.efi` and `E:\EFI\Microsoft\Boot\BCD` exist (Learn: with `/s`, no NVRAM entry is
created, firmware relies on `\efi\boot\bootx64.efi`; **inferred** that bcdboot places that fallback file - check it and
copy `bootmgfw.efi` to it if absent). Copy unattend and scripts (sections 4/5) to `W:\Windows\Panther\unattend.xml` and
`W:\Windows\Setup\Scripts\`. Optionally `bcdedit /store ... /set {default} bootstatuspolicy ignoreallfailures` (**not** done by Rufus; not researched; skip unless needed).
For VHDX: create/attach VHDX, initialise GPT, same layout inside the VHDX, same apply, `bcdboot W:\Windows /s E: /f UEFI`
(VHDX is for Hyper-V test; native-boot-from-VHD of the *same* file needs a different BCD; not researched).

### Open uncertainties
* What exactly sets `PortableOperatingSystem` and what else it changes at runtime (unverified).
* Whether a given USB stick boots on the ProDesk 600 G4 with Secure Boot on/off (no test possible here).
* Whether `Expand-WindowsImage` handles `install.esd`; whether `bcdboot` always creates `\EFI\Boot\bootx64.efi` with `/s` (doc implies, not shown).
* Timing/performance of Windows 11 25H2 from USB flash (only anecdote).
* Microsoft's first-boot "Getting devices ready" respecialize behaviour is documented for WTG roaming; a stick used only on one PC should be unaffected (inferred).

---

## 2. SAN policy / internal disk visibility

### Findings
* **What it is (verified):** Learn `VDS_SAN_POLICY`: `VDS_SP_UNKNOWN=0`, `VDS_SP_ONLINE=0x1` ("All newly discovered
  disks are brought online and made read-write"), `VDS_SP_OFFLINE_SHARED=0x2`, `VDS_SP_OFFLINE=0x3` ("remain offline
  and read-only"), `VDS_SP_OFFLINE_INTERNAL=0x4` (undocumented text in that page). "*For a clean installation of
  Windows, the SAN policy determines whether a disk is online or offline after Windows is installed.*" Server 2016
  default is OFFLINE_SHARED; client default is Online.
* **Unattend setting (verified):** `Microsoft-Windows-PartitionManager / SanPolicy`. Learn page lists values 1
  ("Mounts all available storage devices. This is the default value."), 2 ("all ... except those on a shared bus ...
  SCSI, iSCSI, Fiber, and SAS"), 3 ("Does not mount storage devices"); the WinPE SAN page adds **4 = "Makes internal
  disks offline. All external disks and the boot disk are online."** **Valid configuration pass: `offlineServicing`
  only** (the doc says nothing about specialize/oobeSystem). Therefore putting `SanPolicy` in the first-boot
  `Windows\Panther\unattend.xml` does nothing; Microsoft's WTG procedure applies it with
  `Dism.exe /Image:W:\ /Apply-Unattend:<xml>` and Rufus does the same.
* **Registry (verified, Microsoft WTG sample script):** `reg load HKLM\PW-System W:\Windows\System32\config\SYSTEM`
  then `reg add HKLM\PW-System\ControlSet001\Services\Partmgr\Parameters /v SanPolicy /d 4 /t REG_DWORD /f`, then
  `reg unload`. (Offline hives have no `CurrentControlSet`; use `ControlSet001`.)
* **diskpart:** `san policy=onlineAll|offlineAll|offlineShared` (Learn `san`). **diskpart's syntax has no
  `offlineInternal`** (policy 4 can be set only via unattend/registry/`Set-StorageSetting`). It "*Sets the san policy for
  the currently booted operating system*", so it is a runtime tool.
* **PowerShell (verified):** `Set-StorageSetting -NewDiskPolicy OnlineAll|OfflineAll|OfflineInternal|OfflineShared`,
  with the important qualifier "*(only applies to disks that were not previously seen)*". `OfflineInternal` "*Leaves
  all newly attached disks, which are non-shared storage busses (such as ATA, SATA, USB) offline by default*". So
  once a disk has been seen and recorded offline, changing the policy does **not** bring it online; use
  `Set-Disk -Number N -IsOffline $false` (and `-IsReadOnly $false`, since offline-policy disks are "read-only by
  default" per the `san` doc) or `diskpart > online disk / attributes disk clear readonly`.
* **WTG behaviour (verified):** WTG FAQ: "*Windows To Go Creator and the recommended deployment steps for Windows To Go
  set SAN Policy 4 on Windows To Go drive. This policy prevents Windows from automatically mounting internal disk
  drives ... If you really need to access the files on the internal hard drive, you can use diskmgmt.msc to mount the
  internal drive.*" Overview page: "*internal hard disks on the host computer are offline by default when booted into a
  Windows To Go workspace.*"
* **Does PortableOperatingSystem=1 force offline internal disks?** **Not documented.** All Microsoft statements attribute
  the offline state to SAN policy 4 written by the provisioning steps. A DISM+bcdboot image without SAN 4 has the
  client default (policy 1), so internal disks should be online (inferred; not tested). Hasleo's WinToUSB page says the
  same for its WTG drives ("internal hard disks remain offline by default"), i.e. it is a property of how the drive was
  provisioned.
* **NVMe vs SATA:** Microsoft does not distinguish. The WinPE page defines internal vs external by container ID ("*If
  the device container ID of a disk is the same as the root container ID, the disk is internal*"). A PCIe NVMe M.2 SSD
  on the motherboard is internal under that rule, exactly like SATA, so policy 4 would hide NVMe too (**inferred**).
  Policy 2 (OfflineShared) only concerns shared buses (SCSI/iSCSI/FC/SAS) so it does not affect NVMe/SATA (doc lists these
  examples; NVMe is not listed - inferred).

### Sources
* https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/unattend/microsoft-windows-partitionmanager-sanpolicy
* https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/winpe-storage-area-network--san--policy
* https://learn.microsoft.com/en-us/windows/win32/api/vds/ne-vds-vds_san_policy
* https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/san
* https://learn.microsoft.com/en-us/powershell/module/storage/set-storagesetting
* https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/deployment/windows-to-go/deploy-windows-to-go (SAN + registry sample)
* https://learn.microsoft.com/en-us/windows/deployment/planning/windows-to-go-frequently-asked-questions
* Rufus `wue.c` (`SetupWinToGo`, `CreateUnattendXml`, `<SanPolicy>4</SanPolicy>`)
* https://easyuefi.com/wintousb/resource/online-internal-disk-in-windows-to-go.html (third party: manual Online via diskmgmt.msc)

### Implementation
Goal: internal disks (SATA and NVMe) visible and online at first boot, tolerant of the media being a removable stick.

1. **Primary (offline, deterministic):** do **not** apply policy 4. Defensive explicit set so a stray template/GPO cannot
   flip it:
   ```powershell
   reg load HKLM\TMPSYS W:\Windows\System32\config\SYSTEM
   reg add 'HKLM\TMPSYS\ControlSet001\Services\partmgr\Parameters' /v SanPolicy /t REG_DWORD /d 1 /f
   [gc]::Collect(); [gc]::WaitForPendingFinalizers()   # release handles or reg unload fails with "access denied"
   reg unload HKLM\TMPSYS
   ```
   (Registry path and value name verified from the Microsoft sample; whether `partmgr` vs `Partmgr` case matters: it does
   not, the registry is case-insensitive.)
2. **Fallback / belt-and-braces (first-logon script, runs elevated as the autologon admin):**
   ```powershell
   Set-StorageSetting -NewDiskPolicy OnlineAll
   Get-Disk | Where-Object { $_.IsOffline -and $_.BusType -in 'SATA','NVMe','SAS','RAID','ATA','SCSI' -and -not $_.IsBoot } |
       ForEach-Object { Set-Disk -Number $_.Number -IsReadOnly $false -ErrorAction SilentlyContinue; Set-Disk -Number $_.Number -IsOffline $false }
   ```
   Do not touch disks with `BusType -eq 'USB'` (the boot stick, other sticks). Log the before/after `Get-Disk` table.
3. Provide an opt-in switch (`-OfflineInternalDisks`) that applies Microsoft's documented SAN-4 file with
   `dism /Image:W:\ /Apply-Unattend:san_policy.xml` for users who want Rufus-like isolation. Only that single
   `offlineServicing` pass must be in the file passed to DISM (Rufus passes its whole generated file; DISM ignores the
   other passes).
4. If a stick was previously booted under policy 4, disks were "seen": the first-logon step 2 handles it.

### Open uncertainties
* Not tested whether the ProDesk's NVMe stays online with default policy under a removable-flagged boot device
  (no documented interaction with `PortableOperatingSystem`).
* The exact persistence store of per-disk offline state was not verified (not needed for the implementation).

---

## 3. Automatic BitLocker / device encryption (Windows 11 Pro 24H2/25H2)

### Findings (all verified in Learn unless marked)
* Learn "BitLocker device encryption" (ms.date 2026-11-03): "*Device encryption is available on all Windows versions ...
  Device encryption encrypts only the OS drive and fixed drives, it doesn't encrypt external/USB drives.*"
  "*Starting in Windows 11, version 24H2, the prerequisites of DMA and HSTI/Modern Standby are removed. As a result,
  more devices are eligible for automatic and manual device encryption.*"
* Learn "BitLocker drive encryption in Windows 11 for OEMs" (updated 2025-08-12): auto-DE is enabled when the device has a
  **TPM 1.2 or 2.0**, **UEFI Secure Boot** and Platform Secure Boot enabled (Modern Standby/HSTI and un-allowed-DMA
  requirements "removed since Windows 11 24H2"), plus 250 MB free on the system partition. Encryption "*starts during
  Out-of-box (OOBE) experience. However, protection is enabled (armed) only after users sign in with a Microsoft Account
  or an Azure Active Directory account ... BitLocker automatic device encryption is not enabled with local accounts, in
  which case BitLocker can be manually enabled using the BitLocker Control Panel.*"
* **The two Microsoft pages are not consistent about local accounts:** the security page says for a non-domain,
  non-Entra device "*a Microsoft account with administrative privileges ... is required. When the administrator uses a
  Microsoft account to sign in, the clear key is removed ... If a device uses only local accounts, then it remains
  unprotected even though the data is encrypted*", i.e. encryption may start with a clear key (like suspended BitLocker)
  and never arm. Windows Latest (2024-08-11, third party) and WindowsForum summaries say local-account setups are not
  auto-encrypted. Treat behaviour on a local-account-only unattended install as **unverified**; prevent it explicitly.
* **Home vs Pro:** Microsoft says device encryption is "available on all Windows versions"; BitLocker *management*/manual
  enablement needs Pro/Enterprise/Education (Learn edition table). The claim that 24H2 auto-encrypts "Home and Pro on clean
  installs but not on upgrades" and that Home needs a UEFI flag comes from third-party sources (Windows Latest) -
  **unverified**. Pro is in scope either way.
* **Clean install vs DISM-applied image:** Microsoft: "*When a clean installation of Windows is completed and the
  out-of-box experience is finished, the device is prepared for first use. As part of this preparation, device
  encryption is initialized on the OS drive and fixed data drives ...*" A DISM-applied install.wim runs specialize+OOBE,
  so it is treated as a clean install (inferred).
* **USB / WTG-style boot:** documented: device encryption skips external/USB drives; WTG "*Trusted Platform Module (TPM) is
  not used*" and uses a pre-boot password instead (WTG overview). Therefore a *removable-flagged* USB OS drive is unlikely
  to be auto-encrypted; a USB SSD flagged FIXED on a Secure-Boot TPM machine **could** be (no documentation of the
  combination - **unverified**). A TPM-bound clear-key volume on a stick would also become a headache if moved to another PC.
* **Prevent (verified):** Learn: "*you can prevent the automatic device encryption process by changing the following
  registry setting: `HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\BitLocker` / `PreventDeviceEncryption` / REG_DWORD /
  `0x1`*". OEM page: "*To disable BitLocker automatic device encryption, you can use an Unattend file and set
  PreventDeviceEncryption to True. Alternately, you can update the ...\Control\BitLocker registry key: Value:
  PreventDeviceEncryption equal to True (1). We do not recommend setting this registry key on devices with Recall feature.*"
  The sentence "*this registry key is ignored starting from Windows 11 24H2*" on that page refers to
  `...\Control\DmaSecurity\AllowedBuses`, **not** to PreventDeviceEncryption (read in context).
* **Unattend setting (verified):** component `Microsoft-Windows-SecureStartup-FilterDriver`, element
  `PreventDeviceEncryption` (true/false, default false). Valid passes: **offlineServicing, specialize, auditSystem,
  oobeSystem**. The Learn page itself says "*These settings only apply to Windows 8*" (stale text); Rufus still writes it
  in oobeSystem (plus `Microsoft-Windows-EnhancedStorage-Adm/TCGSecurityActivationDisabled=1`) for Windows 11 installs, and
  the unattend-generator writes the registry value from a specialize script
  (`reg.exe add "HKLM\SYSTEM\CurrentControlSet\Control\BitLocker" /v "PreventDeviceEncryption" /t REG_DWORD /d 1 /f`).
  Best evidence that it still works on 24H2/25H2: both actively maintained tools (Rufus 4.16, 2026-11-17; generator
  2026-11-20) keep using it - not a Microsoft guarantee.
* Rufus's **WTG dialog does not expose** "Disable BitLocker automatic device encryption" (MSG_335 only in the installer
  dialog; verified in `rufus.c`), so a Rufus WTG drive has no BitLocker prevention.

### Sources
* https://learn.microsoft.com/en-us/windows/security/operating-system-security/data-protection/bitlocker/ (index)
* https://learn.microsoft.com/en-us/windows-hardware/design/device-experiences/oem-bitlocker
* https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/unattend/microsoft-windows-securestartup-filterdriver-preventdeviceencryption
* https://learn.microsoft.com/en-us/windows/deployment/planning/windows-to-go-overview
* https://www.windowslatest.com/2024/08/11/windows-11-24h2-reduces-bitlocker-eligibility-turns-on-automatic-encryption-for-more-pcs/ (third party)
* Rufus `wue.c` (`UNATTEND_DISABLE_BITLOCKER` block), `rufus.c` (WTG option list); unattend-generator `modifier/Optimizations.cs`

### Implementation
Apply **both** layers so either failing is not fatal:
```powershell
# (a) Offline registry (before first boot)
reg load HKLM\TMPSYS W:\Windows\System32\config\SYSTEM
reg add 'HKLM\TMPSYS\ControlSet001\Control\BitLocker' /v PreventDeviceEncryption /t REG_DWORD /d 1 /f   # key created if absent
[gc]::Collect(); [gc]::WaitForPendingFinalizers(); reg unload HKLM\TMPSYS
```
```xml
<!-- (b) unattend, oobeSystem (specialize also valid) -->
<component name="Microsoft-Windows-SecureStartup-FilterDriver" processorArchitecture="amd64"
           publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"
           xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State"
           xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <PreventDeviceEncryption>true</PreventDeviceEncryption>
</component>
```
Verification at first logon / in the tool log: `manage-bde -status C:` (expect "Fully Decrypted"; `Conversion Status`),
`msinfo32` "Device Encryption Support". If ever needed after the fact: `manage-bde -off C:` / `Disable-BitLocker`.

### Open uncertainties
* Whether a local-account-only unattended 25H2 Pro install on a USB SSD would actually start encrypting (docs conflict).
* Whether `ControlSet001\Control\BitLocker` is read at first boot before OOBE finishes (the Microsoft docs and Rufus/generator
  usage imply yes; not tested).
* Any 25H2-specific change after the Nov-2026 docs snapshot.

---

## 4. Skipping OOBE with unattend (LocalAccounts + AutoLogon + Hide* settings)

### Findings
* **Microsoft's statement (verified, "Automate OOBE", ms.date 2021-06-24):** "*OOBE screens that aren't configured in
  Unattend will display when a user goes through OOBE.*" Settings to customise (all **oobeSystem**):
  `Microsoft-Windows-International-Core` (`InputLocale`, `SystemLocale`, `UILanguage`, `UserLocale`),
  `Microsoft-Windows-Shell-Setup/UserAccounts`, `OOBE/HideEULAPage`, `HideOEMRegistrationScreen`,
  `HideOnlineAccountScreens`, `HideWirelessSetupInOOBE`, `HideLocalAccountScreen`, `OOBE/ProtectYourPC`. And the warning:
  "***Don't use the SkipMachineOOBE setting to automate OOBE. Instead, use the above unattend settings.***"
  `SkipMachineOOBE` / `SkipUserOOBE` are no longer in the OOBE child-element list (the page for `SkipMachineOOBE` now 404s);
  Learn provisioning pages say "deprecated since Windows 8 / unusable in provisioning packages from 1703"; community
  reports conflict on whether it still "works" - do not use.
* **Account page:** Learn "AutoLogon": "*the account creation phase during OOBE is skipped in all versions of Windows when at
  least one user account is created through the `UserAccounts` section of the same unattend file.*" and "*In Windows 10, if you
  configure `AutoLogon`, the OS will skip the user account creation phase during OOBE.*" `AutoLogon` valid passes:
  auditSystem, oobeSystem, specialize. Children: `Domain`, `Enabled`, `LogonCount` ("*must be specified if AutoLogon is
  used*"), `Password`, `Username`. AutoLogon credentials are removed from the answer file after Setup completes
  ("Setup removes sensitive data in the cached answer file at the end of each configuration pass").
* **`HideOnlineAccountScreens`** (Learn): "*specifies whether the user will be required to sign-in during OOBE ... For the
  sign-in page to appear, the user must have an internet connection.*" true hides it; default false; oobeSystem.
* **`HideWirelessSetupInOOBE`** (Learn, updated 2023-03): the **Network** screen is shown when it is not true AND Windows
  can't determine it is online; "*Despite the name, the Network page will be skipped if the computer has a wired
  connection to the internet.*" => with the ProDesk on wired DHCP it is usually skipped anyway, but set it true
  (Rufus comment: "*Without these, the 'Let's connect you to a network' can appear in silent installs when Ethernet is
  disconnected.*").
* **`HideLocalAccountScreen`**: "*This setting applies only to the Windows Server editions.*" (OOBE child list) - not useful
  on Windows 11 Pro; Rufus and unattend-generator do not use it.
* **`ProtectYourPC`**: `3` = do not configure express settings/hides the privacy page (Rufus uses `3`).
* **BypassNRO:** Rufus (WTG) writes `HKLM\Software\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f`
  in a specialize `RunSynchronous` (Rufus's tooltip: network MUST be disconnected). The unattend-generator offers the same
  as an option (default off). Third-party reports (2025-2026, Thurrott, admin365, NTLite forum) say the *interactive*
  `oobe\bypassnro.cmd` script was removed in early 2025 but the registry value still worked on some 24H2/25H2 builds and
  was blocked on some Insider builds (26120/26220.6772 claims, contradictory). **With a `LocalAccounts` entry, BypassNRO
  should be unnecessary** (the account page is skipped by design); keep it only as harmless insurance.
* **Evidence for current builds:** no official 24H2/25H2 statement. A Microsoft Q&A thread dated 2026-10-16/17 (Windows 11 Pro
  26H2 build 26300.9457) shows an "Independent Advisor" recommending exactly `HideOnlineAccountScreens=true` +
  `HideWirelessSetupInOOBE=true` + `LocalAccounts`, but the thread itself notes **no Microsoft confirmation and no test
  evidence**; treat as anecdotal. The `cschneegans/unattend-generator` (actively maintained; last commit 2026-11-20) generates:
  `<OOBE><ProtectYourPC>3</ProtectYourPC><HideEULAPage>true</HideEULAPage><HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE><HideOnlineAccountScreens>false|true</HideOnlineAccountScreens></OOBE>`,
  `<UserAccounts><LocalAccounts><LocalAccount wcm:action="add"><Name/><DisplayName/><Group>Administrators</Group><Password><Value/><PlainText/></Password></LocalAccount></LocalAccounts></UserAccounts>`,
  `<AutoLogon><Username/><Enabled>true</Enabled><LogonCount>1</LogonCount><Password>...</Password></AutoLogon>`, and
  `Microsoft-Windows-International-Core` (`InputLocale/SystemLocale/UILanguage/UserLocale`) - i.e. `HideOnlineAccountScreens`
  is **false** when it creates the accounts itself and **true** only for the "interactive local account" choice. This is
  the closest thing to ground truth for current builds, still not a guarantee. Generator username rules: no
  `/ \ [ ] : ; | = , + * ? < > " %`, <= 20 chars, not ending with `.`, not Administrator/Guest/DefaultAccount/System/etc.
  (Rufus rejects the same reserved names, including localized "Administrator" variants).
* **Known regressions / gaps (unverified, community):** Network/MSA pages appearing despite Hide* when the answer file isn't
  read (wrong location/name, malformed XML, `PlainText`/password element errors) - Setup logs under
  `%WINDIR%\Panther` (`setupact.log`, `setuperr.log`, `UnattendGC\`) show whether pass settings were processed. Whether the
  Windows 11 **Pro-only "How would you like to set up? / personal use vs work or school" page** is skipped by these settings
  was not documented; the generator relies on the same set, so it probably is.
* **Where the unattend must live for a DISM-applied image (verified, "Windows Setup Automation Overview"):** implicit search
  order: 1 registry `HKLM\System\Setup\UnattendFile`; 2 `%WINDIR%\Panther\Unattend\` (Unattend.xml or Autounattend.xml;
  "downlevel installations only"); 3 `%WINDIR%\Panther` (cached; "Do not use, modify, or overwrite the answer file in this
  directory" - but "Replace the answer file in an offline image: ... `Copy CustomAnswerFile.xml
  C:\mount\Windows\Panther\unattend.xml` ... Test the image by deploying it to a new PC, without specifying an answer
  file. When Windows Setup runs, it finds and uses this answer file."); 6 `%WINDIR%\System32\Sysprep\Unattend.xml`
  (for non-windowsPE/offlineServicing passes, name must be **Unattend.xml**); 7 `%SYSTEMDRIVE%`. Rufus uses
  `Windows\Panther\unattend.xml`; Microsoft's WTG sample used `Windows\System32\sysprep\unattend.xml`. Settings are processed
  at the start of **each** configuration pass, and sensitive data (passwords, product key) is stripped from the cached copy
  at the end of each pass; the file you place stays on disk -> delete it after setup (e.g. last FirstLogonCommand), and never
  leave a reusable auth key in it.
* **Pass semantics:** `specialize` RunSynchronous commands run as SYSTEM before OOBE (good for RDP enablement, registry, silent
  installs like Tailscale MSI). `oobeSystem` `FirstLogonCommands` run at the **first logon of the AutoLogon account**
  (so AutoLogon with `LogonCount >= 1` is what triggers them). Rufus warns: only **one** `<FirstLogonCommands>` block is
  allowed ("Microsoft doesn't let you have multiple <FirstLogonCommands> sections"). The unattend-generator solves this by
  running a single PowerShell script from the first command.
* `PlainText=false` passwords are just Base64 of UTF-16LE (`password + "Password"`); Rufus's empty password is
  `UABhAHMAcwB3AG8AcgBkAA==` ("Password"). It is obfuscation, not protection.
* Locale: with no International-Core in oobeSystem, the language/keyboard pages are shown (per "Automate OOBE"); the install.wim
  itself carries one language. Time zone via `Microsoft-Windows-Shell-Setup/TimeZone` (Rufus emits it from the host's
  `TimeZoneKeyName`).

### Sources
* https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/automate-oobe
* https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/unattend/microsoft-windows-shell-setup-oobe (+ `-hideonlineaccountscreens`, `-hidewirelesssetupinoobe`)
* https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/unattend/microsoft-windows-shell-setup-autologon
* https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/windows-setup-automation-overview
* https://learn.microsoft.com/en-us/answers/questions/6040733/windows-11-pro-26h2-is-offline-oobe-with-unattend (2026-10, community, unconfirmed)
* https://github.com/cschneegans/unattend-generator (`resource/autounattend.xml`, `modifier/Users.cs`, `Bypass.cs`, `Optimizations.cs`, `FirstLogon.cs`)
* https://www.thurrott.com/windows/windows-11/328183/tip-install-windows-11-version-25h2-with-a-local-account (interactive workarounds)
* Rufus `wue.c` (`CreateUnattendXml`)

### Implementation (recommended minimal robust unattend)

Components (amd64, `language="neutral"`, `publicKeyToken="31bf3856ad364e35"`, `versionScope="nonSxS"`):

* **specialize**
  * `Microsoft-Windows-Shell-Setup`: `ComputerName` (must differ from the account name), `TimeZone`.
  * `Microsoft-Windows-Deployment/RunSynchronous` (single ordered list; runs as SYSTEM):
    1. RDP: `reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f`
       and `netsh advfirewall firewall set rule group="@FirewallAPI.dll,-28752" new enable=Yes`
       (exact commands from unattend-generator; group `-28752` = "Remote Desktop").
       Do not use `RunSynchronous` + `netsh advfirewall` in specialize per the WinPE page note ("Don't use the RunSynchronousNetsh
       advfirewall command during the specialize configuration pass") - **conflict**: the generator does it in a specialize
       script anyway; if it fails, repeat it in first logon. (Safe choice: do the firewall rule in FirstLogon too.)
    2. `reg add "HKLM\SYSTEM\CurrentControlSet\Control\BitLocker" /v PreventDeviceEncryption /t REG_DWORD /d 1 /f`
    3. (optional insurance) `reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f`
    4. Tailscale silent MSI install (section 5) - the MSI must already be on the stick (`W:\Windows\Setup\Files\`), since
       network is not guaranteed in specialize.
* **oobeSystem**
  * `Microsoft-Windows-International-Core`: `InputLocale`, `SystemLocale`, `UILanguage`, `UserLocale` (valid in oobeSystem per MS; `UILanguage` must be present in the image).
  * `Microsoft-Windows-Shell-Setup`:
    * `<OOBE>`: `HideEULAPage=true`, `HideOEMRegistrationScreen=true`, `HideOnlineAccountScreens=true`, `HideWirelessSetupInOOBE=true`, `ProtectYourPC=3`, `NetworkLocation=Work|Home|Other` (optional).
    * `<UserAccounts><LocalAccounts><LocalAccount wcm:action="add">`: `Name`, `DisplayName`, `Group=Administrators`, `Password` (**non-blank**, required for RDP).
    * `<AutoLogon>`: `Enabled=true`, `LogonCount=1` (or higher), `Username`, `Password`.
    * `<TimeZone>` (also valid here).
    * `<FirstLogonCommands>`: one `SynchronousCommand` (`Order=1`) calling `powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Windows\Setup\Scripts\FirstLogon.ps1` (script was written to the offline image by the tool, so no `<Extensions>` trick needed).
  * `Microsoft-Windows-SecureStartup-FilterDriver/PreventDeviceEncryption=true` (item 3).
* **offlineServicing**: nothing (unless the opt-in SAN-4 mode is requested; that XML goes to `dism /Apply-Unattend` instead).
* Deliberately **omit** `SkipMachineOOBE`, `SkipUserOOBE`, `HideLocalAccountScreen`.
* Keep auto-logon: with `LogonCount=1` Windows stops auto-logging after one logon; if a persistent console session is wanted, the generator resets
  `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\AutoLogonCount` to 0 from its first-logon script. For a headless RDP box this is optional.
* End of `FirstLogon.ps1`: remove `C:\Windows\Panther\unattend.xml` (and `Panther\Unattend\`), any file containing the Tailscale auth key, and set `AutoAdminLogon=0` if unwanted.

Test plan the tool should include: Hyper-V Gen2 VM with a VHDX built by the same code path, with and without a network adapter
(Learn Q&A thread suggests no-adapter case is the stress test), reading `C:\Windows\Panther\setupact.log` for "Unattend" processing.

### Open uncertainties
* No Microsoft-published 24H2/25H2 statement that this exact combination skips every OOBE page on Pro; the Pro "personal vs work" page and any new
  26H2/Insider changes (e.g. the removal of local-account paths in Insider builds reported by WindowsForum) are untested.
* Whether `netsh advfirewall` in specialize is reliable (conflicting Microsoft note vs generator practice).
* `NetworkLocation` values and the `International-Core` specialize-pass validity were not re-checked.

---

## 5. Tailscale on Windows (MSI, unattended mode, auth keys)

### Findings
**MSI properties (verified, https://tailscale.com/kb/1189/install-windows-msi, "Last validated: Jan 5, 2026"):** "*Tailscale MSI
properties, if set, are stored in the `HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Tailscale` registry key. The registry value type for all
Tailscale MSI properties is REG_SZ.*" They are **policy** values (the same keys as the system-policy list), not installer switches:

| MSI property | Registry value | Valid values | Meaning |
|---|---|---|---|
| `INSTALLDIR` | n/a | path | default `C:\Program Files\Tailscale` |
| `TS_UNATTENDEDMODE` | `UnattendedMode` | `"always"`, `"never"`, `"user-decides"` | Preferences > Run Unattended |
| `TS_ALLOWINCOMINGCONNECTIONS` | `AllowIncomingConnections` | `"always"`, `"never"`, `"user-decides"` | Allow Incoming Connections (= inverse of "shields up") |
| `TS_INSTALLUPDATES` | `InstallUpdates` | `"always"`, `"never"`, `"user-decides"` | Automatically install updates |
| `TS_NOLAUNCH` | not saved | any non-empty string | do not launch the GUI after a **silent** install |
| `TS_ADMINCONSOLE` | `AdminConsole` | `"show"`, `"hide"` | Admin Console menu |
| `TS_ADVERTISEEXITNODE` | `AdvertiseExitNode` | `always/never/user-decides` | |
| `TS_CHECKUPDATES` | `CheckUpdates` | `always/never/user-decides` | "does not currently change Windows behavior" |
| `TS_ENABLEDNS` | `UseTailscaleDNSSettings` | `always/never/user-decides` | |
| `TS_ENABLESUBNETS` | `UseTailscaleSubnets` | `always/never/user-decides` | |
| `TS_EXITNODEMENU` / `TS_NETWORKDEVICES` / `TS_PREFERENCESMENU` / `TS_TESTMENU` / `TS_UPDATEMENU` / `TS_ONBOARDING_FLOW` | various | `"show"`, `"hide"` | UI visibility |
| `TS_FLUSHDNSONSESSIONUNLOCK` | `FlushDNSOnSessionUnlock` | `"1"`, `"0"` | only if Support asks |
| `TS_KEYEXPIRATIONNOTICE` | `KeyExpirationNotice` | Go duration, e.g. `"12h"` (default 24h) | |
| `TS_LOGINURL` | `LoginURL` | URL | custom control server |

* **There is no `TS_HIDEUNATTENDED` and no `TS_AUTHKEY`/`TS_AUTH_KEY` MSI property in the docs** (the user-assumed names are
  not documented; do not use). The *registry policy* `AuthKey` and `Hostname` exist (kb 1315, "Last validated: Sep 29, 2026"),
  `AuthKey` since 1.74: "*lets you specify an auth key to authenticate managed devices without user interaction. All clients
  automatically try to use the auth key when launched unless the client is already logged in*" and "*We recommend you use a
  one-off auth key*". Source (`ipnlocal/local.go`): the policy key is only applied when `b.state != Running`, no config file
  is used, and **no login profile exists** ("not setting opts.AuthKey from syspolicy; login profiles exist") - so it is a
  first-login-only mechanism (verified in code, `util/syspolicy/pkey/pkey.go` `AuthKey`). Docs state system policies are
  "available for the Standard, Premium, and Enterprise plans"; whether the client enforces that for hand-written registry values
  is unverified. Storing the key in `HKLM\...\Policies\Tailscale` leaves a secret in the registry (docs warn about MDM storage
  risk). Not recommended as primary.
* **Semantics of the policy values (verified in source `local.go`/`pkey.go`):** `AllowIncomingConnections` maps to
  `ShieldsUp = !v` (so `always` = shields **down**, incoming allowed - what RDP over Tailscale needs); `UnattendedMode` maps to
  `ForceDaemon` (Unattended/Server mode). `always` forces the pref (UI locked); `user-decides` leaves it.
* **Download URL and discovery (verified live 2026-11-22):**
  * Pattern: `https://pkgs.tailscale.com/stable/tailscale-setup-<version>-<arch>.msi`, e.g.
    `https://pkgs.tailscale.com/stable/tailscale-setup-1.104.7-amd64.msi` -> HTTP 200, `application/x-msi`, 38,775,808 bytes,
    Last-Modified 2026-11-12. Archs in the JSON: `amd64`, `arm64`, `x86`.
  * Programmatic discovery: `https://pkgs.tailscale.com/stable/?mode=json` returns JSON with `"MSIs": {"amd64":"tailscale-setup-1.104.7-amd64.msi", ...}`, `"MSIsVersion":"1.104.7"`, `"Exes"`, `"Version"`.
  * Convenience redirect: `https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi` -> `302` to the current file (verified).
  * No signature/hash listed in that JSON; verify Authenticode (`Get-AuthenticodeSignature`) after download.
  * Docs: requires Windows 10+ / Server 2016+ ("If your architecture is based on ARM64, use the x86 version" - irrelevant for x64).
* **Unattended mode is required (verified):** Tailscale "Keep Tailscale running when I'm not logged in" (validated 2026-09-25):
  "*Windows: The Tailscale client runs within the user login session by default. When the user signs out or the device restarts,
  Tailscale disconnects until a user logs in again. To keep a Windows device accessible when no user is signed in, such as for
  Windows Remote Desktop (RDP) access after a reboot ... enable unattended mode.*" Methods: tray menu, CLI
  (`tailscale set --unattended=true` or `tailscale up --unattended=true --authkey=tskey-auth-xxxxx`), or the `UnattendedMode`
  system policy. "*When unattended mode is enabled, the Windows account that activated it owns the Tailscale configuration.*"
  Brad Fitzpatrick on GitHub #7055 (still open; re-verified 2026-05-27 on 1.98.2): CLI-only `tailscale up` without `--unattended`
  takes the connection count 0->1->0 and tailscaled stops the backend ("not in server mode on Windows by default"); "*It's a
  super confusing experience on Windows.*" Source `local.go`: on Windows, if `ForceDaemon` is set the current profile is kept;
  otherwise "*Tailscale will disconnect and remain idle until a GUI or CLI client connects.*" So the answer to "is `--unattended`
  needed given the service runs at boot?" is **yes** - the *service* runs, but without server mode it idles/disconnects until a
  client attaches.
* **Known issues with `tailscale up --authkey ... --unattended` run as SYSTEM before login (GitHub):**
  * #12239 (Win10/11, 1.66.4, 2024-05): authkey+`--unattended` from SYSTEM with no user logged in connected, but after reboot
    status was "logged off". Maintainer nickkhyl (2024-08-29): "*The fix ... is available in the 1.73.69 unstable build and will
    be included in the 1.74 release*"; closed 2024-08-28/29. Current stable (1.104.7) is far past that.
  * #3186 (closed 2022): `--unattended` via CLI/MSI scripting did not persist; workaround was GUI toggle; fixed later (see #2137/#6255 referenced inside).
  * #16849 (**open**, 2025-08, 1.86.2; still commented 2026-06 on 1.98.4 Windows 11 25H2 build 26200.8457): "logged out on every
    restart"; one 2026-06 commenter "fixed it by installing via the .msi installer"; others (Linux) tie it to `register request: http 410: auth path not found`
    (#9025 re-registration loop). Root cause not confirmed. Treat as a residual risk and have a post-reboot self-check.
  * Practical implication: perform the first `tailscale up` in the real autologon user session (FirstLogon) rather than as SYSTEM
    in specialize, set the policy `UnattendedMode=always` via the MSI, and verify with `tailscale status --json` after the first reboot.
* **`up` vs `set` semantics (verified, `up.go` help text and kb 1241, "Last validated Jan 26, 2026"):**
  * `tailscale up [flags]`: "*If flags are specified, the flags must be the complete set of desired settings. An error is returned
    if any setting would be changed as a result of an unspecified flag's default value, unless the --reset flag is also used. (The
    flags --auth-key, --force-reauth, and --qr are not considered settings ...)*". Docs: "*Flags are not persisted between runs; you must specify all flags each time.*"
    (error text: "changing settings via 'tailscale up' requires mentioning all non-default flags. To proceed, either re-run your
    command with --reset or ...").
  * `--reset`: "*Reset unspecified settings to default values.*" (a re-run of `up` without `--hostname` and without `--reset` errors if the hostname was customised; with `--reset` the hostname reverts to the OS name.)
  * `--hostname=<name>`: "*Provide a hostname to use for the device instead of the one provided by the OS. Note that this will change the machine name used in MagicDNS.*" (validated by `dnsname.ValidHostname`). Also available as policy `Hostname` (since 1.80).
  * `--unattended` (Windows only; pref `ForceDaemon`): "*Run in unattended mode where Tailscale keeps running even after the current user logs out.*"
  * `tailscale set --unattended=true|false` changes a single pref without re-stating the others and does **not** authenticate (`set` is the safe way to toggle later; verified via docs example and `up.go` pref mapping).
  * `--auth-key=<key>`: also accepts `file:<path>` (read from a file; keeps the key off the command line); `--authkey` is rewritten to `--auth-key` by the CLI wrapper (`cli.go`). `--timeout=<duration>` bounds waiting for the service (default 0 = forever; set it in scripts).
  * `--force-reauth` forces a new login; "*may bring down the Tailscale connection and thus should not be done remotely over SSH or RDP*".
* **Auth key behaviour on re-run (partly verified):** Auth keys page (validated 2026-06-30): "*Tailscale automatically revokes one-off keys after they are used.*"; keys expire in 1-90 days; "*If an auth key expires, any device authorized by it remains authorized until its node key expires*" (default node key expiry 180 days; "*disable key expiry*" in the admin console for unattended servers); tagged devices have key expiry disabled by default. In `up.go`, supplying `--auth-key` disables the "just edit prefs" shortcut (`justEdit` requires `authKeyOrFile == ""`), so a re-run of `up --auth-key=...` always restarts the backend with that key instead of only editing prefs. Whether an **already-registered** node re-presenting a (possibly consumed one-off) key is rejected or ignored by the control plane was **not verified**; do not rely on either. Therefore: make the script **idempotent** - check `tailscale status --json` -> `BackendState`; call `up --auth-key` only when it is not `Running`/`Starting` (i.e. `NeedsLogin`/`NoState`/`Stopped` with no node key), and delete the key file afterwards. A reusable key is "very dangerous if stolen"; prefer a **one-off, tagged, pre-approved** key with short expiry, generated per stick.
* RDP over Tailscale (kb "Access remote desktops using Windows RDP", validated 2025-12-15): host must be Windows Pro/Enterprise/Education/Server; enable via Settings > System > Remote Desktop; "*If you want to make the remote Windows PC reachable after a reboot, you can enable Unattended mode*" (`tailscale up --unattended`); the doc does not mention firewall/NLA. Blank-password local accounts cannot RDP by default (Learn: "Accounts: Limit local account use of blank passwords to console logon only" default **Enabled** on client computers).

### Sources
* https://tailscale.com/kb/1189/install-windows-msi
* https://tailscale.com/kb/1315/mdm-keys (system policies; AuthKey, UnattendedMode, AllowIncomingConnections, Hostname)
* https://tailscale.com/kb/1088/run-unattended (also https://tailscale.com/docs/how-to/run-unattended)
* https://tailscale.com/kb/1241/tailscale-up , https://tailscale.com/kb/1080/cli
* https://tailscale.com/kb/1085/auth-keys
* https://tailscale.com/docs/solutions/access-remote-desktops-using-windows-rdp
* https://pkgs.tailscale.com/stable/?mode=json , https://pkgs.tailscale.com/stable/tailscale-setup-1.104.7-amd64.msi , https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi
* https://github.com/tailscale/tailscale/blob/main/cmd/tailscale/cli/up.go , cli.go ; ipn/ipnlocal/local.go ; util/syspolicy/pkey/pkey.go
* https://github.com/tailscale/tailscale/issues/12239 , /3186 , /16849 , /7055 , /2346
* https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/security/threat-protection/security-policy-settings/accounts-limit-local-account-use-of-blank-passwords-to-console-logon-only

### Implementation
```powershell
# 1. Discover + download (stable)
$j   = Invoke-RestMethod 'https://pkgs.tailscale.com/stable/?mode=json'
$msi = $j.MSIs.amd64                                            # e.g. tailscale-setup-1.104.7-amd64.msi
Invoke-WebRequest "https://pkgs.tailscale.com/stable/$msi" -OutFile $dest   # or the -latest- redirect
if ((Get-AuthenticodeSignature $dest).Status -ne 'Valid') { throw 'bad signature' }

# 2. Silent install (in specialize RunSynchronous or first logon). msiexec returns before the service is ready -> wait/poll.
$p = Start-Process msiexec.exe -Wait -PassThru -ArgumentList @(
  '/i', "`"$dest`"", '/qn', '/norestart', '/L*v', 'C:\Windows\Temp\tailscale-msi.log',
  'TS_UNATTENDEDMODE=always', 'TS_ALLOWINCOMINGCONNECTIONS=always', 'TS_INSTALLUPDATES=always', 'TS_NOLAUNCH=1')
# exit codes 0 / 3010 are success

# 3. First logon (autologon user session, elevated): idempotent login
$ts = "$env:ProgramFiles\Tailscale\tailscale.exe"
for ($i=0; $i -lt 30; $i++) { if (Test-Connection 1.1.1.1 -Count 1 -Quiet) { break }; Start-Sleep 5 }
$st = & $ts status --json 2>$null | ConvertFrom-Json
if ($st.BackendState -notin 'Running','Starting') {
    & $ts up --unattended --auth-key="file:C:\Windows\Setup\Files\ts.key" --hostname=$Hostname --timeout=60s
}
& $ts set --unattended=true                                    # belt and braces; idempotent
Remove-Item C:\Windows\Setup\Files\ts.key -Force
```
* For later changes use `tailscale set --hostname=...`; if `up` must be re-run, either pass the full flag set or `--reset`.
* `--unattended` needs no extra flag with the MSI `TS_UNATTENDEDMODE=always` (policy), but the CLI flag is kept for the case
  where policies are not honoured (plan restriction is documented for the policy page; not verified for hand-written values).
* Add a scheduled-at-startup health check (optional): if `tailscale status --json` shows `NeedsLogin`, log it to
  `C:\ProgramData\<tool>\ts-health.log` (a headless box cannot show the login URL).
* Set key expiry: tagged keys disable it; otherwise "Disable key expiry" in the admin console, or the node falls off after 180 days.

### Open uncertainties
* Whether re-presenting a consumed one-off key to an already-registered node is harmless (not documented).
* Whether system-policy registry values are honoured on a free plan (docs say policies are Standard/Premium/Enterprise features).
* #16849 (open) may affect some machines; no root cause or Windows-specific fix identified.
* Windows Defender SmartScreen/AV interference with unattended MSI and `tailscale up` was not researched.

---

## Consolidated recommendations / things that conflict with the original assumptions

1. **"Cannot be done reliably without Rufus" is false.** Rufus WTG = apply image + bcdboot + `recoveryenabled no` + optional SAN 4 + optional unattend. There
   is no hidden BCD/registry magic. Reliability depends on drive quality; recommend USB SSD, direct USB 3 port, GPT with ESP+MSR+NTFS.
2. **WTG is removed from Windows (2004+)** - unsupported by Microsoft; community/Rufus-proven only. State this in the tool's help text.
3. **Rufus is not a drop-in for the headless goal** (no HideOnlineAccountScreens/AutoLogon/RDP/Tailscale/BitLocker prevention in WTG mode; blank password breaks RDP).
   If the user nevertheless uses Rufus: tick WTG and **untick** "Prevent Windows To Go from accessing internal disks" if internal disks are wanted;
   the other boxes (online-account bypass, local account, regional options, data collection, QoL, 2023-CA bootloaders) are all optional; **leave 2023-CA
   bootloaders unticked** for the 2018 ProDesk. Current Rufus is 4.16 (2026-11-17).
4. **Internal disks:** default DISM image has policy 1 (online); only apply SAN 4 if wanted. `SanPolicy` in a first-boot unattend does nothing (offlineServicing only).
5. **BitLocker:** use `PreventDeviceEncryption` (still documented and used by current tools); note the "ignored in 24H2" Microsoft remark is about `AllowedBuses`.
6. **OOBE:** `HideLocalAccountScreen` is Server-only; `SkipMachineOOBE` is explicitly discouraged; the account page is skipped by `LocalAccounts`; no official 24H2/25H2 guarantee.
7. **Tailscale:** `TS_HIDEUNATTENDED`/`TS_AUTHKEY` do not exist; `--unattended`/`UnattendedMode` **is** needed; make `up --auth-key` idempotent and keep keys out of the image.
8. **Tooling pitfalls:** no `wmic`/PowerShell 2.0 on 24H2+; use `ControlSet001` for offline hives; release registry handles before `reg unload`; run bcdboot with `/offline` (not `/bootex`);
   keep the ESP unlabeled FAT32.

## Consolidated source list

Microsoft Learn
* Windows To Go overview / FAQ / deploy (archived): https://learn.microsoft.com/en-us/windows/deployment/planning/windows-to-go-overview ; https://learn.microsoft.com/en-us/windows/deployment/planning/windows-to-go-frequently-asked-questions ; https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/deployment/windows-to-go/deploy-windows-to-go
* Removed features: https://learn.microsoft.com/en-us/windows/whats-new/removed-features
* PortableOperatingSystem KB: https://learn.microsoft.com/en-us/troubleshoot/windows-client/setup-upgrade-and-drivers/windows-8-incorrectly-reported-as-wtg-installation
* GPT FAQ: https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/windows-and-gpt-faq
* bcdboot: https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/bcdboot-command-line-options-techref-di ; bcdedit: https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/bcdedit-command-line-options
* Expand-WindowsImage: https://learn.microsoft.com/en-us/powershell/module/dism/expand-windowsimage
* SAN policy: https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/unattend/microsoft-windows-partitionmanager-sanpolicy ; https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/winpe-storage-area-network--san--policy ; https://learn.microsoft.com/en-us/windows/win32/api/vds/ne-vds-vds_san_policy ; https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/san ; https://learn.microsoft.com/en-us/powershell/module/storage/set-storagesetting
* BitLocker: https://learn.microsoft.com/en-us/windows/security/operating-system-security/data-protection/bitlocker/ ; https://learn.microsoft.com/en-us/windows-hardware/design/device-experiences/oem-bitlocker ; https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/unattend/microsoft-windows-securestartup-filterdriver-preventdeviceencryption
* OOBE/unattend: https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/automate-oobe ; https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/unattend/microsoft-windows-shell-setup-oobe ; .../microsoft-windows-shell-setup-oobe-hideonlineaccountscreens ; .../microsoft-windows-shell-setup-oobe-hidewirelesssetupinoobe ; .../microsoft-windows-shell-setup-autologon ; https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/windows-setup-automation-overview
* Blank passwords / RDP: https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/security/threat-protection/security-policy-settings/accounts-limit-local-account-use-of-blank-passwords-to-console-logon-only
* Q&A (community, unconfirmed): https://learn.microsoft.com/en-us/answers/questions/6040733/windows-11-pro-26h2-is-offline-oobe-with-unattend

Rufus (read 2026-11-22; v4.16 released 2026-11-17)
* https://github.com/pbatard/rufus (src/wue.c, src/format.c, src/drive.c, src/rufus.c, src/rufus.h, src/vhd.c [no WTG logic; VHD/FFU image writing], res/loc/rufus.loc)
* https://github.com/pbatard/rufus/wiki/Usage-Notes ; https://github.com/pbatard/rufus/wiki/FAQ

Tailscale
* https://tailscale.com/kb/1189/install-windows-msi ; https://tailscale.com/kb/1315/mdm-keys ; https://tailscale.com/kb/1088/run-unattended ; https://tailscale.com/kb/1241/tailscale-up ; https://tailscale.com/kb/1080/cli ; https://tailscale.com/kb/1085/auth-keys ; https://tailscale.com/docs/solutions/access-remote-desktops-using-windows-rdp
* https://pkgs.tailscale.com/stable/?mode=json
* https://github.com/tailscale/tailscale (cmd/tailscale/cli/up.go, cli.go, ipn/ipnlocal/local.go, util/syspolicy/pkey/pkey.go) ; issues #12239, #3186, #16849, #7055, #2346

Other
* https://github.com/cschneegans/unattend-generator (unattend structure, RDP/BitLocker/BypassNRO snippets)
* https://www.windowslatest.com/2024/08/11/windows-11-24h2-reduces-bitlocker-eligibility-turns-on-automatic-encryption-for-more-pcs/ (third party)
* https://pureinfotech.com/create-windows-to-go-rufus-windows-11-usb/ (third party, 2026-04-14)
* https://www.thurrott.com/windows/windows-11/328183/tip-install-windows-11-version-25h2-with-a-local-account (third party)
* https://easyuefi.com/wintousb/resource/online-internal-disk-in-windows-to-go.html (third party)

---

## Addendum: what `New-FwFlashStick.ps1` actually implements (and where it differs from the suggestions above)

Written by the main author after reviewing the findings above. The key Rufus facts were re-checked directly
against `src/wue.c`, `src/drive.c` (2026-11-22): `SanPolicy 4` only via the optional dialog box, `bcdedit ... recoveryenabled no`,
`/offline` / `/bootex` handling, 260 MB ESP default. All remaining claims in this document are the research
agent's and have not been independently re-verified, and **nothing here has been run on Windows**.

| Item | Implemented | Differences from the suggestion above |
|---|---|---|
| 1 Boot from USB | GPT: ESP **300 MB** FAT32 *unlabeled* (task asked ~300 MB; Rufus uses 260 MB, 300 MB also suits 4Kn), MSR **128 MB**, NTFS; `Expand-WindowsImage`; host `bcdboot X:\Windows /s E: /f UEFI` + `/offline` if the host supports it (detected from `bcdboot /?`), never `/bootex`; `\EFI\Boot\bootx64.efi` verified and copied from `bootmgfw.efi` if missing; `bcdedit /store ... {default} recoveryenabled no`. Warning when the stick is flagged *removable*. `-PostProcessOnly` kept as the second path with exact Rufus settings in the README. | No `PortableOperatingSystem` handling (not documented how it is set; Rufus ignores it). No driver injection (Rufus injects none; untested on the ProDesk). The README does **not** claim Rufus is required. |
| 2 Internal disks | Offline `ControlSet001\Services\partmgr\Parameters\SanPolicy = 1` (also reverts policy 4 from a Rufus stick); first-logon **and** every-boot `Set-Disk -IsOffline $false -IsReadOnly $false` for non-USB, non-boot disks plus `Set-StorageSetting -NewDiskPolicy OnlineAll`. | The opt-in `-OfflineInternalDisks` switch (SAN 4 via `dism /Apply-Unattend`) was **not** implemented (not requested). `SanPolicy` is deliberately absent from `unattend.xml` (valid only in `offlineServicing`). |
| 3 BitLocker | Offline `ControlSet001\Control\BitLocker\PreventDeviceEncryption = 1` **and** `Microsoft-Windows-SecureStartup-FilterDriver/PreventDeviceEncryption = true` (oobeSystem). `manage-bde -status C:` is logged at first logon. | none |
| 4 OOBE | `LocalAccounts` + AutoLogon (`LogonCount 1`) + `HideEULAPage`, `HideOnlineAccountScreens`, `HideWirelessSetupInOOBE`, `ProtectYourPC=3`, International-Core in `oobeSystem`. Not used: `SkipMachineOOBE`, `HideLocalAccountScreen`. Answer file deleted at the end of first logon. | `BypassNRO` insurance **not** added (with `LocalAccounts` it should be unnecessary; add it to a specialize `RunSynchronous` if the network page ever appears). Whether this fully skips OOBE on Pro 24H2/25H2 is **not guaranteed** – the VHDX test is the check. |
| 5 Tailscale | MSI properties `TS_UNATTENDEDMODE=always TS_ALLOWINCOMINGCONNECTIONS=always TS_INSTALLUPDATES=never TS_NOLAUNCH=yes` (all four confirmed, values per kb 1189); Authenticode check of the MSI on the build PC; startup task: `tailscale up --auth-key=... --unattended --reset --timeout=90s [--hostname=...]` only when `BackendState` is not `Running`. | `TS_INSTALLUPDATES=never` kept as in the task (research sample used `always`). The MSI is not downloaded by the tool (the operator supplies it; URL and `?mode=json` discovery documented above). Key is not passed via `file:`; it stays in `fwflash.config.json` because the startup task may need to re-join after a reboot (see issue #16849). |

---

## 6. HP ProDesk 600 G4 Desktop Mini: BIOS and component firmware from Windows

Research agent report (2026-11-22). Items marked **[checked]** were re-fetched by the main author directly from HP
(`sp156656.cva`, `83EF.xml`); everything else is the research agent's and is marked CONFIRMED (seen in a source) or
UNVERIFIED. **Nothing here has been run on a real ProDesk.**

### 6.1 Platform and package

* **[checked]** System board ID **83EF** = "HP ProDesk 600 G4 DM" (shared with "HP MP9 G4 Retail System"; the Retail System also lists 0x8A39). BIOS family **Q22** (not Q07 = 600 G4 SFF, not Q21 = EliteDesk 800 G4 DM).
* **[checked]** SoftPaq **sp156656** "HP Firmware Pack (Q22)", BIOS **02.30.00**, 2025-01 (supersedes sp155498), Win10/11.
  `https://ftp.hp.com/pub/softpaq/sp156501-157000/sp156656.exe` (18,469,304 bytes), SHA256 `AE11FA3337DD8BDD6665053B35099B513E5DC40263DBE32A4FB1DFDD049FD128` (from the CVA; the agent also hashed the download).
* **[checked]** The pack also carries ME 12.0.96.2562, SIO 7.9.54, VBIOS/GOP, USB-C PD 6.8.0 and PXE ROMs. No separate I219 firmware appears in this pack (CONFIRMED by the agent's reading of the CVA/HTML). Intel ME and I219 SoftPaqs on HP's FTP are drivers, not firmware: a separate firmware flash for them is not worthwhile.
* **[checked]** HP's BIOS release list `https://ftp.hp.com/pub/pcbios/83EF/83EF.xml` is newer: **02.35.00 (2026-07-28)**, 02.34.01, 02.33.00, 02.32.00. Raw image `.../pcbios/83EF/Q22_023500.bin`, SHA256 `b820d483...ee0ed` (the agent hashed the download and it matches the XML). **No SoftPaq number for 02.35.00 could be found**, and whether the older `HpFirmwareUpdRec64.exe` from sp156656 accepts the newer `.bin` is UNVERIFIED. The meaning of the XML attributes `RB` and `L` is UNVERIFIED.
* Resolving platform ID to a package needs **no CMSL**: `https://ftp.hp.com/pub/pcbios/<SYSID>/<SYSID>.xml` (version, date, .bin name, SHA256) and the per-SoftPaq `spNNNNNN.cva` (SysIds, silent command, return codes, SHA256) are plain HTTP.

### 6.2 Silent BIOS flash

* **[checked]** CVA: `SilentInstall="HpFirmwareUpdRec.exe" -s -b -r`, `SystemMustBeRebooted=1`.
* **[checked]** Return codes: 3010 success, reboot needed; 282 same version; 273 older than current (needs `-a`); 259 internal failure; 1602 dependency failure; 3011 rollback OK; 3012 rollback failed; 290 BitLocker on and silent mode; 128 setup-password mismatch.
* Forum reports only (UNVERIFIED): `-r` suppresses the reboot, `-a` overrides the version check, `-p<file>` is the password file, `-b` was needed in task sequences (meaning unknown). `HpFirmwareUpdRec64.exe /?` is the only authoritative switch list: **run it on the target and keep the output.**
* The flash is applied at the next reboot; the image is staged on the ESP of the running OS (forum report). HP recommends an ESP of at least 300 MB: the builder's 300 MB ESP meets that exactly.
* **Biggest unverified risk: running the flash from a Windows-To-Go style stick.** The staging area is then the stick's ESP and the stick must remain the first boot device until the flash completes. No HP statement either way. Test on a non-critical unit first.
* BitLocker is off on this stick by design (code 290 would otherwise refuse). Secure Boot notes could not be fetched from HP.

### 6.3 Other tools

* **HP Image Assistant** 5.3.7 (sp174326): `/Operation:Analyze /Action:List /Silent /ReportFolder:..`, `/Action:Download /SoftpaqDownloadFolder:..`. The user guide PDF was not readable, so the exact `/Category:` syntax, offline use (`/ReferenceFile`) and the exit-code table are UNVERIFIED. A forum user reported a misspelled switch leading to an unwanted BIOS install. It contacts HP's cloud by default, so it is **not used** here; the CVA/XML route is simpler and verifiable.
* **BIOS Configuration Utility** 4.0.33.1 (sp143621): `/get:file` exports, `/set:file` imports. Whether settings survive a flash on this platform is UNVERIFIED: export before, diff after.
* **Recovery** (agent's reading of HP's desktop BIOS-recovery article, page itself timed out): power off, hold Windows+B, press power 2-3 s, keep holding about 40 s until the BIOS update screen. A USB recovery key made on another PC is also supported. Windows+V is a notebook key, not for this desktop. Whether the 600 G4 DM has Sure Start is UNVERIFIED.
* **Power loss**: nothing from HP; use a UPS and do not power off or reboot during the flash.
