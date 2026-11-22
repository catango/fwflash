#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Tests for Get-HpFirmwarePayload.ps1. No network: package files come from -MirrorDir fixtures.

BeforeDiscovery {
    $script:OnWindows = ($PSVersionTable.PSVersion.Major -le 5) -or [bool](Get-Variable -Name IsWindows -ValueOnly -ErrorAction SilentlyContinue)
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:Fetcher = Join-Path (Split-Path -Parent $PSScriptRoot) 'Get-HpFirmwarePayload.ps1'
    . ([scriptblock]::Create((Get-FwFlashLibrarySource -Path $script:Fetcher)))

    function script:New-CabHeader([uint32]$Size, [byte]$Minor = 3, [byte]$Major = 1, [uint16]$Folders = 1) {
        $b = New-Object byte[] 36
        [Text.Encoding]::ASCII.GetBytes('MSCF').CopyTo($b, 0)
        [BitConverter]::GetBytes($Size).CopyTo($b, 8)
        [BitConverter]::GetBytes([uint32]44).CopyTo($b, 16)
        $b[24] = $Minor; $b[25] = $Major
        [BitConverter]::GetBytes($Folders).CopyTo($b, 26)
        return , $b
    }

    function script:New-CvaText {
        param([string]$SoftPaq = 'SP156656', [string]$Sha = ('AB' * 32), [string]$SysId = '0x83EF', [string]$Category = 'BIOS', [string]$Version = '02.30.00')
        @"
[CVA File Information]
CVASyntaxVersion=2.1A6

[Software Title]
US=HP Firmware Pack (Q22)

[General]
Version=$Version
Category=$Category
SystemMustBeRebooted=1

[Softpaq]
SoftpaqNumber=$SoftPaq
SoftPaqSHA256=$Sha

[System Information]
SysId01=$SysId
SysName01=HP PRODESK 600 G4 DM
SysId02=0x8A39
SysName02=HP MP9 G4 RETAIL SYSTEM

[Install Execution]
Install=
SilentInstall="HpFirmwareUpdRec.exe" -s -b -r

[ReturnCode]
3010:SUCCESS:REBOOT=A restart is required to complete the install.
282:CANCEL:NOREBOOT=Flash failed due to update is the same version as the current BIOS.
290:CANCEL:NOREBOOT=Bitlocker is enabled and utility is running in silent mode.
"@
    }
}

Describe 'Get-SoftPaqFolderName' {
    It '<Sp> lives in <Folder>' -ForEach @(
        @{ Sp = 'sp156656'; Folder = 'sp156501-157000' }
        @{ Sp = 'SP156501'; Folder = 'sp156501-157000' }
        @{ Sp = 'sp156500'; Folder = 'sp156001-156500' }
        @{ Sp = 'sp143621'; Folder = 'sp143501-144000' }
        @{ Sp = 'sp99999';  Folder = 'sp99501-100000' }
    ) {
        Get-SoftPaqFolderName -SoftPaq $Sp | Should -Be $Folder
    }
    It 'rejects anything that is not a SoftPaq number' {
        { Get-SoftPaqFolderName -SoftPaq '156656' } | Should -Throw '*Not a SoftPaq*'
    }
}

Describe 'ConvertFrom-Cva and Assert-CvaMatches' {
    BeforeAll { $script:Sha = ('AB' * 32) }
    It 'parses the fields the fetcher needs' {
        $c = ConvertFrom-Cva -Text (New-CvaText -Sha $script:Sha)
        $c.SoftPaq | Should -Be 'SP156656'
        $c.Version | Should -Be '02.30.00'
        $c.Category | Should -Be 'BIOS'
        $c.Sha256 | Should -Be $script:Sha
        $c.SysIds | Should -Be @('83EF', '8A39')
        $c.MustReboot | Should -BeTrue
        $c.SilentInstall | Should -Be '"HpFirmwareUpdRec.exe" -s -b -r'
        $c.ReturnCodes['3010'].State | Should -Be 'SUCCESS'
        $c.ReturnCodes['290'].Text | Should -Match 'Bitlocker'
    }
    It 'accepts a matching package' {
        { Assert-CvaMatches -Cva (ConvertFrom-Cva (New-CvaText -Sha $script:Sha)) -SoftPaq 'sp156656' -PlatformId '83ef' } | Should -Not -Throw
    }
    It 'refuses a package for another platform' {
        { Assert-CvaMatches -Cva (ConvertFrom-Cva (New-CvaText -Sha $script:Sha -SysId '0x8000')) -SoftPaq 'sp156656' -PlatformId '83EF' } | Should -Throw '*wrong-platform*'
    }
    It 'refuses a CVA for a different SoftPaq number' {
        { Assert-CvaMatches -Cva (ConvertFrom-Cva (New-CvaText -SoftPaq 'SP111111' -Sha $script:Sha)) -SoftPaq 'sp156656' -PlatformId '83EF' } | Should -Throw '*describes SP111111*'
    }
    It 'refuses a package that is not a BIOS' {
        { Assert-CvaMatches -Cva (ConvertFrom-Cva (New-CvaText -Sha $script:Sha -Category 'Driver')) -SoftPaq 'sp156656' -PlatformId '83EF' } | Should -Throw '*expected ''BIOS''*'
    }
    It 'refuses a CVA without a usable SHA256' {
        { Assert-CvaMatches -Cva (ConvertFrom-Cva (New-CvaText -Sha 'nothex')) -SoftPaq 'sp156656' -PlatformId '83EF' } | Should -Throw '*SHA256*'
    }
}

Describe 'Find-EmbeddedCab' {
    It 'finds a valid cabinet and ignores look-alike text before it' {
        $decoy = [Text.Encoding]::ASCII.GetBytes('xxMSCFxx?CExtractSoftpaq MSCF')           # no valid header
        $cab = New-CabHeader -Size 100
        $bytes = [byte[]](@(0x4D, 0x5A) + $decoy + (New-Object byte[] 50) + $cab + (New-Object byte[] 64))
        $r = Find-EmbeddedCab -Bytes $bytes
        $r.Offset | Should -Be (2 + $decoy.Length + 50)
        $r.Length | Should -Be 100
    }
    It 'rejects a header with the wrong version' {
        $bytes = [byte[]]((New-CabHeader -Size 60 -Minor 2) + (New-Object byte[] 60))
        Find-EmbeddedCab -Bytes $bytes | Should -BeNullOrEmpty
    }
    It 'rejects a cabinet that claims to be larger than the file' {
        $bytes = [byte[]]((New-CabHeader -Size 5000) + (New-Object byte[] 60))
        Find-EmbeddedCab -Bytes $bytes | Should -BeNullOrEmpty
    }
    It 'returns nothing for a file without a cabinet' {
        Find-EmbeddedCab -Bytes (New-Object byte[] 500) | Should -BeNullOrEmpty
    }
}

Describe 'Get-ExpectedBinHash' {
    BeforeAll {
        $script:Xml = '<?xml version="1.0"?><BIOS><SysId>83EF</SysId>' +
            '<Rel Ver="02.35.00" Bin="Q22_023500.bin" Md5="aa" Sha256="bb" Sha384="cc" />' +
            '<Rel Ver="02.30.00" Bin="Q22_023000.bin" Md5="dd" Sha384="ee" />' +
            '<Rel Ver="02.01.00" Bin="Q22_020100.bin" Md5="ff" /></BIOS>'
    }
    It 'prefers SHA384 over SHA256 and MD5' {
        $h = Get-ExpectedBinHash -XmlText $script:Xml -Version '02.35.00'
        $h.Algorithm | Should -Be 'SHA384'; $h.Hash | Should -Be 'CC'; $h.Bin | Should -Be 'Q22_023500.bin'
    }
    It 'falls back to the strongest checksum that exists' {
        (Get-ExpectedBinHash -XmlText $script:Xml -Version '02.30.00').Algorithm | Should -Be 'SHA384'
        (Get-ExpectedBinHash -XmlText $script:Xml -Version '02.01.00').Algorithm | Should -Be 'MD5'
    }
    It 'returns nothing for an unknown version' {
        Get-ExpectedBinHash -XmlText $script:Xml -Version '09.99.99' | Should -BeNullOrEmpty
    }
}

Describe 'Get-HpFirmwarePayload.ps1 flow (local mirror, no network)' {
    BeforeEach {
        $script:Mirror = Join-Path $TestDrive ('mirror' + [Guid]::NewGuid().ToString('N'))
        $script:Out = Join-Path $TestDrive ('out' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:Mirror | Out-Null
        $exe = Join-Path $script:Mirror 'sp156656.exe'
        [IO.File]::WriteAllBytes($exe, [byte[]](1..200))
        $script:RealSha = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
        [IO.File]::WriteAllText((Join-Path $script:Mirror '83EF.xml'), '<BIOS><Rel Ver="02.30.00" Bin="Q22_023000.bin" Md5="dd" Sha384="ee" /></BIOS>')
    }
    It '-WhatIf verifies the metadata and writes nothing' {
        [IO.File]::WriteAllText((Join-Path $script:Mirror 'sp156656.cva'), (New-CvaText -Sha $script:RealSha))
        $out = & $script:Fetcher -OutputDir $script:Out -MirrorDir $script:Mirror -ExpectedSha256 $script:RealSha -WhatIf 6>&1 *>&1 | Out-String
        $out | Should -Match 'metadata verified'
        Test-Path $script:Out | Should -BeFalse
    }
    It 'refuses a CVA whose SHA256 differs from the pinned value' {
        [IO.File]::WriteAllText((Join-Path $script:Mirror 'sp156656.cva'), (New-CvaText -Sha $script:RealSha))
        { & $script:Fetcher -OutputDir $script:Out -MirrorDir $script:Mirror -ExpectedSha256 ('CD' * 32) -WhatIf } | Should -Throw '*pinned*'
    }
    It 'refuses a package whose CVA does not list the platform' {
        [IO.File]::WriteAllText((Join-Path $script:Mirror 'sp156656.cva'), (New-CvaText -Sha $script:RealSha -SysId '0x8000'))
        { & $script:Fetcher -OutputDir $script:Out -MirrorDir $script:Mirror -ExpectedSha256 $script:RealSha -WhatIf } | Should -Throw '*wrong-platform*'
    }
    It 'deletes a SoftPaq whose hash does not match the CVA and writes no manifest' {
        $wrong = ('EF' * 32)
        [IO.File]::WriteAllText((Join-Path $script:Mirror 'sp156656.cva'), (New-CvaText -Sha $wrong))
        { & $script:Fetcher -OutputDir $script:Out -MirrorDir $script:Mirror -ExpectedSha256 $wrong } | Should -Throw '*SHA256 mismatch*'
        Test-Path (Join-Path $script:Out 'softpaq\sp156656.exe') | Should -BeFalse
        Test-Path (Join-Path $script:Out 'manifest.json') | Should -BeFalse
    }
    It 'rejects a malformed SoftPaq number and platform ID at binding' {
        { & $script:Fetcher -OutputDir $script:Out -BiosSoftPaq 'abc' } | Should -Throw
        { & $script:Fetcher -OutputDir $script:Out -PlatformId 'XYZ1' } | Should -Throw
    }
}

Describe 'Get-HpFirmwarePayload.ps1 end to end with a real cabinet (Windows only)' -Skip:(-not $script:OnWindows) {
    It 'carves the cabinet out of a SoftPaq-like exe, unpacks it and writes a manifest' {
        $work = Join-Path $TestDrive 'e2e'; New-Item -ItemType Directory -Path $work | Out-Null
        $src = Join-Path $work 'src'; New-Item -ItemType Directory -Path $src | Out-Null
        Set-Content -LiteralPath (Join-Path $src 'HpFirmwareUpdRec.exe') -Value 'tool32'
        Set-Content -LiteralPath (Join-Path $src 'HpFirmwareUpdRec64.exe') -Value 'tool64'
        $binPath = Join-Path $src 'Q22_023000.bin'
        [IO.File]::WriteAllBytes($binPath, [byte[]](1..255))
        $ddf = Join-Path $work 'pack.ddf'
        $cabOut = Join-Path $work 'out'
        Set-Content -LiteralPath $ddf -Encoding ASCII -Value @(
            '.OPTION EXPLICIT', '.Set CabinetNameTemplate=pack.cab', ".Set DiskDirectoryTemplate=$cabOut",
            '.Set Cabinet=on', '.Set Compress=on', '.Set CompressionType=LZX', '.Set CompressionMemory=15',
            "`"$src\HpFirmwareUpdRec.exe`"", "`"$src\HpFirmwareUpdRec64.exe`"", "`"$binPath`"")
        $null = & makecab.exe /F $ddf 2>&1
        $cabBytes = [IO.File]::ReadAllBytes((Join-Path $cabOut 'pack.cab'))
        $wrapper = [byte[]](@(0x4D, 0x5A) + [Text.Encoding]::ASCII.GetBytes('MSCF decoy') + (New-Object byte[] 40))
        $exe = Join-Path $work 'mirror\sp156656.exe'
        New-Item -ItemType Directory -Path (Split-Path $exe) | Out-Null
        [IO.File]::WriteAllBytes($exe, [byte[]]($wrapper + $cabBytes + (New-Object byte[] 30)))
        $sha = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
        $binSha = (Get-FileHash -LiteralPath $binPath -Algorithm SHA384).Hash
        [IO.File]::WriteAllText((Join-Path (Split-Path $exe) 'sp156656.cva'), (New-CvaText -Sha $sha))
        [IO.File]::WriteAllText((Join-Path (Split-Path $exe) '83EF.xml'), "<BIOS><Rel Ver=`"02.30.00`" Bin=`"Q22_023000.bin`" Sha384=`"$binSha`" /></BIOS>")

        $dest = Join-Path $work 'payload'
        & $script:Fetcher -OutputDir $dest -MirrorDir (Split-Path $exe) -ExpectedSha256 $sha *>&1 | Out-Null

        $m = Get-Content -LiteralPath (Join-Path $dest 'manifest.json') -Raw | ConvertFrom-Json
        $m.platformId | Should -Be '83EF'
        $m.bios.version | Should -Be '02.30.00'
        $m.bios.biosImage | Should -Be 'Q22_023000.bin'
        $m.bios.silentInstall | Should -Be '"HpFirmwareUpdRec.exe" -s -b -r'
        @($m.bios.files).Count | Should -Be 3
        (Get-FileHash -LiteralPath (Join-Path $dest 'bios\sp156656\Q22_023000.bin') -Algorithm SHA384).Hash | Should -Be $binSha

        # a BIOS image that differs from HP's published checksum must be refused
        [IO.File]::WriteAllText((Join-Path (Split-Path $exe) '83EF.xml'), '<BIOS><Rel Ver="02.30.00" Bin="Q22_023000.bin" Sha384="00" /></BIOS>')
        { & $script:Fetcher -OutputDir (Join-Path $work 'payload2') -MirrorDir (Split-Path $exe) -ExpectedSha256 $sha } | Should -Throw '*does not match HP*'
    }
}
