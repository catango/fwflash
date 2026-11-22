<#
.SYNOPSIS
    Downloads and verifies the HP BIOS / firmware package for a ProDesk 600 G4 Desktop Mini on the BUILD PC.
.DESCRIPTION
    Fetches one HP SoftPaq (default sp156656, "HP Firmware Pack (Q22)", BIOS 02.30.00, platform 83EF) from
    ftp.hp.com, verifies it, unpacks the flash tool and writes manifest.json. The folder is then given to
    New-FwFlashStick.ps1 with -HpFirmwareDir. Nothing is flashed here and the target machine needs no internet.

    Verification (the script stops on the first failure):
      * the SoftPaq's CVA file must list the platform ID, the SoftPaq number and a SHA256;
      * the downloaded SoftPaq must match the CVA SHA256 and, when known, the SHA256 pinned in this script;
      * the cabinet embedded in the SoftPaq is carved out and unpacked with the Windows built-in expand.exe;
      * the BIOS image inside must match the checksum HP publishes in https://ftp.hp.com/pub/pcbios/<ID>/<ID>.xml
        (a warning when HP lists no checksum for that version).
    No external module (HP CMSL, HP Image Assistant) is used.
.PARAMETER OutputDir
    Folder to create or refresh. Give it to New-FwFlashStick.ps1 -HpFirmwareDir.
.PARAMETER PlatformId
    HP system board ID, 4 hex digits (default 83EF = ProDesk 600 G4 DM).
.PARAMETER BiosSoftPaq
    SoftPaq number (default sp156656). The CVA must list the platform ID.
.PARAMETER ExpectedSha256
    Optional pin for the SoftPaq SHA256. Defaults to the value verified for sp156656; required to be
    given explicitly for any other SoftPaq if you want more than the CVA's own checksum.
.PARAMETER MirrorDir
    Read spNNNNNN.cva / spNNNNNN.exe / <ID>.xml from this folder instead of ftp.hp.com (offline build PC,
    internal mirror, tests).
.PARAMETER Force
    Download again even when a verified copy is already in OutputDir.
.EXAMPLE
    .\Get-HpFirmwarePayload.ps1 -OutputDir .\hp-fw -WhatIf
    Resolves and verifies the package metadata and prints what would be downloaded; writes nothing.
.EXAMPLE
    .\Get-HpFirmwarePayload.ps1 -OutputDir .\hp-fw
    .\New-FwFlashStick.ps1 -IsoPath D:\Win11.iso -TargetDiskNumber 3 -HpFirmwareDir .\hp-fw
.NOTES
    Windows PowerShell 5.1 or newer. Unpacking needs Windows (expand.exe).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$OutputDir,

    [ValidatePattern('^[0-9A-Fa-f]{4}$')]
    [string]$PlatformId = '83EF',

    [ValidatePattern('^[Ss][Pp][0-9]{5,6}$')]
    [string]$BiosSoftPaq = 'sp156656',

    [ValidatePattern('^[0-9A-Fa-f]{64}$')]
    [string]$ExpectedSha256,

    [string]$MirrorDir,

    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ToolVersion = '1.0.0'
$script:HpFtp = 'https://ftp.hp.com/pub'

# SHA256 values verified by the author (CVA and a download hash, 2026-11-22). A pin protects against a
# CVA that was replaced together with its SoftPaq.
$script:KnownSoftPaqSha256 = @{
    'SP156656' = 'AE11FA3337DD8BDD6665053B35099B513E5DC40263DBE32A4FB1DFDD049FD128'
}

#region ---- pure helpers (unit tested; no side effects) ---------------------------------

function Get-SoftPaqFolderName {
    <# HP stores SoftPaqs in folders of 500: sp156656 -> sp156501-157000. #>
    param([Parameter(Mandatory = $true)][string]$SoftPaq)
    if ($SoftPaq -notmatch '^[Ss][Pp]([0-9]{5,6})$') { throw "Not a SoftPaq number: $SoftPaq" }
    $n = [int]$Matches[1]
    $start = ([math]::Floor(($n - 1) / 500)) * 500 + 1
    return ('sp{0}-{1}' -f $start, ($start + 499))
}

function ConvertFrom-Cva {
    <# Parses an HP CVA (INI style) file into the few fields that matter here. #>
    param([Parameter(Mandatory = $true)][string]$Text)
    $section = ''
    $kv = @{}
    $sysIds = New-Object System.Collections.Generic.List[string]
    $codes = [ordered]@{}
    foreach ($raw in ($Text -split "`r?`n")) {
        $line = $raw.Trim()
        if ($line -match '^\[(.+)\]$') { $section = $Matches[1]; continue }
        if ($section -eq 'ReturnCode') {
            if ($line -match '^(\d+):([A-Za-z]+):([A-Za-z]*)=(.*)$') {
                $codes[$Matches[1]] = [pscustomobject]@{ State = $Matches[2]; Reboot = $Matches[3]; Text = $Matches[4].Trim() }
            }
            continue
        }
        if ($line -match '^([^=\s][^=]*?)\s*=\s*(.*)$') {
            $k = $Matches[1]; $v = $Matches[2]
            if ($section -eq 'System Information' -and $k -match '^SysId\d+$') {
                if ($v -match '^0[xX]([0-9A-Fa-f]{1,4})$') { $sysIds.Add($Matches[1].PadLeft(4, '0').ToUpperInvariant()) }
                continue
            }
            $key = $section + '/' + $k
            if (-not $kv.ContainsKey($key)) { $kv[$key] = $v }
        }
    }
    $get = { param($k) if ($kv.ContainsKey($k)) { $kv[$k] } else { '' } }
    $silent = & $get 'Install Execution/SilentInstall'
    return [pscustomobject]@{
        Title        = & $get 'Software Title/US'
        Version      = & $get 'General/Version'
        Category     = & $get 'General/Category'
        MustReboot   = ((& $get 'General/SystemMustBeRebooted') -eq '1')
        SoftPaq      = (& $get 'Softpaq/SoftpaqNumber').ToUpperInvariant()
        Sha256       = (& $get 'Softpaq/SoftPaqSHA256').ToUpperInvariant()
        SysIds       = $sysIds.ToArray()
        SilentInstall = $silent
        ReturnCodes  = $codes
    }
}

function Assert-CvaMatches {
    <# The CVA must describe the SoftPaq we asked for, for the platform we asked for. #>
    param(
        [Parameter(Mandatory = $true)]$Cva,
        [Parameter(Mandatory = $true)][string]$SoftPaq,
        [Parameter(Mandatory = $true)][string]$PlatformId
    )
    if ($Cva.SoftPaq -ne $SoftPaq.ToUpperInvariant()) { throw "CVA describes $($Cva.SoftPaq), not $SoftPaq." }
    if ($Cva.SysIds -notcontains $PlatformId.ToUpperInvariant()) {
        throw "CVA for $SoftPaq does not list platform $PlatformId (lists: $($Cva.SysIds -join ', ')). Refusing: wrong-platform BIOS."
    }
    if ($Cva.Category -ne 'BIOS') { throw "CVA category is '$($Cva.Category)', expected 'BIOS'." }
    if ($Cva.Sha256 -notmatch '^[0-9A-F]{64}$') { throw 'CVA has no valid SHA256.' }
    if (-not $Cva.Version) { throw 'CVA has no version.' }
    if (-not $Cva.SilentInstall) { throw 'CVA has no SilentInstall command.' }
}

function Find-EmbeddedCab {
    <# Finds the Microsoft cabinet appended to an HP SoftPaq self-extractor. A candidate must have a valid
       header: version 1.3, at least one folder, and a size that fits in the file. The wrapper's own code
       contains the text "MSCF" too, so unchecked matches would be wrong. #>
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    $pos = 0
    while ($pos -ge 0 -and $pos -lt $Bytes.Length - 36) {
        $pos = [Array]::IndexOf($Bytes, [byte]0x4D, $pos)
        if ($pos -lt 0 -or $pos -gt $Bytes.Length - 36) { break }
        if ($Bytes[$pos + 1] -eq 0x53 -and $Bytes[$pos + 2] -eq 0x43 -and $Bytes[$pos + 3] -eq 0x46) {
            $reserved = [BitConverter]::ToUInt32($Bytes, $pos + 4)
            $size = [BitConverter]::ToUInt32($Bytes, $pos + 8)
            $minor = $Bytes[$pos + 24]; $major = $Bytes[$pos + 25]
            $folders = [BitConverter]::ToUInt16($Bytes, $pos + 26)
            if ($reserved -eq 0 -and $major -eq 1 -and $minor -eq 3 -and $folders -ge 1 -and
                $size -ge 36 -and ([long]$pos + [long]$size) -le $Bytes.Length) {
                return [pscustomobject]@{ Offset = $pos; Length = [long]$size }
            }
        }
        $pos++
    }
    return $null
}

function Get-ExpectedBinHash {
    <# Looks up the BIOS image checksum HP publishes for a version in <ID>.xml. Prefers the strongest
       algorithm HP lists (older releases only list MD5 and SHA384). Returns $null if there is no entry. #>
    param(
        [Parameter(Mandatory = $true)][string]$XmlText,
        [Parameter(Mandatory = $true)][string]$Version
    )
    $doc = New-Object System.Xml.XmlDocument
    $doc.XmlResolver = $null
    $doc.LoadXml($XmlText)
    $rel = @($doc.SelectNodes('//Rel') | Where-Object { $_.GetAttribute('Ver') -eq $Version })
    if ($rel.Count -eq 0) { return $null }
    $r = $rel[0]
    foreach ($alg in 'Sha384', 'Sha256') {
        $h = $r.GetAttribute($alg)
        if ($h) { return [pscustomobject]@{ Algorithm = $alg.ToUpperInvariant(); Hash = $h.ToUpperInvariant(); Bin = $r.GetAttribute('Bin') } }
    }
    $m = $r.GetAttribute('Md5')
    if ($m) { return [pscustomobject]@{ Algorithm = 'MD5'; Hash = $m.ToUpperInvariant(); Bin = $r.GetAttribute('Bin') } }
    return $null
}

#endregion

#region ---- environment (network, files, expand.exe) ------------------------------------

function Get-HpText {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][string]$Url)
    if ($MirrorDir) {
        $p = Join-Path $MirrorDir $Name
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "Not in MirrorDir: $p" }
        return [IO.File]::ReadAllText($p)
    }
    # Content is a byte[] for unknown media types (HP serves .cva that way): decode the raw stream as text.
    $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -ErrorAction Stop
    $ms = $r.RawContentStream
    [void]$ms.Seek(0, [IO.SeekOrigin]::Begin)
    $reader = New-Object IO.StreamReader($ms, [Text.Encoding]::UTF8, $true)
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Save-HpFile {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][string]$Url, [Parameter(Mandatory = $true)][string]$Path)
    if ($MirrorDir) {
        $p = Join-Path $MirrorDir $Name
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "Not in MirrorDir: $p" }
        Copy-Item -LiteralPath $p -Destination $Path -Force
        return
    }
    $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'   # Windows PowerShell 5.1 is very slow with the bar
    try {
        for ($i = 1; $i -le 3; $i++) {
            try { Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing -ErrorAction Stop; return }
            catch { if ($i -eq 3) { throw }; Write-Warning "Download attempt $i failed: $($_.Exception.Message)"; Start-Sleep -Seconds (5 * $i) }
        }
    }
    finally { $ProgressPreference = $old }
}

function Get-Sha256Hex {
    param([Parameter(Mandatory = $true)][string]$Path, [string]$Algorithm = 'SHA256')
    # .NET instead of Get-FileHash: in Windows PowerShell 5.1 that is a script cmdlet that returns nothing under -WhatIf.
    $alg = [System.Security.Cryptography.HashAlgorithm]::Create($Algorithm)
    if (-not $alg) { throw "Unknown hash algorithm: $Algorithm" }
    $fs = [System.IO.File]::OpenRead($Path)
    try { return [BitConverter]::ToString($alg.ComputeHash($fs)).Replace('-', '') }
    finally { $fs.Dispose(); $alg.Dispose() }
}

function Expand-SoftPaqCab {
    <# Carves the embedded cabinet out of the SoftPaq and unpacks it with expand.exe (handles LZX). #>
    param([Parameter(Mandatory = $true)][string]$SoftPaqPath, [Parameter(Mandatory = $true)][string]$Destination)
    $bytes = [IO.File]::ReadAllBytes($SoftPaqPath)
    $cab = Find-EmbeddedCab -Bytes $bytes
    if (-not $cab) { throw "No embedded cabinet found in $SoftPaqPath (not an HP SoftPaq of the expected kind)." }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('hpfw-' + [Guid]::NewGuid().ToString('N') + '.cab')
    try {
        $slice = New-Object byte[] $cab.Length
        [Array]::Copy($bytes, $cab.Offset, $slice, 0, $cab.Length)
        [IO.File]::WriteAllBytes($tmp, $slice)
        [void](New-Item -ItemType Directory -Path $Destination -Force)
        $out = & expand.exe -F:* $tmp $Destination 2>&1
        if ($LASTEXITCODE -ne 0) { throw "expand.exe failed ($LASTEXITCODE): $($out -join ' ')" }
    }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Write-Utf8File {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Text)
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

#endregion

#region ---- main ------------------------------------------------------------------------

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}
catch { Write-Verbose "Could not enable TLS 1.2 explicitly: $($_.Exception.Message)" }

try {
    $platform = $PlatformId.ToUpperInvariant()
    $spLower = $BiosSoftPaq.ToLowerInvariant()
    $spUpper = $BiosSoftPaq.ToUpperInvariant()
    $folder = Get-SoftPaqFolderName -SoftPaq $BiosSoftPaq
    $baseUrl = "$script:HpFtp/softpaq/$folder"

    Write-Host "Get-HpFirmwarePayload $script:ToolVersion  platform=$platform  softpaq=$spUpper$(if ($WhatIfPreference) { '  (WhatIf: nothing will be written)' })"
    if ($MirrorDir) { Write-Host "Source: local mirror $MirrorDir" } else { Write-Host "Source: $baseUrl" }

    # 1. CVA: what is this package and is it for this machine?
    $cvaText = Get-HpText -Name "$spLower.cva" -Url "$baseUrl/$spLower.cva"
    $cva = ConvertFrom-Cva -Text $cvaText
    Assert-CvaMatches -Cva $cva -SoftPaq $BiosSoftPaq -PlatformId $platform
    $pin = if ($ExpectedSha256) { $ExpectedSha256.ToUpperInvariant() } elseif ($script:KnownSoftPaqSha256.ContainsKey($spUpper)) { $script:KnownSoftPaqSha256[$spUpper] } else { $null }
    if ($pin -and $pin -ne $cva.Sha256) { throw "CVA SHA256 $($cva.Sha256) differs from the pinned value $pin. Refusing." }
    if (-not $pin) { Write-Warning "No pinned SHA256 for ${spUpper}: trusting the checksum in HP's CVA only." }
    Write-Host "Package : $($cva.Title)  version $($cva.Version)"
    Write-Host "Command : $($cva.SilentInstall)   (HP's silent install; reboot required: $($cva.MustReboot))"

    # 2. HP's BIOS list: independent checksum of the BIOS image itself.
    $xmlName = "$platform.xml"
    $expectedBin = $null
    try {
        $expectedBin = Get-ExpectedBinHash -XmlText (Get-HpText -Name $xmlName -Url "$script:HpFtp/pcbios/$platform/$xmlName") -Version $cva.Version
    }
    catch { Write-Warning "Could not read HP's BIOS list ($xmlName): $($_.Exception.Message)" }
    if ($expectedBin) { Write-Host "BIOS list: $($expectedBin.Bin) $($expectedBin.Algorithm) $($expectedBin.Hash.Substring(0, [math]::Min(16, $expectedBin.Hash.Length)))..." }
    else { Write-Warning "HP's BIOS list has no checksum for version $($cva.Version): the image inside the SoftPaq is checked against the CVA only." }

    $spDir = Join-Path $OutputDir 'softpaq'
    $spFile = Join-Path $spDir "$spLower.exe"
    $extractDir = Join-Path (Join-Path $OutputDir 'bios') $spLower

    if (-not $PSCmdlet.ShouldProcess($OutputDir, "Download $spUpper, verify, unpack the flash tool, write manifest.json")) {
        Write-Host 'WhatIf: metadata verified (CVA matches platform, pin ok). Nothing was downloaded or written.'
        return
    }

    [void](New-Item -ItemType Directory -Path $spDir, (Split-Path -Parent $extractDir) -Force)

    # 3. SoftPaq download + checksum
    $have = (Test-Path -LiteralPath $spFile -PathType Leaf) -and (-not $Force) -and ((Get-Sha256Hex -Path $spFile) -eq $cva.Sha256)
    if ($have) { Write-Host "SoftPaq already present and verified: $spFile" }
    else {
        Write-Host "Downloading $spLower.exe ..."
        Save-HpFile -Name "$spLower.exe" -Url "$baseUrl/$spLower.exe" -Path $spFile
        $got = Get-Sha256Hex -Path $spFile
        if ($got -ne $cva.Sha256) {
            Remove-Item -LiteralPath $spFile -Force
            throw "SHA256 mismatch for $spLower.exe: got $got, expected $($cva.Sha256). File deleted."
        }
    }
    Write-Host "SHA256 ok : $($cva.Sha256)"
    Write-Utf8File -Path (Join-Path $OutputDir "$spLower.cva") -Text $cvaText

    # 4. unpack and verify the BIOS image
    if (Test-Path -LiteralPath $extractDir) { Remove-Item -LiteralPath $extractDir -Recurse -Force }
    Expand-SoftPaqCab -SoftPaqPath $spFile -Destination $extractDir
    $tool = Get-ChildItem -LiteralPath $extractDir -Filter 'HpFirmwareUpdRec.exe' -File -ErrorAction SilentlyContinue
    $tool64 = Get-ChildItem -LiteralPath $extractDir -Filter 'HpFirmwareUpdRec64.exe' -File -ErrorAction SilentlyContinue
    $bins = @(Get-ChildItem -LiteralPath $extractDir -Filter '*.bin' -File -ErrorAction SilentlyContinue)
    if (-not $tool -or -not $tool64) { throw "Unpacked package lacks HpFirmwareUpdRec.exe / HpFirmwareUpdRec64.exe in $extractDir." }
    if ($bins.Count -ne 1) { throw "Expected exactly one BIOS image (*.bin) in the package, found $($bins.Count)." }
    if ($expectedBin) {
        $binHash = Get-Sha256Hex -Path $bins[0].FullName -Algorithm $expectedBin.Algorithm
        if ($binHash -ne $expectedBin.Hash) { throw "BIOS image $($bins[0].Name) does not match HP's published $($expectedBin.Algorithm) ($binHash vs $($expectedBin.Hash))." }
        Write-Host "BIOS image $($bins[0].Name) matches HP's published $($expectedBin.Algorithm)."
    }

    # 5. manifest
    $files = foreach ($f in (Get-ChildItem -LiteralPath $extractDir -File | Sort-Object Name)) {
        [ordered]@{ name = $f.Name; size = $f.Length; sha256 = (Get-Sha256Hex -Path $f.FullName) }
    }
    $codes = [ordered]@{}
    foreach ($k in $cva.ReturnCodes.Keys) { $codes[$k] = [ordered]@{ state = $cva.ReturnCodes[$k].State; text = $cva.ReturnCodes[$k].Text } }
    $manifest = [ordered]@{
        schema      = 1
        tool        = "Get-HpFirmwarePayload $script:ToolVersion"
        createdUtc  = [DateTime]::UtcNow.ToString('s') + 'Z'
        platformId  = $platform
        bios        = [ordered]@{
            softpaq       = $spUpper
            title         = $cva.Title
            version       = $cva.Version
            softpaqFile   = "softpaq/$spLower.exe"
            softpaqSha256 = $cva.Sha256
            flashDir      = "bios/$spLower"
            flashTool     = 'HpFirmwareUpdRec.exe'
            silentInstall = $cva.SilentInstall
            mustReboot    = $cva.MustReboot
            biosImage     = $bins[0].Name
            biosImageCheck = $(if ($expectedBin) { "$($expectedBin.Algorithm) matched HP pcbios list" } else { 'not cross-checked' })
            returnCodes   = $codes
            files         = @($files)
        }
    }
    Write-Utf8File -Path (Join-Path $OutputDir 'manifest.json') -Text ($manifest | ConvertTo-Json -Depth 8)

    Write-Host ''
    Write-Host "Done: $OutputDir"
    Write-Host "Next: .\New-FwFlashStick.ps1 ... -HpFirmwareDir '$OutputDir'   (nothing is flashed until you run fwupdate.ps1 -Mode Flash on the target)"
}
catch { throw }

#endregion
