<#
.SYNOPSIS
    Offline verification of a VHDX built by New-FwFlashStick.ps1 (no VM, no Hyper-V needed).

.DESCRIPTION
    Attaches the VHDX read-only and checks, without booting it:
      * GPT layout: unlabeled FAT32 ESP, 128 MB MSR, NTFS Windows partition
      * boot files: \EFI\Boot\bootx64.efi, \EFI\Microsoft\Boot\bootmgfw.efi, BCD with recoveryenabled No
      * offline registry: partmgr SanPolicy = 1, BitLocker PreventDeviceEncryption = 1
      * \Windows\Panther\unattend.xml: well-formed, no {{placeholders}}, PreventDeviceEncryption, computer name,
        HideOnlineAccountScreens, AutoLogon
      * \Setup\firstlogon.ps1 parses as PowerShell and has no {{placeholders}}
      * if \Setup\HpFirmware exists: manifest.json valid, every file matches its SHA256, fwupdate.ps1 parses
      * \Setup\BUILDINFO.txt exists and contains none of the given secrets
    Prints a PASS/FAIL table (and a GitHub step summary when run in Actions); exit code 1 on any FAIL.
    This is the check CI runs on GitHub-hosted runners, where Hyper-V is usually not available.

    The VHDX is attached read-only; the registry hive and BCD are copied to a temp folder before they are read.
    Requires an elevated PowerShell on Windows.

.PARAMETER VhdxPath
    The VHDX to verify.
.PARAMETER ComputerName
    Expected computer name in unattend.xml (default FWFLASH).
.PARAMETER MustNotContain
    Secrets (password, auth key) that must not appear in BUILDINFO.txt.
.EXAMPLE
    .\Test-FwFlashImage.ps1 -VhdxPath C:\vm\fwflash.vhdx
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$VhdxPath,
    [string]$ComputerName = 'FWFLASH',
    [string[]]$MustNotContain = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') { throw 'Windows only.' }
$full = (Resolve-Path -LiteralPath $VhdxPath).ProviderPath

$results = New-Object System.Collections.Generic.List[object]
function Add-Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    $results.Add([pscustomobject]@{ Check = $Name; Result = $(if ($Ok) { 'PASS' } else { 'FAIL' }); Detail = $Detail })
}
function Read-RegDword([string]$Key, [string]$Name) {
    $out = & reg.exe query $Key /v $Name 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { return $null }
    if ($out -match "$Name\s+REG_DWORD\s+0x([0-9a-fA-F]+)") { return [Convert]::ToInt32($Matches[1], 16) }
    return $null
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('fwverify-' + [guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tmp)
$attached = $false
try {
    Mount-DiskImage -ImagePath $full -StorageType VHDX -Access ReadOnly | Out-Null
    $attached = $true
    $disk = Get-DiskImage -ImagePath $full | Get-Disk
    $parts = @(Get-Partition -DiskNumber $disk.Number)
    Add-Check 'partition style GPT' ($disk.PartitionStyle -eq 'GPT') "$($disk.PartitionStyle)"

    $espGuid = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
    $msrGuid = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
    $winGuid = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
    $esp = @($parts | Where-Object { $_.GptType -ieq $espGuid }) | Select-Object -First 1
    $msr = @($parts | Where-Object { $_.GptType -ieq $msrGuid }) | Select-Object -First 1
    $win = @($parts | Where-Object { $_.GptType -ieq $winGuid }) | Select-Object -First 1
    Add-Check 'ESP, MSR and Windows partitions present, in this order' ($esp -and $msr -and $win -and $esp.Offset -lt $msr.Offset -and $msr.Offset -lt $win.Offset) (($parts | ForEach-Object { $_.Type }) -join ' | ')
    if (-not ($esp -and $msr -and $win)) { throw 'Layout is wrong, cannot continue.' }
    Add-Check 'exactly one MSR (Initialize-Disk adds its own; it must be removed)' (@($parts | Where-Object { $_.GptType -ieq $msrGuid }).Count -eq 1) "$(@($parts | Where-Object { $_.GptType -ieq $msrGuid }).Count) found"
    Add-Check 'MSR is 128 MB' ($msr.Size -eq 128MB) "$([math]::Round($msr.Size / 1MB)) MB"
    Add-Check 'ESP is about 300 MB' ($esp.Size -ge 250MB -and $esp.Size -le 400MB) "$([math]::Round($esp.Size / 1MB)) MB"

    foreach ($p in @($esp, $win)) {
        if (-not $p.DriveLetter) {
            Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $p.PartitionNumber -AssignDriveLetter
        }
    }
    $esp = Get-Partition -DiskNumber $disk.Number -PartitionNumber $esp.PartitionNumber
    $win = Get-Partition -DiskNumber $disk.Number -PartitionNumber $win.PartitionNumber
    $E = [string]$esp.DriveLetter; $W = [string]$win.DriveLetter
    $espVol = Get-Volume -DriveLetter $E
    $winVol = Get-Volume -DriveLetter $W
    Add-Check 'ESP is FAT32 without a label' ($espVol.FileSystem -eq 'FAT32' -and [string]::IsNullOrEmpty($espVol.FileSystemLabel)) "fs=$($espVol.FileSystem) label='$($espVol.FileSystemLabel)'"
    Add-Check 'Windows volume is NTFS' ($winVol.FileSystem -eq 'NTFS') "$($winVol.FileSystem)"

    # ---- boot files -------------------------------------------------------------------
    foreach ($f in 'EFI\Boot\bootx64.efi', 'EFI\Microsoft\Boot\bootmgfw.efi', 'EFI\Microsoft\Boot\BCD') {
        Add-Check "ESP:\$f" (Test-Path -LiteralPath "${E}:\$f") ''
    }
    $bcd = Join-Path $tmp 'BCD'
    Copy-Item -LiteralPath "${E}:\EFI\Microsoft\Boot\BCD" -Destination $bcd -Force
    $enum = (& bcdedit.exe /store $bcd /enum all 2>&1 | Out-String)
    Add-Check 'BCD: recoveryenabled No' ($enum -match 'recoveryenabled\s+No') ''
    Add-Check 'BCD: Windows loader points at \Windows\system32\winload.efi' ($enum -match 'winload\.efi') ''

    # ---- Windows files + offline registry ------------------------------------------
    Add-Check 'ntoskrnl.exe present' (Test-Path -LiteralPath "${W}:\Windows\System32\ntoskrnl.exe") ''
    $hive = Join-Path $tmp 'SYSTEM'
    Copy-Item -LiteralPath "${W}:\Windows\System32\config\SYSTEM" -Destination $hive -Force
    & reg.exe load HKLM\FWVERIFY $hive 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'reg load of the SYSTEM hive copy failed' }
    try {
        $san = Read-RegDword 'HKLM\FWVERIFY\ControlSet001\Services\partmgr\Parameters' 'SanPolicy'
        $bl = Read-RegDword 'HKLM\FWVERIFY\ControlSet001\Control\BitLocker' 'PreventDeviceEncryption'
        Add-Check 'registry: partmgr SanPolicy = 1 (internal disks online)' ($san -eq 1) "$san"
        Add-Check 'registry: BitLocker PreventDeviceEncryption = 1' ($bl -eq 1) "$bl"
    }
    finally {
        [gc]::Collect(); [gc]::WaitForPendingFinalizers()
        for ($i = 0; $i -lt 10; $i++) { & reg.exe unload HKLM\FWVERIFY 2>&1 | Out-Null; if ($LASTEXITCODE -eq 0) { break }; Start-Sleep -Milliseconds 500 }
    }

    # ---- injected files ----------------------------------------------------------------
    $ua = "${W}:\Windows\Panther\unattend.xml"
    Add-Check 'unattend.xml present' (Test-Path -LiteralPath $ua) ''
    if (Test-Path -LiteralPath $ua) {
        $raw = Get-Content -LiteralPath $ua -Raw -Encoding UTF8
        try { [void][xml]$raw; Add-Check 'unattend.xml well-formed' $true '' } catch { Add-Check 'unattend.xml well-formed' $false $_.Exception.Message }
        Add-Check 'unattend.xml: no {{placeholders}} left' ($raw -notmatch '\{\{[A-Za-z0-9_]+\}\}') ''
        Add-Check "unattend.xml: computer name $ComputerName" ($raw -match "<ComputerName>$([regex]::Escape($ComputerName))</ComputerName>") ''
        Add-Check 'unattend.xml: PreventDeviceEncryption true' ($raw -match '<PreventDeviceEncryption>true</PreventDeviceEncryption>') ''
        Add-Check 'unattend.xml: HideOnlineAccountScreens + AutoLogon + FirstLogonCommands' ($raw -match '<HideOnlineAccountScreens>true' -and $raw -match '<AutoLogon>' -and $raw -match 'firstlogon\.ps1') ''
    }
    $fl = "${W}:\Setup\firstlogon.ps1"
    Add-Check 'firstlogon.ps1 present' (Test-Path -LiteralPath $fl) ''
    if (Test-Path -LiteralPath $fl) {
        $tokens = $null; $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($fl, [ref]$tokens, [ref]$errs)
        Add-Check 'firstlogon.ps1 parses as PowerShell' (-not $errs -or $errs.Count -eq 0) $(if ($errs) { $errs[0].Message } else { '' })
        Add-Check 'firstlogon.ps1: no {{placeholders}} left' ((Get-Content -LiteralPath $fl -Raw) -notmatch '\{\{[A-Za-z0-9_]+\}\}') ''
    }
    # ---- optional HP firmware payload (only when the stick was built with -HpFirmwareDir) ----
    $hp = "${W}:\Setup\HpFirmware"
    if (Test-Path -LiteralPath $hp) {
        $mf = Join-Path $hp 'manifest.json'
        $okManifest = $false; $man = $null
        if (Test-Path -LiteralPath $mf) { try { $man = Get-Content -LiteralPath $mf -Raw | ConvertFrom-Json; $okManifest = ($man.schema -eq 1 -and $man.bios.flashDir) } catch { $okManifest = $false } }
        Add-Check 'HpFirmware: manifest.json valid' $okManifest ''
        if ($okManifest) {
            $bad = @()
            foreach ($f in @($man.bios.files)) {
                $fp = Join-Path (Join-Path $hp ($man.bios.flashDir -replace '/', '\')) $f.name
                if (-not (Test-Path -LiteralPath $fp)) { $bad += "missing $($f.name)"; continue }
                if ((Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash -ne ([string]$f.sha256).ToUpperInvariant()) { $bad += "hash $($f.name)" }
            }
            Add-Check 'HpFirmware: every file matches the manifest SHA256' ($bad.Count -eq 0) ($bad -join '; ')
            Add-Check "HpFirmware: platform $($man.platformId), BIOS $($man.bios.version)" $true ''
        }
        $fw = "${W}:\Setup\fwupdate.ps1"
        Add-Check 'fwupdate.ps1 present' (Test-Path -LiteralPath $fw) ''
        if (Test-Path -LiteralPath $fw) {
            $tokens = $null; $errs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($fw, [ref]$tokens, [ref]$errs)
            Add-Check 'fwupdate.ps1 parses as PowerShell' (-not $errs -or $errs.Count -eq 0) $(if ($errs) { $errs[0].Message } else { '' })
        }
    }
    $bi = "${W}:\Setup\BUILDINFO.txt"
    Add-Check 'BUILDINFO.txt present' (Test-Path -LiteralPath $bi) ''
    if (Test-Path -LiteralPath $bi) {
        $b = Get-Content -LiteralPath $bi -Raw
        $leak = @($MustNotContain | Where-Object { $_ -and $b.Contains($_) }).Count
        Add-Check 'BUILDINFO.txt contains no secrets' ($leak -eq 0) ''
    }
}
catch {
    Add-Check 'verification run' $false $_.Exception.Message
}
finally {
    if ($attached) { try { Dismount-DiskImage -ImagePath $full | Out-Null } catch { } }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

$table = $results | Format-Table -AutoSize -Wrap | Out-String
Write-Host $table
if ($env:GITHUB_STEP_SUMMARY) {
    $md = New-Object System.Text.StringBuilder
    [void]$md.AppendLine('### Offline image verification')
    [void]$md.AppendLine('| Check | Result | Detail |'); [void]$md.AppendLine('|---|---|---|')
    foreach ($r in $results) { [void]$md.AppendLine(('| {0} | {1} | {2} |' -f $r.Check, $r.Result, ($r.Detail -replace '\|', '/'))) }
    [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, $md.ToString())
}
$failed = @($results | Where-Object Result -eq 'FAIL').Count
if ($failed -gt 0) { Write-Host "$failed check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'All offline checks passed.' -ForegroundColor Green
exit 0
