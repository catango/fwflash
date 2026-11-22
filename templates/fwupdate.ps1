<#
.SYNOPSIS
    HP BIOS / firmware update helper that runs ON the FWFLASH stick (ProDesk 600 G4 Desktop Mini).
.DESCRIPTION
    Works from the payload that Get-HpFirmwarePayload.ps1 prepared (C:\Setup\HpFirmware by default).
    Nothing is flashed unless you run -Mode Flash and type the confirmation.

      -Mode Report   (default) read-only: board, installed BIOS, offered BIOS, integrity of the payload, risks.
      -Mode Flash    gates -> BIOS settings snapshot -> typed confirmation -> HP's silent flash (no auto reboot).
      -Mode Verify   after the reboot(s): installed version vs. the flash that was staged, settings diff.

    Gates for -Mode Flash (any failure stops, nothing is changed):
      * running as Administrator;
      * Win32_BaseBoard.Product equals the platform ID in the manifest (wrong-platform BIOS is refused);
      * every payload file matches the SHA256 recorded when it was downloaded;
      * the offered BIOS is NEWER than the installed one (same or older is refused);
      * the flash command is taken from HP's CVA and only simple switches (-s -b -r ...) are accepted.
.PARAMETER Mode
    Report, Flash or Verify (default Report).
.PARAMETER PayloadDir
    Folder with manifest.json (default: HpFirmware next to this script).
.PARAMETER LogDir
    Where logs and BIOS settings snapshots are written (default C:\Setup\fwupdate-logs).
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File C:\Setup\fwupdate.ps1
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File C:\Setup\fwupdate.ps1 -Mode Flash -WhatIf
    Runs every gate and shows the exact command; flashes nothing.
.NOTES
    UNVERIFIED on real hardware: the flash from a Windows-To-Go style stick (HP does not document it) and the
    HP WMI settings export. See docs/RESEARCH.md section 6 and the README before flashing.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [ValidateSet('Report', 'Flash', 'Verify')]
    [string]$Mode = 'Report',

    [string]$PayloadDir = (Join-Path $PSScriptRoot 'HpFirmware'),

    [string]$LogDir = 'C:\Setup\fwupdate-logs'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region ---- pure helpers (unit tested; no side effects) ---------------------------------

function ConvertTo-BiosVersion {
    <# "Q22 Ver. 02.29.01" or "02.30.00" -> [version]. Returns $null when no version is present. #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $m = [regex]::Matches($Text, '(\d{1,3})\.(\d{1,3})\.(\d{1,3})')
    if ($m.Count -eq 0) { return $null }
    $g = $m[$m.Count - 1].Groups
    return [version]('{0}.{1}.{2}' -f [int]$g[1].Value, [int]$g[2].Value, [int]$g[3].Value)
}

function Format-BiosVersion {
    <# [version] 2.29.1 -> "02.29.01", the way HP prints it. #>
    param([Parameter(Mandatory = $true)][version]$Version)
    return ('{0:00}.{1:00}.{2:00}' -f $Version.Major, $Version.Minor, $Version.Build)
}

function Compare-BiosVersion {
    <# Returns Newer / Same / Older for the OFFERED version relative to the installed one. #>
    param([Parameter(Mandatory = $true)][version]$Installed, [Parameter(Mandatory = $true)][version]$Offered)
    if ($Offered -gt $Installed) { return 'Newer' }
    if ($Offered -eq $Installed) { return 'Same' }
    return 'Older'
}

function Assert-PlatformMatch {
    param([Parameter(Mandatory = $true)][string]$ManifestPlatform, [AllowNull()][AllowEmptyString()][string]$BoardProduct)
    if ([string]::IsNullOrWhiteSpace($BoardProduct)) { throw 'Could not read the board ID (Win32_BaseBoard.Product). Refusing to flash.' }
    if ($BoardProduct.Trim().ToUpperInvariant() -ne $ManifestPlatform.Trim().ToUpperInvariant()) {
        throw "Board ID '$($BoardProduct.Trim())' does not match the firmware payload ('$ManifestPlatform'). Refusing: wrong-platform BIOS."
    }
}

function Read-FwManifest {
    <# Reads and validates manifest.json written by Get-HpFirmwarePayload.ps1. #>
    param([Parameter(Mandatory = $true)][string]$Dir)
    $path = Join-Path $Dir 'manifest.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "manifest.json not found in $Dir (was the stick built with -HpFirmwareDir?)." }
    $m = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    if (-not $m.PSObject.Properties['schema'] -or $m.schema -ne 1) { throw 'Unsupported manifest schema.' }
    if ($m.platformId -notmatch '^[0-9A-Fa-f]{4}$') { throw "Bad platformId in manifest: '$($m.platformId)'." }
    $b = $m.bios
    foreach ($f in 'softpaq', 'version', 'flashDir', 'flashTool', 'silentInstall', 'biosImage', 'files') {
        if (-not $b.PSObject.Properties[$f] -or -not $b.$f) { throw "manifest.bios.$f is missing." }
    }
    if ($null -eq (ConvertTo-BiosVersion $b.version)) { throw "manifest.bios.version '$($b.version)' is not a BIOS version." }
    if ($b.flashTool -notmatch '^[A-Za-z0-9_.-]+\.exe$') { throw "Unsafe flashTool name '$($b.flashTool)'." }
    if ($b.flashDir -match '(^|[\\/])\.\.([\\/]|$)' -or $b.flashDir -match '^([A-Za-z]:|[\\/])') { throw "flashDir must be a relative path without '..': '$($b.flashDir)'." }
    return $m
}

function Get-FileHashHex {
    <# SHA256 via .NET. Get-FileHash is a script cmdlet in Windows PowerShell 5.1 and returns nothing under -WhatIf. #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $alg = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($Path)
    try { return [BitConverter]::ToString($alg.ComputeHash($fs)).Replace('-', '') }
    finally { $fs.Dispose(); $alg.Dispose() }
}

function Test-PayloadIntegrity {
    <# Returns a list of problems (empty = every recorded file is present with the recorded size and SHA256). #>
    param([Parameter(Mandatory = $true)][string]$Dir, [Parameter(Mandatory = $true)]$Manifest)
    $WhatIfPreference = $false    # read-only helper: under -WhatIf Windows PowerShell 5.1's script cmdlets (Get-FileHash, module auto-load) print instead of working
    $problems = New-Object System.Collections.Generic.List[string]
    $root = Join-Path $Dir ($Manifest.bios.flashDir -replace '/', '\')
    foreach ($f in @($Manifest.bios.files)) {
        if ($f.name -notmatch '^[A-Za-z0-9_. ()-]+$') { $problems.Add("unsafe file name in manifest: $($f.name)"); continue }
        $p = Join-Path $root $f.name
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $problems.Add("missing: $($f.name)"); continue }
        if ((Get-Item -LiteralPath $p).Length -ne [int64]$f.size) { $problems.Add("size differs: $($f.name)"); continue }
        if ((Get-FileHashHex -Path $p) -ne ([string]$f.sha256).ToUpperInvariant()) { $problems.Add("SHA256 differs: $($f.name)") }
    }
    if (-not (@($Manifest.bios.files) | Where-Object { $_.name -eq $Manifest.bios.flashTool })) { $problems.Add("flash tool $($Manifest.bios.flashTool) is not in the file list") }
    if (-not (@($Manifest.bios.files) | Where-Object { $_.name -eq $Manifest.bios.biosImage })) { $problems.Add("BIOS image $($Manifest.bios.biosImage) is not in the file list") }
    return $problems.ToArray()    # callers wrap the call in @() (an empty result is $null)
}

function Get-FlashCommand {
    <# Splits HP's SilentInstall string (e.g.  "HpFirmwareUpdRec.exe" -s -b -r ) into tool + switches.
       Only the tool named in the manifest and plain single-letter switches are accepted. #>
    param([Parameter(Mandatory = $true)][string]$SilentInstall, [Parameter(Mandatory = $true)][string]$FlashTool)
    if ($SilentInstall -notmatch '^\s*"?([A-Za-z0-9_.-]+\.exe)"?((\s+-[A-Za-z])*)\s*$') {
        throw "Unexpected flash command in manifest (only '<tool>.exe -x -y' is accepted): $SilentInstall"
    }
    if ($Matches[1] -ne $FlashTool) { throw "Flash command names '$($Matches[1])' but the manifest flash tool is '$FlashTool'." }
    $switches = @($Matches[2].Trim() -split '\s+' | Where-Object { $_ })
    if ($switches -notcontains '-r') { throw "The flash command lacks -r (suppress automatic reboot); refusing to run it." }
    return [pscustomobject]@{ Tool = $Matches[1]; Arguments = $switches }
}

function Get-FlashOutcome {
    <# Maps the exit code of the HP flash tool to a verdict using the CVA return-code table from the manifest. #>
    param([Parameter(Mandatory = $true)][int]$ExitCode, $ReturnCodes)
    $entry = $null
    if ($null -ne $ReturnCodes -and $ReturnCodes.PSObject.Properties[[string]$ExitCode]) { $entry = $ReturnCodes.PSObject.Properties[[string]$ExitCode].Value }
    $state = if ($entry) { [string]$entry.state } else { 'UNKNOWN' }
    $text = if ($entry) { [string]$entry.text } else { "Exit code $ExitCode is not in HP's return-code table." }
    return [pscustomobject]@{
        ExitCode = $ExitCode
        Staged   = ($ExitCode -eq 3010)
        State    = $state
        Text     = $text
    }
}

function Compare-BiosSetting {
    <# Differences between two settings snapshots (objects with Class, Name, Value). #>
    param([object[]]$Before, [object[]]$After)
    $b = @{}; foreach ($s in @($Before)) { $b[($s.Class + '|' + $s.Name)] = [string]$s.Value }
    $a = @{}; foreach ($s in @($After))  { $a[($s.Class + '|' + $s.Name)] = [string]$s.Value }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($k in (@($b.Keys) + @($a.Keys) | Sort-Object -Unique)) {
        $hasB = $b.ContainsKey($k); $hasA = $a.ContainsKey($k)
        if ($hasB -and $hasA -and $b[$k] -eq $a[$k]) { continue }
        $out.Add([pscustomobject]@{
            Setting = $k.Split('|')[1]
            Before  = $(if ($hasB) { $b[$k] } else { '(absent)' })
            After   = $(if ($hasA) { $a[$k] } else { '(absent)' })
        })
    }
    return $out.ToArray()    # callers wrap the call in @()
}

#endregion

#region ---- environment -----------------------------------------------------------------

function Test-Administrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-SystemFact {
    $WhatIfPreference = $false    # read-only helper: under -WhatIf Windows PowerShell 5.1's script cmdlets (Get-FileHash, module auto-load) print instead of working
    $board = Get-CimInstance -ClassName Win32_BaseBoard
    $bios = Get-CimInstance -ClassName Win32_BIOS
    $csp = Get-CimInstance -ClassName Win32_ComputerSystemProduct
    return [pscustomobject]@{
        BoardProduct = [string]$board.Product
        Model        = [string]$csp.Name
        BiosString   = [string]$bios.SMBIOSBIOSVersion
        BiosDate     = $bios.ReleaseDate
        Installed    = ConvertTo-BiosVersion ([string]$bios.SMBIOSBIOSVersion)
    }
}

function Get-StickFact {
    <# Where is the running Windows? Flashing stages the BIOS image on the ESP of this disk. #>
    $letter = $env:SystemDrive.TrimEnd(':')
    $WhatIfPreference = $false    # read-only helper: under -WhatIf Windows PowerShell 5.1's script cmdlets (Get-FileHash, module auto-load) print instead of working
    $part = Get-Partition -DriveLetter $letter
    $disk = Get-Disk -Number $part.DiskNumber
    $esp = Get-Partition -DiskNumber $part.DiskNumber | Where-Object { [string]$_.Type -eq 'System' } | Select-Object -First 1
    return [pscustomobject]@{
        DiskNumber = $part.DiskNumber
        BusType    = [string]$disk.BusType
        OnUsb      = ([string]$disk.BusType -eq 'USB')
        EspSizeMB  = $(if ($esp) { [math]::Round($esp.Size / 1MB) } else { $null })
    }
}

function Get-BiosSettingSnapshot {
    <# Read-only export of BIOS settings through HP's WMI interface (no HP software needed). Returns $null if the
       interface is not available. Password settings are never read. #>
    $ns = 'root\HP\InstrumentedBIOS'
    $WhatIfPreference = $false    # read-only helper: under -WhatIf Windows PowerShell 5.1's script cmdlets (Get-FileHash, module auto-load) print instead of working
    $rows = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($cls in 'HP_BIOSEnumeration', 'HP_BIOSString', 'HP_BIOSInteger', 'HP_BIOSOrderedList') {
            foreach ($i in @(Get-CimInstance -Namespace $ns -ClassName $cls -ErrorAction Stop)) {
                $v = if ($i.PSObject.Properties['CurrentValue']) { $i.CurrentValue } else { $i.Value }
                $rows.Add([pscustomobject]@{ Class = $cls; Name = [string]$i.Name; Value = [string]$v })
            }
        }
    }
    catch { return $null }
    return $rows.ToArray()
}

function Save-Json {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)]$Data)
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force)
    [IO.File]::WriteAllText($Path, ($Data | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
}

function Read-TypedConfirmation {
    param([Parameter(Mandatory = $true)][string]$Expected)
    $typed = Read-Host "Type exactly  $Expected  to continue (anything else cancels)"
    return ($typed -ceq $Expected)
}

function Write-Log {
    param([Parameter(Mandatory = $true)][string]$Message)
    $line = '{0}  {1}' -f [DateTime]::UtcNow.ToString('s'), $Message
    Write-Host $Message
    try { [IO.File]::AppendAllText($script:LogFile, $line + [Environment]::NewLine) } catch { Write-Verbose "log write failed: $($_.Exception.Message)" }
}

#endregion

#region ---- main ------------------------------------------------------------------------

try {
    $script:LogFile = Join-Path $LogDir ('fwupdate-{0}.log' -f [DateTime]::UtcNow.ToString('yyyyMMdd'))
    [void](New-Item -ItemType Directory -Path $LogDir -Force -WhatIf:$false)
    Write-Log "== fwupdate  mode=$Mode  $(if ($WhatIfPreference) { '(WhatIf) ' })$([DateTime]::UtcNow.ToString('s'))Z"

    $manifest = Read-FwManifest -Dir $PayloadDir
    $sys = Get-SystemFact
    $stick = Get-StickFact
    $offered = ConvertTo-BiosVersion $manifest.bios.version
    $installedText = if ($null -ne $sys.Installed) { Format-BiosVersion $sys.Installed } else { $sys.BiosString }

    Write-Host ''
    Write-Host "Machine        : $($sys.Model)   board ID $($sys.BoardProduct)"
    Write-Host "Installed BIOS : $($sys.BiosString)"
    Write-Host "Payload        : $($manifest.bios.title)  $($manifest.bios.softpaq)  version $($manifest.bios.version)  platform $($manifest.platformId)"
    Write-Host "Stick          : disk $($stick.DiskNumber) ($($stick.BusType)), ESP $(if ($stick.EspSizeMB) { "$($stick.EspSizeMB) MB" } else { 'not found' })"

    if ($Mode -eq 'Verify') {
        $pendingPath = Join-Path $LogDir 'flash-pending.json'
        if (-not (Test-Path -LiteralPath $pendingPath)) { throw "No flash-pending.json in ${LogDir}: nothing was staged from this stick." }
        $pending = [IO.File]::ReadAllText($pendingPath) | ConvertFrom-Json
        $target = ConvertTo-BiosVersion $pending.toVersion
        if ($null -eq $sys.Installed) { throw "Cannot read the installed BIOS version from '$($sys.BiosString)'." }
        if ($sys.Installed -ge $target) { Write-Log "VERIFIED: installed BIOS $installedText is at or above the flashed $($pending.toVersion)." }
        else { Write-Log "NOT APPLIED: installed BIOS is still $installedText (flashed $($pending.toVersion), from $($pending.fromVersion)). Reboot once more, check the boot order (USB first), or see the recovery steps in the README." }
        $after = Get-BiosSettingSnapshot
        if ($pending.settingsFile -and (Test-Path -LiteralPath $pending.settingsFile) -and $null -ne $after) {
            $before = [IO.File]::ReadAllText($pending.settingsFile) | ConvertFrom-Json
            $diff = @(Compare-BiosSetting -Before @($before) -After $after)
            if ($diff.Count -eq 0) { Write-Log 'BIOS settings: identical to the snapshot taken before the flash.' }
            else {
                Write-Log "BIOS settings: $($diff.Count) differ from the snapshot taken before the flash (restore them in BIOS setup, F10):"
                $diff | Format-Table -AutoSize | Out-String | Write-Host
                Save-Json -Path (Join-Path $LogDir ('bios-settings-diff-{0}.json' -f [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))) -Data $diff
            }
        }
        else { Write-Log 'BIOS settings: no before/after snapshot available to compare.' }
        return
    }

    # ---- report / gates ----
    $verdict = 'unknown'
    if ($null -ne $sys.Installed) { $verdict = Compare-BiosVersion -Installed $sys.Installed -Offered $offered }
    $problems = @(Test-PayloadIntegrity -Dir $PayloadDir -Manifest $manifest)
    $settings = Get-BiosSettingSnapshot

    Write-Host ''
    Write-Host "Offered vs installed : $verdict   ($($manifest.bios.version) vs $installedText)"
    Write-Host "Payload integrity    : $(if ($problems.Count -eq 0) { 'OK, all files match the recorded SHA256' } else { 'FAILED' })"
    foreach ($p in $problems) { Write-Host "    - $p" }
    Write-Host "BIOS settings export : $(if ($null -ne $settings) { "available ($(@($settings).Count) settings)" } else { 'NOT available through HP WMI' })"
    Write-Host "Flash command        : $($manifest.bios.silentInstall)   (from HP's CVA; the reboot is yours to trigger)"
    if ($stick.OnUsb) { Write-Host 'NOTE: Windows runs from a USB stick. The BIOS image is staged on THIS stick''s ESP; HP does not document this case.' }

    if ($Mode -eq 'Report') {
        Write-Host ''
        Write-Host 'Report only: nothing was changed. To flash: -Mode Flash (add -WhatIf first to see every gate pass).'
        return
    }

    # ---- Flash: every gate must pass before anything is touched ----
    if (-not (Test-Administrator)) { throw 'Run this from an elevated PowerShell (Administrator).' }
    Assert-PlatformMatch -ManifestPlatform $manifest.platformId -BoardProduct $sys.BoardProduct
    if ($problems.Count -gt 0) { throw "Payload integrity check failed ($($problems.Count) problem(s)). Rebuild the payload." }
    if ($null -eq $sys.Installed) { throw "Cannot read the installed BIOS version from '$($sys.BiosString)'. Refusing to flash blind." }
    if ($verdict -eq 'Same') { throw "The offered BIOS $($manifest.bios.version) is already installed. Nothing to do." }
    if ($verdict -eq 'Older') { throw "The offered BIOS $($manifest.bios.version) is OLDER than the installed $installedText. Refusing to downgrade." }
    $cmd = Get-FlashCommand -SilentInstall $manifest.bios.silentInstall -FlashTool $manifest.bios.flashTool
    $toolPath = Join-Path (Join-Path $PayloadDir ($manifest.bios.flashDir -replace '/', '\')) $cmd.Tool
    Write-Log "Gates passed: board $($sys.BoardProduct), $installedText -> $($manifest.bios.version), payload verified."

    $settingsFile = $null
    if ($null -ne $settings) {
        $settingsFile = Join-Path $LogDir ('bios-settings-before-{0}.json' -f [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))
        if (-not $WhatIfPreference) { Save-Json -Path $settingsFile -Data $settings }    # no y/n prompt here: the typed phrase below is the confirmation
        Write-Log "BIOS settings snapshot: $(if ($WhatIfPreference) { '(WhatIf: not written) ' })$settingsFile"
    }
    else {
        Write-Host ''
        Write-Host 'WARNING: BIOS settings cannot be exported. After a flash, boot order / VT-d / Wake-on-LAN may be back at defaults'
        Write-Host '         and a headless Proxmox host will not start. Write them down (F10 setup) before you continue.'
        if (-not $WhatIfPreference) {
            if (-not (Read-TypedConfirmation -Expected 'NO BACKUP')) { Write-Log 'Cancelled (no settings backup).'; return }
        }
    }

    Write-Host ''
    Write-Host '=============================== BIOS FLASH ===============================' -ForegroundColor Yellow
    Write-Host " $($sys.Model): $installedText  ->  $($manifest.bios.version)   ($($manifest.bios.softpaq))"
    Write-Host ' * Do NOT power off or unplug anything until the update has finished (several minutes, possibly several reboots).'
    Write-Host ' * Keep the USB stick plugged in and first in the boot order: the update is staged on its ESP.'
    Write-Host ' * A UPS or stable mains is strongly advised. If it fails to boot: power off, hold Windows+B, press power,'
    Write-Host '   keep holding about 40 s (HP BIOS recovery), or use an HP recovery USB key made on another PC.'
    Write-Host ' * This path (flash from a USB-hosted Windows) is not documented by HP and has NOT been tested on your unit.'
    Write-Host '===========================================================================' -ForegroundColor Yellow
    $phrase = "FLASH $($manifest.bios.version)"
    if (-not $WhatIfPreference) {
        if (-not (Read-TypedConfirmation -Expected $phrase)) { Write-Log 'Cancelled by operator.'; return }
        $ConfirmPreference = 'None'    # the typed phrase replaces the y/n prompt
    }

    if ($PSCmdlet.ShouldProcess("$toolPath $($cmd.Arguments -join ' ')", 'Flash BIOS')) {
        Write-Log "Running: $($cmd.Tool) $($cmd.Arguments -join ' ')   (working directory $(Split-Path -Parent $toolPath))"
        $proc = Start-Process -FilePath $toolPath -ArgumentList $cmd.Arguments -WorkingDirectory (Split-Path -Parent $toolPath) -Wait -PassThru
        $outcome = Get-FlashOutcome -ExitCode $proc.ExitCode -ReturnCodes $manifest.bios.returnCodes
        Write-Log "Exit code $($outcome.ExitCode): $($outcome.State) - $($outcome.Text)"
        if ($outcome.Staged) {
            Save-Json -Path (Join-Path $LogDir 'flash-pending.json') -Data ([ordered]@{
                    stagedUtc = [DateTime]::UtcNow.ToString('s') + 'Z'; fromVersion = $installedText
                    toVersion = $manifest.bios.version; exitCode = $outcome.ExitCode; settingsFile = $settingsFile })
            Write-Host ''
            Write-Host 'STAGED. The BIOS is applied during the next restart; nothing has been rebooted for you.'
            Write-Host 'Restart when ready:  shutdown /r /t 5     then wait; the box may restart more than once.'
            Write-Host 'Afterwards reconnect over RDP and run:  fwupdate.ps1 -Mode Verify'
        }
        else {
            throw "The flash tool did not stage the update (exit code $($outcome.ExitCode): $($outcome.Text)). Nothing was applied."
        }
    }
}
catch {
    $msg = $_.Exception.Message
    try { Write-Log "ERROR: $msg" } catch { Write-Verbose "log write failed" }
    throw $msg
}

#endregion
