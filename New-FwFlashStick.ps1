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
    Windows ISO file.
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
.PARAMETER Force
    Relaxes the disk SIZE window only (8 GB minimum, no maximum). Never the other checks.
.EXAMPLE
    .\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -TargetDiskNumber 3 -WhatIf
    Runs all checks against disk 3 and prints what would happen; changes nothing.
.EXAMPLE
    .\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -VhdxPath C:\vm\fw.vhdx -TailscaleAuthKey (Read-Host -AsSecureString)
.EXAMPLE
    .\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -PostProcessOnly -WindowsDriveLetter E
.NOTES
    Requires an elevated Windows PowerShell 5.1+ on Windows 10/11 x64.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High', DefaultParameterSetName = 'Disk')]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$IsoPath,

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

    [securestring]$AdminPassword,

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

    [securestring]$TailscaleAuthKey,

    [ValidatePattern('^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$')]
    [string]$TailscaleHostname = 'fwflash',

    [string]$TailscaleMsiPath,

    [ValidatePattern('^[A-Za-z0-9_-]{1,64}$')]
    [string]$NtfyTopic,

    [string]$PayloadDir,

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
       -Force relaxes the SIZE window only. #>
    param(
        [Parameter(Mandatory = $true)]$Disk,
        [int[]]$HostDiskNumber = @(),
        [switch]$Force
    )
    $problems = New-Object System.Collections.Generic.List[string]
    if ([string]$Disk.BusType -ne 'USB') { $problems.Add("BusType is '$($Disk.BusType)', not 'USB'.") }
    if ($Disk.IsBoot)   { $problems.Add('Disk is flagged IsBoot.') }
    if ($Disk.IsSystem) { $problems.Add('Disk is flagged IsSystem.') }
    if (@($HostDiskNumber) -contains [int]$Disk.Number) {
        $problems.Add('Disk hosts the running OS, the page file, the ISO or a payload source.')
    }
    $size = [double]$Disk.Size
    if ($Force) {
        if ($size -lt $script:ForceMinDiskBytes) {
            $problems.Add(('Size {0:N1} GB is below the absolute minimum of {1:N0} GB (even with -Force).' -f ($size / 1e9), ($script:ForceMinDiskBytes / 1e9)))
        }
    }
    elseif ($size -lt $script:MinDiskBytes -or $size -gt $script:MaxDiskBytes) {
        $problems.Add(('Size {0:N1} GB is outside {1:N0}..{2:N0} GB (-Force relaxes only this).' -f ($size / 1e9), ($script:MinDiskBytes / 1e9), ($script:MaxDiskBytes / 1e9)))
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

#region MAIN-PLACEHOLDER
#endregion
