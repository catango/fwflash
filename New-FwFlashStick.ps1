<#
.SYNOPSIS
    Builds a bootable, self-configuring Windows USB stick (or VHDX) for a headless PC.

.DESCRIPTION
    Applies a Windows 10/11 x64 ISO to a USB disk (DISM + bcdboot, GPT/UEFI) or to a VHDX,
    then injects an unattend.xml and a first-logon script rendered from ./templates so the
    machine boots, configures itself without console interaction and becomes reachable by
    Remote Desktop (NLA) over the LAN and/or Tailscale. Internal disks stay online so a
    vendor flash tool can see them.

    Three modes (parameter sets):
      Disk         -TargetDiskNumber N     image a USB disk (DESTRUCTIVE, guarded)
      Vhdx         -VhdxPath file.vhdx     image a new VHDX (for Hyper-V testing)
      PostProcess  -PostProcessOnly -WindowsDriveLetter X
                   only render/inject files into an already imaged volume (for example
                   a stick made by Rufus "Windows To Go")

    Safety (not negotiable, see README):
      * A physical disk is touched only if BusType is USB, it is not the boot/system disk,
        does not host the running OS, the page file, the ISO or any payload source, and its
        size is 16..512 GB (decimal GB). Only -Force relaxes the size window.
      * The operator must type the disk serial number to confirm (skip: -Confirm:$false).
      * The disk is re-read by UniqueId right before Clear-Disk; any change aborts.
      * -WhatIf performs every check and prints every action without writing anything.
      * AdminPassword / TailscaleAuthKey are SecureString only and are never printed.
        The finished stick DOES contain them in plaintext: wipe it after use.

.PARAMETER IsoPath
    Windows ISO file. Give either this or -IsoUrl.
.PARAMETER IsoUrl
    Download the ISO from your private image host (Cloudflare R2 behind a token-gated Worker, docs/CLOUDFLARE.md)
    with Get-FwFlashIso.ps1 instead of using a local file. Resumes interrupted transfers, verifies SHA256 and
    reuses a verified copy in -IsoCacheDir. Also runs under -WhatIf (the edition check needs the ISO).
.PARAMETER IsoSha256
    Expected SHA256 of the downloaded ISO. Without it the manifest <IsoUrl>.json on the server is used; pin it
    for a stricter check.
.PARAMETER IsoToken
    SecureString bearer token for the image host (default: environment variable FWFLASH_IMAGE_TOKEN).
.PARAMETER IsoCacheDir
    Download / cache folder for -IsoUrl (default %TEMP%\fwflash-iso). Must not be on the disk you are about to
    wipe (the host-disk guard refuses that).
.PARAMETER Edition
    Image name as listed by Get-WindowsImage (default 'Windows 11 Pro'). Exact,
    case-insensitive match; the available editions are listed on mismatch.
.PARAMETER TargetDiskNumber
    Disk number of the USB stick to wipe and image.
.PARAMETER VhdxPath
    New VHDX file to create (must not exist).
.PARAMETER VhdxSizeGB
    Size of the VHDX (default 64).
.PARAMETER PostProcessOnly
    Do not image anything; only inject files into -WindowsDriveLetter.
.PARAMETER WindowsDriveLetter
    Drive letter of an existing Windows volume (PostProcess mode).
.PARAMETER AdminUser
    Local administrator account (default fwadmin).
.PARAMETER AdminPassword
    SecureString. Prompted for when omitted.
.PARAMETER ComputerName
    NetBIOS computer name (default FWFLASH).
.PARAMETER Locale
    System/user/UI language tag (default en-US). The UI language must exist in the image.
.PARAMETER InputLocale
    Keyboard layout (language tag or 'xxxx:xxxxxxxx'); defaults to -Locale.
.PARAMETER TimeZone
    Windows time zone ID (default UTC).
.PARAMETER TailscaleAuthKey
    SecureString auth key. Without it Tailscale is not installed or joined.
.PARAMETER TailscaleHostname
    Tailscale / MagicDNS name (default fwflash).
.PARAMETER TailscaleMsiPath
    Tailscale MSI to copy to \Setup\tailscale.msi (needed when a key is given).
.PARAMETER NtfyTopic
    Optional ntfy.sh topic that receives the IP summary after boot.
.PARAMETER PayloadDir
    Folder (DiskMaster ZIP, firmware file ...) copied to \Setup\DiskMaster\.
.PARAMETER HpFirmwareDir
    Folder produced by Get-HpFirmwarePayload.ps1 (BIOS / firmware packages plus manifest.json), copied to
    \Setup\HpFirmware\. The stick's fwupdate.ps1 reads it; nothing is flashed automatically.
.PARAMETER Force
    Relaxes the disk SIZE window only (8 GB minimum, no maximum). Never the other checks.
.EXAMPLE
    .\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -TargetDiskNumber 3 -WhatIf
    Runs all checks against disk 3 and prints what would happen; changes nothing.
.EXAMPLE
    .\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -VhdxPath C:\vm\fw.vhdx -TailscaleAuthKey (Read-Host -AsSecureString)
.EXAMPLE
    .\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -PostProcessOnly -WindowsDriveLetter E
.EXAMPLE
    .\New-FwFlashStick.ps1 -IsoUrl https://images.example.com/windows.iso -IsoToken (Read-Host -AsSecureString) -TargetDiskNumber 3
    Pulls the ISO from your Cloudflare-hosted image (hash from the server manifest), then builds the stick.
.NOTES
    Requires an elevated Windows PowerShell 5.1+ on Windows 10/11 x64.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'AdminPassword', Justification = 'Declared [object] only to give a friendly error for plain strings; ValidateScript enforces SecureString')]
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High', DefaultParameterSetName = 'Disk')]
param(
    [ValidateNotNullOrEmpty()]
    [string]$IsoPath,

    [ValidateNotNullOrEmpty()]
    [string]$IsoUrl,

    [ValidatePattern('^[0-9A-Fa-f]{64}$')]
    [string]$IsoSha256,

    [ValidateScript({ if ($_ -is [securestring]) { $true } else { throw "-IsoToken must be a SecureString, not a plain string. Use: `$secret = Read-Host -AsSecureString 'IsoToken'  (or ConvertTo-SecureString `$text -AsPlainText -Force)" } })]
    [object]$IsoToken,

    [ValidateNotNullOrEmpty()]
    [string]$IsoCacheDir,

    [ValidateNotNullOrEmpty()]
    [string]$Edition = 'Windows 11 Pro',

    [Parameter(Mandatory = $true, ParameterSetName = 'Disk')]
    [ValidateRange(0, 4095)]
    [int]$TargetDiskNumber,

    [Parameter(Mandatory = $true, ParameterSetName = 'Vhdx')]
    [ValidateNotNullOrEmpty()]
    [string]$VhdxPath,

    [Parameter(ParameterSetName = 'Vhdx')]
    [ValidateRange(32, 2048)]
    [int]$VhdxSizeGB = 64,

    [Parameter(Mandatory = $true, ParameterSetName = 'PostProcess')]
    [switch]$PostProcessOnly,

    [Parameter(Mandatory = $true, ParameterSetName = 'PostProcess')]
    [ValidatePattern('^[A-Za-z]:?$')]
    [string]$WindowsDriveLetter,

    [ValidatePattern('^[^"/\\\[\]:;|=,+*?<>@\s][^"/\\\[\]:;|=,+*?<>@]{0,19}$')]
    [string]$AdminUser = 'fwadmin',

    [ValidateScript({ if ($_ -is [securestring]) { $true } else { throw "-AdminPassword must be a SecureString, not a plain string. Use: `$secret = Read-Host -AsSecureString 'AdminPassword'  (or ConvertTo-SecureString `$text -AsPlainText -Force)" } })]
    [object]$AdminPassword,

    [ValidatePattern('^(?![0-9]+$)[A-Za-z0-9][A-Za-z0-9-]{0,14}$')]
    [string]$ComputerName = 'FWFLASH',

    [ValidatePattern('^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})+$')]
    [string]$Locale = 'en-US',

    [ValidatePattern('^([A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})+|[0-9A-Fa-f]{4}:[0-9A-Fa-f]{8})$')]
    [string]$InputLocale,

    [ValidateScript({
        try { $null = [System.TimeZoneInfo]::FindSystemTimeZoneById($_); $true }
        catch { throw "Unknown time zone ID '$_' (see: Get-TimeZone -ListAvailable)" }
    })]
    [string]$TimeZone = 'UTC',

    [ValidateScript({ if ($_ -is [securestring]) { $true } else { throw "-TailscaleAuthKey must be a SecureString, not a plain string. Use: `$secret = Read-Host -AsSecureString 'TailscaleAuthKey'  (or ConvertTo-SecureString `$text -AsPlainText -Force)" } })]
    [object]$TailscaleAuthKey,

    [ValidatePattern('^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$')]
    [string]$TailscaleHostname = 'fwflash',

    [string]$TailscaleMsiPath,

    [ValidatePattern('^[A-Za-z0-9_-]{1,64}$')]
    [string]$NtfyTopic,

    [string]$PayloadDir,

    [string]$HpFirmwareDir,

    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ToolVersion = '1.0.0'

#region ---- pure helpers (unit tested; no side effects) ---------------------------------

function ConvertTo-XmlEscaped {
    <# Escapes a value for use as XML text or attribute content. Rejects control characters. #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value)
    if ($Value -match '[\x00-\x08\x0B\x0C\x0E-\x1F]') {
        throw 'Value contains control characters that cannot be represented in XML.'
    }
    return [System.Security.SecurityElement]::Escape($Value)
}

function ConvertTo-PsSingleQuoted {
    <# Escapes a value for the inside of a PowerShell single-quoted string literal.
       PowerShell also treats the typographic quotes U+2018..U+201B as single quotes, so they are doubled too. #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value)
    if ($Value -match '[\x00-\x08\x0B\x0C\x0E-\x1F\r\n]') {
        throw 'Value contains control characters or line breaks.'
    }
    return [regex]::Replace($Value, "['\u2018\u2019\u201A\u201B]", { param($m) $m.Value + $m.Value })
}

function Get-TemplatePlaceholder {
    <# Names of all {{NAME}} placeholders in a text. #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    $names = foreach ($m in [regex]::Matches($Text, '\{\{([A-Za-z0-9_]+)\}\}')) { $m.Groups[1].Value }
    return @($names | Select-Object -Unique)
}

function Expand-Template {
    <# Single-pass placeholder substitution. A value is never re-scanned, so a password that
       itself contains '{{X}}' is inserted literally. Throws when the template references a
       placeholder that has no value (= leftover placeholder). #>
    param(
        [Parameter(Mandatory = $true)][string]$Template,
        [Parameter(Mandatory = $true)][hashtable]$Values,
        [Parameter(Mandatory = $true)][ValidateSet('Xml', 'PowerShell')][string]$Escape
    )
    $missing = @(Get-TemplatePlaceholder -Text $Template | Where-Object { -not $Values.ContainsKey($_) })
    if ($missing.Count -gt 0) {
        throw ('Template has placeholders without a value: ' + (($missing | ForEach-Object { '{{' + $_ + '}}' }) -join ', '))
    }
    $evaluator = {
        param($m)
        $v = [string]$Values[$m.Groups[1].Value]
        if ($Escape -eq 'Xml') { return (ConvertTo-XmlEscaped -Value $v) }
        return (ConvertTo-PsSingleQuoted -Value $v)
    }
    return [regex]::Replace($Template, '\{\{([A-Za-z0-9_]+)\}\}', $evaluator)
}

function Test-RenderedXml {
    <# Throws unless the text is well-formed XML with the expected root element. #>
    param([Parameter(Mandatory = $true)][string]$Text)
    try { $doc = [xml]$Text } catch { throw "Rendered unattend.xml is not well-formed: $($_.Exception.Message)" }
    if ($doc.DocumentElement.LocalName -ne 'unattend') { throw 'Rendered unattend.xml: root element is not <unattend>.' }
}

function Test-RenderedPowerShell {
    <# Throws unless the text parses as PowerShell. Also parses the startup script embedded as a here-string. #>
    param([Parameter(Mandatory = $true)][string]$Text)
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        $e = $errors[0]
        throw ("Rendered PowerShell has a syntax error at line {0}: {1}" -f $e.Extent.StartLineNumber, $e.Message)
    }
    $here = $ast.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $n.StringConstantType -eq [System.Management.Automation.Language.StringConstantType]::SingleQuotedHereString
        }, $true)
    foreach ($h in $here) {
        $t2 = $null; $e2 = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($h.Value, [ref]$t2, [ref]$e2)
        if ($e2 -and $e2.Count -gt 0) {
            throw ("Embedded script (here-string at line {0}) has a syntax error: {1}" -f $h.Extent.StartLineNumber, $e2[0].Message)
        }
    }
}

function Resolve-WimEdition {
    <# Returns the ImageIndex whose ImageName equals $Edition (case-insensitive, trimmed).
       Throws with the list of available editions otherwise. #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Image,
        [Parameter(Mandatory = $true)][string]$Edition
    )
    $wanted = $Edition.Trim()
    $hits = @($Image | Where-Object { ([string]$_.ImageName).Trim() -ieq $wanted })
    if ($hits.Count -eq 1) { return [int]$hits[0].ImageIndex }
    $list = ($Image | ForEach-Object { '  [{0}] {1}' -f $_.ImageIndex, $_.ImageName }) -join [Environment]::NewLine
    if ($hits.Count -gt 1) { throw "Edition '$Edition' is ambiguous:$([Environment]::NewLine)$list" }
    throw "Edition '$Edition' not found in the image. Available editions:$([Environment]::NewLine)$list"
}

function Hide-Secret {
    <# Replaces every occurrence of the given secrets in a text by ********. #>
    param(
        [AllowEmptyString()][string]$Text,
        [string[]]$Secret
    )
    foreach ($s in @($Secret)) {
        if (-not [string]::IsNullOrEmpty($s)) { $Text = $Text.Replace($s, '********') }
    }
    return $Text
}

function ConvertFrom-SecureStringPlain {
    <# SecureString -> string. Keep the result's lifetime as short as possible. #>
    param([Parameter(Mandatory = $true)][securestring]$Secure)
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

#endregion

#region ---- disk safety guards ----------------------------------------------------------

$script:MinDiskBytes      = 16e9    # decimal GB, as printed on the packaging
$script:MaxDiskBytes      = 512e9
$script:ForceMinDiskBytes = 8e9

function Assert-SafeTargetDisk {
    <# Throws (listing every violated rule) unless the disk may be wiped.
       -HostDiskNumber: disks that hold the running OS, page file, ISO or payload sources.
       -Force relaxes the SIZE window only. -AllowVirtual additionally accepts 'File Backed Virtual'
       (VHDX) disks; every other rule still applies to them. #>
    param(
        [Parameter(Mandatory = $true)]$Disk,
        [int[]]$HostDiskNumber = @(),
        [switch]$Force,
        [switch]$AllowVirtual    # accept a file-backed VHDX that this tool (or the operator) attached
    )
    $problems = New-Object System.Collections.Generic.List[string]
    $isVirtual = $AllowVirtual -and ([string]$Disk.BusType -eq 'File Backed Virtual')
    if (-not $isVirtual -and [string]$Disk.BusType -ne 'USB') { $problems.Add("BusType is '$($Disk.BusType)', not 'USB'.") }
    if ($Disk.IsBoot)   { $problems.Add('Disk is flagged IsBoot.') }
    if ($Disk.IsSystem) { $problems.Add('Disk is flagged IsSystem.') }
    if (@($HostDiskNumber) -contains [int]$Disk.Number) {
        $problems.Add('Disk hosts the running OS, the page file, the ISO or a payload source.')
    }
    $size = [double]$Disk.Size
    if (-not $isVirtual) {   # the size window is meaningless for a VHDX the operator sized themselves
        if ($Force) {
            if ($size -lt $script:ForceMinDiskBytes) {
                $problems.Add(('Size {0:N1} GB is below the absolute minimum of {1:N0} GB (even with -Force).' -f ($size / 1e9), ($script:ForceMinDiskBytes / 1e9)))
            }
        }
        elseif ($size -lt $script:MinDiskBytes -or $size -gt $script:MaxDiskBytes) {
            $problems.Add(('Size {0:N1} GB is outside {1:N0}..{2:N0} GB (-Force relaxes only this).' -f ($size / 1e9), ($script:MinDiskBytes / 1e9), ($script:MaxDiskBytes / 1e9)))
        }
    }
    if ($problems.Count -gt 0) {
        throw ("Refusing to use disk {0} ({1}):{2}  - {3}" -f $Disk.Number, $Disk.FriendlyName, [Environment]::NewLine,
            ($problems -join ([Environment]::NewLine + '  - ')))
    }
}

function Get-DiskSnapshot {
    <# Comparable description of a disk and its partition table. #>
    param([Parameter(Mandatory = $true)]$Disk, [AllowNull()][object[]]$Partition = @())
    [pscustomobject]@{
        Number       = [int]$Disk.Number
        UniqueId     = [string]$Disk.UniqueId
        SerialNumber = ([string]$Disk.SerialNumber).Trim()
        Model        = [string]$Disk.FriendlyName
        Size         = [uint64]$Disk.Size
        BusType      = [string]$Disk.BusType
        Partitions   = @($Partition | Where-Object { $null -ne $_ } | ForEach-Object {
                '{0}:{1}:{2}:{3}' -f $_.PartitionNumber, $_.Offset, $_.Size, $_.Type })
    }
}

function Assert-DiskUnchanged {
    <# Throws if the freshly read disk differs from the snapshot the operator confirmed. #>
    param([Parameter(Mandatory = $true)]$Expected, [Parameter(Mandatory = $true)]$Current)
    $diffs = foreach ($p in 'Number', 'UniqueId', 'SerialNumber', 'Model', 'Size', 'BusType') {
        if ([string]$Expected.$p -ne [string]$Current.$p) { "$p ('$($Expected.$p)' -> '$($Current.$p)')" }
    }
    if ((@($Expected.Partitions) -join '|') -ne (@($Current.Partitions) -join '|')) { $diffs = @($diffs) + 'partition table' }
    if ($diffs) { throw ('Disk changed since confirmation, aborting before any write: ' + (@($diffs) -join ', ')) }
}

function Confirm-TargetSerial {
    <# Operator must type the serial number (UniqueId when the stick reports no serial). #>
    param([Parameter(Mandatory = $true)]$Snapshot)
    $expected = $Snapshot.SerialNumber
    $label = 'serial number'
    if ([string]::IsNullOrWhiteSpace($expected)) { $expected = $Snapshot.UniqueId; $label = 'UniqueId (disk reports no serial)' }
    $typed = Read-Host "Type the $label of disk $($Snapshot.Number) to ERASE it"
    if ($null -eq $typed -or $typed.Trim() -ine $expected.Trim()) { throw 'Confirmation did not match - nothing was changed.' }
}

#endregion

#region ---- environment-touching functions (Windows only) -------------------------------

function Test-Prerequisite {
    <# Admin rights, PowerShell version, required cmdlets and native tools. #>
    if ($env:OS -ne 'Windows_NT') { throw 'This tool runs on Windows 10/11 only.' }
    if ($PSVersionTable.PSVersion -lt [version]'5.1') { throw "PowerShell 5.1 or newer is required (found $($PSVersionTable.PSVersion))." }
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script from an elevated (Administrator) PowerShell.'
    }
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'A 64-bit Windows is required.' }
    $missing = @('Get-Disk', 'Get-Partition', 'Clear-Disk', 'Initialize-Disk', 'New-Partition', 'Format-Volume',
                 'Mount-DiskImage', 'Dismount-DiskImage', 'Get-WindowsImage', 'Expand-WindowsImage',
                 'Write-VolumeCache', 'bcdboot.exe', 'reg.exe') |
        Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }
    if ($missing) { throw ('Missing required commands (Storage / DISM modules or tools): ' + ($missing -join ', ')) }
}

function Get-HostDiskNumber {
    <# Disk numbers that must never be a target: system drive, page files, and the disks holding
       any of the given paths (ISO, payloads, temp folder). #>
    param([string[]]$Path = @())
    $must = New-Object System.Collections.Generic.List[string]
    $must.Add($env:SystemDrive.Substring(0, 1))
    foreach ($pf in @(Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction SilentlyContinue)) {
        if ($pf.Name -match '^([A-Za-z]):') { $must.Add($Matches[1]) }
    }
    $optional = New-Object System.Collections.Generic.List[string]
    foreach ($p in $Path) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $full = [System.IO.Path]::GetFullPath($p)
        if ($full -match '^([A-Za-z]):') { $optional.Add($Matches[1]) }
    }
    $numbers = New-Object System.Collections.Generic.List[int]
    foreach ($l in ($must | Select-Object -Unique)) {
        $parts = @(Get-Partition -DriveLetter $l -ErrorAction SilentlyContinue)
        if ($parts.Count -eq 0) { throw "Cannot determine which disk hosts drive ${l}: (system drive / page file) - refusing to continue." }
        foreach ($pt in $parts) { $numbers.Add([int]$pt.DiskNumber) }
    }
    foreach ($l in ($optional | Select-Object -Unique)) {
        foreach ($pt in @(Get-Partition -DriveLetter $l -ErrorAction SilentlyContinue)) { $numbers.Add([int]$pt.DiskNumber) }
    }
    return @($numbers | Select-Object -Unique)
}

function Get-FreeDriveLetter {
    param([string[]]$Exclude = @())
    $used = @([System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpper() }) + @($Exclude | ForEach-Object { $_.ToUpper() })
    foreach ($c in [char[]]'ZYXWVUTSRQPONMLKJIHGFED') { if ($used -notcontains [string]$c) { return [string]$c } }
    throw 'No free drive letter available.'
}

function Invoke-Planned {
    <# Runs an action, or only prints it under -WhatIf (WhatIfPreference is inherited from the script). #>
    param([Parameter(Mandatory = $true)][string]$Description, [Parameter(Mandatory = $true)][scriptblock]$Action)
    if ($WhatIfPreference) { Write-Host "What if: $Description"; return }
    Write-Host "==> $Description"
    & $Action
}

function Mount-FwIso {
    <# Mounts the ISO read-only (also under -WhatIf: it is needed for the edition check and writes nothing). #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $img = Mount-DiskImage -ImagePath $Path -StorageType ISO -Access ReadOnly -PassThru -WhatIf:$false -Confirm:$false
    $vol = $img | Get-Volume
    if (-not $vol -or -not $vol.DriveLetter) { throw "ISO mounted but has no drive letter: $Path" }
    return [string]$vol.DriveLetter
}

function Find-InstallImage {
    param([Parameter(Mandatory = $true)][string]$IsoDrive)
    foreach ($n in 'install.wim', 'install.esd') {
        $p = "${IsoDrive}:\sources\$n"
        if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    }
    throw "Neither sources\install.wim nor sources\install.esd found on ${IsoDrive}: (split install.swm images are not supported)."
}

function New-StickLayout {
    <# GPT: ESP (FAT32, unlabeled) + 128 MB MSR + NTFS Windows partition - the order Rufus uses for
       Windows To Go and Microsoft prescribes for GPT disks (docs/RESEARCH.md, item 1). #>
    param([Parameter(Mandatory = $true)][int]$DiskNumber, [int]$EspSizeMB = 300)
    $esp = Get-FreeDriveLetter
    $win = Get-FreeDriveLetter -Exclude $esp
    Initialize-Disk -Number $DiskNumber -PartitionStyle GPT -ErrorAction Stop
    # Initialize-Disk silently creates a 16 MB MSR as the FIRST partition (seen in CI). A GPT disk must have exactly
    # one MSR and it belongs after the ESP, so remove the automatic one and create our own below.
    foreach ($auto in @(Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue | Where-Object { [string]$_.Type -eq 'Reserved' })) {
        Remove-Partition -DiskNumber $DiskNumber -PartitionNumber $auto.PartitionNumber -Confirm:$false
    }
    $p1 = New-Partition -DiskNumber $DiskNumber -Size ($EspSizeMB * 1MB) -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -DriveLetter $esp
    # No volume label on the ESP: Rufus documents that a label can keep a Windows To Go stick from booting.
    Format-Volume -Partition $p1 -FileSystem FAT32 -Confirm:$false | Out-Null
    New-Partition -DiskNumber $DiskNumber -Size 128MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' | Out-Null
    $p3 = New-Partition -DiskNumber $DiskNumber -UseMaximumSize -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -DriveLetter $win
    Format-Volume -Partition $p3 -FileSystem NTFS -NewFileSystemLabel 'FWFLASH' -Confirm:$false | Out-Null
    return [pscustomobject]@{ Esp = $esp; Windows = $win }
}

function Invoke-NativeChecked {
    param([Parameter(Mandatory = $true)][string]$File, [string[]]$Arguments = @())
    $out = & $File @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw ("{0} failed with exit code {1}:{2}{3}" -f $File, $LASTEXITCODE, [Environment]::NewLine, ($out -join [Environment]::NewLine)) }
    return $out
}

function Test-BcdbootOfflineSupport {
    <# Newer bcdboot builds know /offline (needed to build a BCD for an image that is not the running OS). #>
    return ((& bcdboot.exe /? 2>&1 | Out-String) -match '/offline')
}

function Install-BootFile {
    <# Host bcdboot (as Rufus: the image's own bcdboot caused problems), UEFI only, never /bootex
       (2023-CA boot files may not be accepted by a 2018 firmware), then disable WinRE like Rufus. #>
    param([Parameter(Mandatory = $true)][string]$WindowsDrive, [Parameter(Mandatory = $true)][string]$EspDrive)
    [void][System.IO.Directory]::CreateDirectory("${EspDrive}:\EFI\Microsoft\Boot")
    $bcdArgs = @("${WindowsDrive}:\Windows", '/s', "${EspDrive}:", '/f', 'UEFI')
    if (Test-BcdbootOfflineSupport) { $bcdArgs += '/offline' }
    Invoke-NativeChecked -File bcdboot.exe -Arguments $bcdArgs | Out-Null
    $fallback = "${EspDrive}:\EFI\Boot\bootx64.efi"
    $mgr = "${EspDrive}:\EFI\Microsoft\Boot\bootmgfw.efi"
    if (-not (Test-Path -LiteralPath $fallback)) {
        # With /s no NVRAM entry is written; the firmware of a removable boot device needs the fallback path.
        if (-not (Test-Path -LiteralPath $mgr)) { throw "bcdboot did not create $mgr" }
        [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $fallback))
        Copy-Item -LiteralPath $mgr -Destination $fallback -Force
    }
    $store = "${EspDrive}:\EFI\Microsoft\Boot\BCD"
    if (-not (Test-Path -LiteralPath $store)) { throw "bcdboot did not create $store" }
    Invoke-NativeChecked -File bcdedit.exe -Arguments @('/store', $store, '/set', '{default}', 'recoveryenabled', 'no') | Out-Null
}

function Set-OfflineImageTweak {
    <# Offline registry edits on the applied image (see docs/RESEARCH.md). #>
    param([Parameter(Mandatory = $true)][string]$WindowsDrive)
    $hive = "${WindowsDrive}:\Windows\System32\config\SYSTEM"
    if (-not (Test-Path -LiteralPath $hive)) { throw "SYSTEM hive not found: $hive" }
    $key = 'HKLM\FWFLASH_OFFLINE'
    Invoke-NativeChecked -File reg.exe -Arguments @('load', $key, $hive) | Out-Null
    try {
        # Internal disks stay online: client default SanPolicy 1 (OnlineAll). A DISM-applied image already has it;
        # setting it explicitly also overrides SanPolicy 4 if a Rufus "Windows To Go" stick was built with
        # "Prevent Windows To Go from accessing internal disks" ticked (-PostProcessOnly path).
        # Offline hives have no CurrentControlSet -> ControlSet001.
        Invoke-NativeChecked -File reg.exe -Arguments @('add', "$key\ControlSet001\Services\partmgr\Parameters", '/v', 'SanPolicy', '/t', 'REG_DWORD', '/d', '1', '/f') | Out-Null
        # No automatic BitLocker / device encryption on first boot (also set in unattend.xml).
        Invoke-NativeChecked -File reg.exe -Arguments @('add', "$key\ControlSet001\Control\BitLocker", '/v', 'PreventDeviceEncryption', '/t', 'REG_DWORD', '/d', '1', '/f') | Out-Null
    }
    finally {
        [gc]::Collect(); [gc]::WaitForPendingFinalizers()
        for ($i = 0; $i -lt 10; $i++) {
            & reg.exe unload $key 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { break }
            Start-Sleep -Milliseconds 500
        }
        if ($LASTEXITCODE -ne 0) { Write-Warning "Could not unload $key - reboot or run: reg unload $key" }
    }
}

function Test-TailscaleMsi {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Tailscale MSI not found: $Path" }
    if ([IO.Path]::GetExtension($Path) -ne '.msi') { throw "Tailscale installer must be an .msi: $Path" }
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Tailscale') {
        throw "The MSI is not validly signed by Tailscale (status: $($sig.Status)). Download it again from https://pkgs.tailscale.com/stable/#windows"
    }
}

function Write-FileText {
    param([string]$Path, [string]$Text, [bool]$Bom)
    $dir = Split-Path -Parent $Path
    [void][System.IO.Directory]::CreateDirectory($dir)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($Bom)))
}

#endregion

#region ---- main ------------------------------------------------------------------------

$secretValues = New-Object System.Collections.Generic.List[string]
$script:TempDir = $null
$script:MountedIso = $null
$script:MountedVhdx = $null
$script:LettersToRelease = @()

try {
    Write-Host "New-FwFlashStick $script:ToolVersion  mode=$($PSCmdlet.ParameterSetName)$(if ($WhatIfPreference) { '  (WhatIf: no changes will be made)' })"
    Test-Prerequisite

    # ---- inputs -------------------------------------------------------------------------
    if ($IsoPath -and $IsoUrl) { throw 'Give either -IsoPath or -IsoUrl, not both.' }
    if (-not $IsoPath -and -not $IsoUrl) { throw 'Give -IsoPath (local ISO) or -IsoUrl (download, see docs/CLOUDFLARE.md).' }
    if (-not $IsoUrl -and ($IsoSha256 -or $IsoToken -or $IsoCacheDir)) { throw '-IsoSha256, -IsoToken and -IsoCacheDir only apply together with -IsoUrl.' }
    if ($IsoUrl) {
        $fetcher = Join-Path $PSScriptRoot 'Get-FwFlashIso.ps1'
        if (-not (Test-Path -LiteralPath $fetcher -PathType Leaf)) { throw "Get-FwFlashIso.ps1 not found next to the builder: $fetcher" }
        $fetch = @{ Url = $IsoUrl; WhatIf = $false; Confirm = $false }
        if ($IsoSha256)   { $fetch.Sha256 = $IsoSha256 }
        if ($IsoToken)    { $fetch.Token = $IsoToken }
        if ($IsoCacheDir) { $fetch.OutputDir = $IsoCacheDir }
        Write-Host 'Fetching the ISO from the image host (Get-FwFlashIso.ps1) ...'
        $IsoPath = @(& $fetcher @fetch) | Where-Object { $_ -is [string] } | Select-Object -Last 1
        if (-not $IsoPath) { throw 'Get-FwFlashIso.ps1 returned no ISO path.' }
    }
    if (-not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) { throw "ISO not found: $IsoPath" }
    $isoFull = (Resolve-Path -LiteralPath $IsoPath).ProviderPath
    $templateDir = Join-Path $PSScriptRoot 'templates'
    $requiredTemplates = @('unattend.xml', 'firstlogon.ps1')
    if ($HpFirmwareDir) { $requiredTemplates += 'fwupdate.ps1' }
    foreach ($t in $requiredTemplates) {
        if (-not (Test-Path -LiteralPath (Join-Path $templateDir $t))) { throw "Template missing: $(Join-Path $templateDir $t)" }
    }
    if ($PayloadDir -and -not (Test-Path -LiteralPath $PayloadDir -PathType Container)) { throw "PayloadDir not found: $PayloadDir" }
    if ($HpFirmwareDir) {
        if (-not (Test-Path -LiteralPath $HpFirmwareDir -PathType Container)) { throw "HpFirmwareDir not found: $HpFirmwareDir" }
        if (-not (Test-Path -LiteralPath (Join-Path $HpFirmwareDir 'manifest.json') -PathType Leaf)) {
            throw "HpFirmwareDir has no manifest.json (create it with Get-HpFirmwarePayload.ps1): $HpFirmwareDir"
        }
    }
    if (-not $InputLocale) { $InputLocale = $Locale }

    if ($AdminPassword) { $adminPlain = ConvertFrom-SecureStringPlain $AdminPassword }
    elseif ($WhatIfPreference) { $adminPlain = 'WhatIf-only-Placeholder-1' }   # keep -WhatIf non-interactive
    else {
        $p1 = Read-Host -AsSecureString "Password for local admin '$AdminUser'"
        $p2 = Read-Host -AsSecureString 'Repeat password'
        $adminPlain = ConvertFrom-SecureStringPlain $p1
        if ($adminPlain -cne (ConvertFrom-SecureStringPlain $p2)) { throw 'Passwords do not match.' }
    }
    if ($adminPlain.Length -lt 8) { throw 'Admin password must have at least 8 characters (NLA does not accept blank or trivially short passwords).' }
    if ($adminPlain -match '[\x00-\x1F]') { throw 'Admin password must not contain control characters.' }
    $secretValues.Add($adminPlain)

    $tsKeyPlain = ''
    if ($TailscaleAuthKey) {
        $tsKeyPlain = ConvertFrom-SecureStringPlain $TailscaleAuthKey
        if ([string]::IsNullOrWhiteSpace($tsKeyPlain) -or $tsKeyPlain -match '[\x00-\x1F\s]') { throw 'Tailscale auth key is empty or contains whitespace/control characters.' }
        $secretValues.Add($tsKeyPlain)
        if (-not $TailscaleMsiPath) { throw '-TailscaleAuthKey needs -TailscaleMsiPath (download: https://pkgs.tailscale.com/stable/#windows).' }
    }
    if ($TailscaleMsiPath) { Test-TailscaleMsi -Path $TailscaleMsiPath }

    # ---- render + validate templates BEFORE touching any disk ---------------------------
    $script:TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('fwflash-' + [guid]::NewGuid().ToString('N'))
    [void][System.IO.Directory]::CreateDirectory($script:TempDir)   # scratch space: must exist even under -WhatIf
    $unattendText = Expand-Template -Escape Xml -Template (Get-Content -LiteralPath (Join-Path $templateDir 'unattend.xml') -Raw -Encoding UTF8) -Values @{
        COMPUTER_NAME  = $ComputerName
        ADMIN_USER     = $AdminUser
        ADMIN_PASSWORD = $adminPlain
        LOCALE         = $Locale
        INPUT_LOCALE   = $InputLocale
        TIME_ZONE      = $TimeZone
    }
    Test-RenderedXml -Text $unattendText
    $firstLogonText = Expand-Template -Escape PowerShell -Template (Get-Content -LiteralPath (Join-Path $templateDir 'firstlogon.ps1') -Raw -Encoding UTF8) -Values @{
        TAILSCALE_AUTHKEY  = $tsKeyPlain
        TAILSCALE_HOSTNAME = $TailscaleHostname
        NTFY_TOPIC         = [string]$NtfyTopic
    }
    Test-RenderedPowerShell -Text $firstLogonText
    $renderedUnattend  = Join-Path $script:TempDir 'unattend.xml'
    $renderedFirstLogon = Join-Path $script:TempDir 'firstlogon.ps1'
    Write-FileText -Path $renderedUnattend -Text $unattendText -Bom $false
    Write-FileText -Path $renderedFirstLogon -Text $firstLogonText -Bom $true
    if ($HpFirmwareDir) {
        $fwUpdateText = Get-Content -LiteralPath (Join-Path $templateDir 'fwupdate.ps1') -Raw -Encoding UTF8
        Test-RenderedPowerShell -Text $fwUpdateText     # the runner has no placeholders; this checks that it parses
        $renderedFwUpdate = Join-Path $script:TempDir 'fwupdate.ps1'
        Write-FileText -Path $renderedFwUpdate -Text $fwUpdateText -Bom $true
    }
    Write-Host 'Templates rendered and validated (XML well-formed, PowerShell parses, no placeholders left).'

    $hostDisks = @(Get-HostDiskNumber -Path @($isoFull, $PayloadDir, $HpFirmwareDir, $TailscaleMsiPath, $PSScriptRoot, $script:TempDir))

    # ---- locate / verify the target ----------------------------------------------------
    $windowsDrive = $null
    $espDrive = $null
    $snapshot = $null
    $targetLabel = $null
    $isDiskMode = $PSCmdlet.ParameterSetName -eq 'Disk'

    if ($PSCmdlet.ParameterSetName -eq 'PostProcess') {
        $windowsDrive = $WindowsDriveLetter.Substring(0, 1).ToUpper()
        if ($windowsDrive -eq $env:SystemDrive.Substring(0, 1).ToUpper()) { throw "Refusing to modify the running system drive ${windowsDrive}:." }
        if (-not (Test-Path -LiteralPath "${windowsDrive}:\Windows\System32\config\SYSTEM")) { throw "${windowsDrive}: does not contain an offline Windows installation." }
        $part = @(Get-Partition -DriveLetter $windowsDrive -ErrorAction Stop)[0]
        $targetDisk = Get-Disk -Number $part.DiskNumber
        Assert-SafeTargetDisk -Disk $targetDisk -HostDiskNumber $hostDisks -Force:$Force -AllowVirtual
        $targetLabel = "volume ${windowsDrive}: on disk $($targetDisk.Number) ($($targetDisk.FriendlyName))"
    }
    elseif ($isDiskMode) {
        $targetDisk = Get-Disk -Number $TargetDiskNumber
        $targetParts = @(Get-Partition -DiskNumber $TargetDiskNumber -ErrorAction SilentlyContinue)
        Assert-SafeTargetDisk -Disk $targetDisk -HostDiskNumber $hostDisks -Force:$Force
        $snapshot = Get-DiskSnapshot -Disk $targetDisk -Partition $targetParts
        $targetLabel = "disk $($snapshot.Number): $($snapshot.Model), serial '$($snapshot.SerialNumber)', {0:N1} GB" -f ($snapshot.Size / 1e9)
        Write-Host ''
        Write-Host 'TARGET DISK (everything on it will be ERASED):'
        Write-Host "  Number : $($snapshot.Number)"
        Write-Host "  Model  : $($snapshot.Model)"
        Write-Host "  Serial : $($snapshot.SerialNumber)"
        Write-Host ("  Size   : {0:N1} GB   Bus: {1}" -f ($snapshot.Size / 1e9), $snapshot.BusType)
        if ($targetParts.Count -eq 0) { Write-Host '  Partitions: none' }
        foreach ($tp in $targetParts) {
            $vl = ''; if ($tp.DriveLetter) { $vl = "$($tp.DriveLetter):" }
            Write-Host ("  Partition {0}: {1,8:N1} GB  {2}  {3}" -f $tp.PartitionNumber, ($tp.Size / 1e9), $tp.Type, $vl)
        }
        Write-Host ''
    }
    else {
        if (Test-Path -LiteralPath $VhdxPath) { throw "VHDX already exists, refusing to overwrite: $VhdxPath" }
        $vhdxDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($VhdxPath))
        if (-not (Test-Path -LiteralPath $vhdxDir -PathType Container)) { throw "Folder for the VHDX does not exist: $vhdxDir" }
        $targetLabel = "new VHDX $VhdxPath ($VhdxSizeGB GB)"
    }

    # ---- ISO / edition (read-only; also under -WhatIf) ---------------------------------
    $imageIndex = $null
    $isoDrive = $null
    if ($PSCmdlet.ParameterSetName -ne 'PostProcess') {
        $isoDrive = Mount-FwIso -Path $isoFull
        $script:MountedIso = $isoFull
        $installImage = Find-InstallImage -IsoDrive $isoDrive
        $images = @(Get-WindowsImage -ImagePath $installImage)
        $imageIndex = Resolve-WimEdition -Image $images -Edition $Edition
        $info = Get-WindowsImage -ImagePath $installImage -Index $imageIndex
        Write-Host ("Image: {0} (index {1}) from {2}" -f $info.ImageName, $imageIndex, (Split-Path -Leaf $installImage))
        if ($info.PSObject.Properties.Name -contains 'Languages' -and $info.Languages -and
            -not (@($info.Languages) | Where-Object { $_ -ieq $Locale })) {
            Write-Warning ("Locale '$Locale' is not among the image languages ($(@($info.Languages) -join ', ')); setup may reject the UILanguage. Use -Locale with an installed language.")
        }
    }

    # ---- confirmation (the typed serial IS the confirmation for a disk wipe) ------------
    if ($isDiskMode) {
        if ($WhatIfPreference) {
            Write-Host "What if: would ask the operator to type the serial number '$($snapshot.SerialNumber)' of disk $($snapshot.Number)."
        }
        else {
            $confirmOff = $PSBoundParameters.ContainsKey('Confirm') -and -not $PSBoundParameters['Confirm']
            if (-not $confirmOff) { Confirm-TargetSerial -Snapshot $snapshot }
            $ConfirmPreference = 'None'    # serial already typed; avoid a second y/n prompt
        }
    }
    if (-not $PSCmdlet.ShouldProcess($targetLabel, 'Build Windows target') -and -not $WhatIfPreference) {
        Write-Host 'Cancelled - nothing was changed.'
        return
    }

    # ---- build ---------------------------------------------------------------------------
    if ($isDiskMode) {
        Invoke-Planned "Re-read disk by UniqueId '$($snapshot.UniqueId)', verify unchanged, then Clear-Disk -Number $($snapshot.Number) -RemoveData -RemoveOEM" {
            $fresh = Get-Disk -UniqueId $snapshot.UniqueId -ErrorAction Stop
            $freshParts = @(Get-Partition -DiskNumber $fresh.Number -ErrorAction SilentlyContinue)
            Assert-DiskUnchanged -Expected $snapshot -Current (Get-DiskSnapshot -Disk $fresh -Partition $freshParts)
            Assert-SafeTargetDisk -Disk $fresh -HostDiskNumber $hostDisks -Force:$Force
            Clear-Disk -Number $fresh.Number -RemoveData -RemoveOEM -Confirm:$false
        }
        Invoke-Planned 'Create GPT: EFI system partition 300 MB FAT32 (no label), MSR 128 MB, NTFS Windows partition (rest of disk)' {
            $script:Layout = New-StickLayout -DiskNumber $snapshot.Number
            $vol = Get-Volume -DriveLetter $script:Layout.Windows -ErrorAction SilentlyContinue
            if ($vol -and [string]$vol.DriveType -eq 'Removable') {
                Write-Warning ('This stick reports itself as REMOVABLE media. Windows may then run as a "portable OS" ' +
                    '(no Store, no Reset) and flash sticks are often too slow for a usable system; a USB SSD is recommended (README).')
            }
        }
        if (-not $WhatIfPreference) { $espDrive = $script:Layout.Esp; $windowsDrive = $script:Layout.Windows; $script:LettersToRelease = @($espDrive, $windowsDrive) }
    }
    elseif ($PSCmdlet.ParameterSetName -eq 'Vhdx') {
        Invoke-Planned "Create VHDX '$VhdxPath' ($VhdxSizeGB GB, dynamic), attach it, create the same GPT layout" {
            $full = [System.IO.Path]::GetFullPath($VhdxPath)
            if (Get-Command New-VHD -ErrorAction SilentlyContinue) {
                New-VHD -Path $full -SizeBytes ([uint64]$VhdxSizeGB * 1GB) -Dynamic | Out-Null
            }
            else {
                $dp = Join-Path $script:TempDir 'mkvhdx.txt'
                Set-Content -LiteralPath $dp -Value ("create vdisk file=`"$full`" maximum=$($VhdxSizeGB * 1024) type=expandable") -Encoding ASCII
                Invoke-NativeChecked -File diskpart.exe -Arguments @('/s', $dp) | Out-Null
            }
            $script:MountedVhdx = $full
            Mount-DiskImage -ImagePath $full -StorageType VHDX -Access ReadWrite | Out-Null
            $vd = Get-DiskImage -ImagePath $full | Get-Disk
            Assert-SafeTargetDisk -Disk $vd -HostDiskNumber $hostDisks -AllowVirtual
            $script:Layout = New-StickLayout -DiskNumber $vd.Number
        }
        if (-not $WhatIfPreference) { $espDrive = $script:Layout.Esp; $windowsDrive = $script:Layout.Windows }
    }

    if ($PSCmdlet.ParameterSetName -ne 'PostProcess') {
        Invoke-Planned "Expand-WindowsImage '$Edition' (index $imageIndex) to the Windows partition" {
            Expand-WindowsImage -ImagePath $installImage -Index $imageIndex -ApplyPath "${windowsDrive}:\" -ErrorAction Stop | Out-Null
        }
        Invoke-Planned 'bcdboot <W>:\Windows /s <ESP>: /f UEFI [/offline], verify \EFI\Boot\bootx64.efi, bcdedit recoveryenabled no' {
            Install-BootFile -WindowsDrive $windowsDrive -EspDrive $espDrive
        }
    }

    Invoke-Planned 'Offline registry tweaks: partmgr SanPolicy=1 (internal disks online), BitLocker PreventDeviceEncryption=1' { Set-OfflineImageTweak -WindowsDrive $windowsDrive }

    # ---- inject ---------------------------------------------------------------------------
    $injected = New-Object System.Collections.Generic.List[string]
    Invoke-Planned 'Write \Windows\Panther\unattend.xml and \Setup\firstlogon.ps1' {
        New-Item -ItemType Directory -Path "${windowsDrive}:\Windows\Panther", "${windowsDrive}:\Setup" -Force | Out-Null
        Copy-Item -LiteralPath $renderedUnattend -Destination "${windowsDrive}:\Windows\Panther\unattend.xml" -Force -ErrorAction Stop
        Copy-Item -LiteralPath $renderedFirstLogon -Destination "${windowsDrive}:\Setup\firstlogon.ps1" -Force -ErrorAction Stop
    }
    $injected.Add('\Windows\Panther\unattend.xml'); $injected.Add('\Setup\firstlogon.ps1')
    if ($TailscaleMsiPath) {
        Invoke-Planned 'Copy Tailscale MSI to \Setup\tailscale.msi' { Copy-Item -LiteralPath $TailscaleMsiPath -Destination "${windowsDrive}:\Setup\tailscale.msi" -Force }
        $injected.Add('\Setup\tailscale.msi')
    }
    if ($PayloadDir) {
        Invoke-Planned "Copy payload '$PayloadDir' to \Setup\DiskMaster\" {
            $dst = "${windowsDrive}:\Setup\DiskMaster"
            New-Item -ItemType Directory -Path $dst -Force | Out-Null
            Copy-Item -Path (Join-Path $PayloadDir '*') -Destination $dst -Recurse -Force
        }
        $injected.Add('\Setup\DiskMaster\*')
    }
    if ($HpFirmwareDir) {
        Invoke-Planned "Copy HP firmware payload '$HpFirmwareDir' to \Setup\HpFirmware\ and write \Setup\fwupdate.ps1" {
            $dst = "${windowsDrive}:\Setup\HpFirmware"
            New-Item -ItemType Directory -Path $dst -Force | Out-Null
            Copy-Item -Path (Join-Path $HpFirmwareDir '*') -Destination $dst -Recurse -Force
            Copy-Item -LiteralPath $renderedFwUpdate -Destination "${windowsDrive}:\Setup\fwupdate.ps1" -Force -ErrorAction Stop
        }
        $injected.Add('\Setup\HpFirmware\*'); $injected.Add('\Setup\fwupdate.ps1')
    }
    $buildInfo = @(
        'FWFLASH build information (contains no secrets)'
        "Built (UTC)  : $([DateTime]::UtcNow.ToString('s'))Z"
        "Tool version : $script:ToolVersion"
        "ISO          : $(Split-Path -Leaf $isoFull)"
        "Edition      : $Edition$(if ($PSCmdlet.ParameterSetName -eq 'PostProcess') { ' (as given, not verified: PostProcess mode)' })"
        "Mode         : $($PSCmdlet.ParameterSetName)"
        "Computer name: $ComputerName"
        "Admin user   : $AdminUser"
        "Locale / TZ  : $Locale / $TimeZone"
        "Tailscale    : $(if ($tsKeyPlain) { "configured, hostname $TailscaleHostname" } else { 'not configured' })"
        "HP firmware  : $(if ($HpFirmwareDir) { 'payload copied to \Setup\HpFirmware (nothing is flashed automatically)' } else { 'none' })"
    ) -join "`r`n"
    Invoke-Planned 'Write \Setup\BUILDINFO.txt' { Write-FileText -Path "${windowsDrive}:\Setup\BUILDINFO.txt" -Text $buildInfo -Bom $false }
    $injected.Add('\Setup\BUILDINFO.txt')
    if (-not $WhatIfPreference -and $windowsDrive) { Write-VolumeCache -DriveLetter $windowsDrive }

    # ---- summary --------------------------------------------------------------------------
    Write-Host ''
    Write-Host '================ SUMMARY ================'
    Write-Host "Target      : $targetLabel"
    if ($WhatIfPreference) { Write-Host 'Result      : WhatIf - all checks passed, nothing was written.' }
    else {
        if ($espDrive) { Write-Host "Layout      : ESP ${espDrive}: (FAT32, 300 MB) | MSR 128 MB | Windows ${windowsDrive}: (NTFS)" }
        else { Write-Host "Volume      : Windows ${windowsDrive}: (existing, not re-imaged)" }
        Write-Host "Injected    : $($injected -join ', ')"
    }
    Write-Host "Edition     : $Edition   Computer: $ComputerName   Admin: $AdminUser   Password: ********"
    Write-Host "Tailscale   : $(if ($tsKeyPlain) { "yes (hostname $TailscaleHostname, key ********)" } else { 'no' })"
    Write-Host ''
    Write-Host 'Next steps:'
    Write-Host '  1. Eject the stick, put it in the target, set UEFI to boot USB first (see README).'
    Write-Host '  2. Wait for first boot + setup (several minutes), then: mstsc /v:<name or IP>'
    Write-Host '  3. WARNING: the stick holds the admin password and Tailscale key in PLAINTEXT.'
    Write-Host '     Revoke the Tailscale key afterwards and WIPE the stick (Clear-Disk / diskpart clean all).'
}
catch {
    $msg = Hide-Secret -Text $_.Exception.Message -Secret $secretValues.ToArray()
    throw $msg    # re-thrown as plain text so the original (unmasked) exception is never printed
}
finally {
    foreach ($l in @($script:LettersToRelease)) {
        try { Get-Partition -DriveLetter $l -ErrorAction SilentlyContinue | Remove-PartitionAccessPath -AccessPath "${l}:\" -ErrorAction SilentlyContinue } catch { }
    }
    if ($script:MountedVhdx) { try { Dismount-DiskImage -ImagePath $script:MountedVhdx -ErrorAction SilentlyContinue | Out-Null } catch { } }
    if ($script:MountedIso)  { try { Dismount-DiskImage -ImagePath $script:MountedIso  -ErrorAction SilentlyContinue | Out-Null } catch { } }
    if ($script:TempDir -and (Test-Path -LiteralPath $script:TempDir)) {
        Remove-Item -LiteralPath $script:TempDir -Recurse -Force -ErrorAction SilentlyContinue -WhatIf:$false
    }
}

#endregion
