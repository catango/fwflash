#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Control-flow tests with every environment-touching cmdlet mocked. Nothing here touches a disk.

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Initialize-FwFlashStub
    $script:Builder = New-PatchedBuilderCopy -Directory (Join-Path $TestDrive 'builder')
    $script:Iso = Join-Path $TestDrive 'fake.iso'; Set-Content $script:Iso 'x'
    $script:Msi = Join-Path $TestDrive 'tailscale.msi'; Set-Content $script:Msi 'x'
    $script:Pw  = ConvertTo-SecureString 'Sup3r<Secret>&"pw' -AsPlainText -Force
    $script:Key = ConvertTo-SecureString 'tskey-auth-SECRETKEY123' -AsPlainText -Force
    $script:SavedSysDrive = $env:SystemDrive
    $env:SystemDrive = 'C:'

    function script:New-FakeDisk([int]$Number = 3, [string]$BusType = 'USB', [double]$SizeGB = 64, [string]$UniqueId = 'USBSTOR\ABC') {
        [pscustomobject]@{ Number = $Number; BusType = $BusType; IsBoot = $false; IsSystem = $false
            Size = [uint64]($SizeGB * 1e9); SerialNumber = 'SN12345'; UniqueId = $UniqueId; FriendlyName = 'Fake USB' }
    }
}

AfterAll { $env:SystemDrive = $script:SavedSysDrive }

Describe 'builder control flow (mocked)' {
    BeforeEach {
        $disk = New-FakeDisk
        Mock Get-Disk { $disk }.GetNewClosure()
        Mock Get-Partition {
            param($DriveLetter, $DiskNumber)
            if ($DriveLetter -eq 'C') { [pscustomobject]@{ DiskNumber = 0; DriveLetter = 'C' } }
            elseif ($PSBoundParameters.ContainsKey('DiskNumber')) { [pscustomobject]@{ PartitionNumber = 1; Offset = 1MB; Size = 10GB; Type = 'Basic'; DriveLetter = '' } }
        }
        Mock Get-CimInstance { [pscustomobject]@{ Name = 'C:\pagefile.sys' } }
        # DriveLetter lets the (real, on Windows) Get-Volume bind the piped object by property name
        Mock Mount-DiskImage { [pscustomobject]@{ ImagePath = 'x'; DriveLetter = 'I' } }
        Mock Get-Volume { [pscustomobject]@{ DriveLetter = 'I' } }
        Mock Dismount-DiskImage { }
        Mock Get-WindowsImage {
            param($ImagePath, $Index)
            if ($PSBoundParameters.ContainsKey('Index')) { [pscustomobject]@{ ImageName = 'Windows 11 Pro'; ImageIndex = $Index; Languages = @('en-US') } }
            else { @([pscustomobject]@{ ImageIndex = 1; ImageName = 'Windows 11 Home' }, [pscustomobject]@{ ImageIndex = 2; ImageName = 'Windows 11 Pro' }) }
        }
        Mock Get-AuthenticodeSignature { [pscustomobject]@{ Status = 'Valid'; SignerCertificate = [pscustomobject]@{ Subject = 'CN=Tailscale Inc.' } } }
        Mock Test-Path { & (Get-Command Test-Path -CommandType Cmdlet) @PesterBoundParameters }
        Mock Test-Path { $true } -ParameterFilter { $LiteralPath -like 'I:\sources\install.wim' }
        Mock Read-Host { throw 'Read-Host must not be called here' }
        foreach ($c in 'Clear-Disk', 'Initialize-Disk', 'New-Partition', 'Format-Volume', 'Expand-WindowsImage', 'Set-Disk', 'Remove-PartitionAccessPath') {
            Mock $c { }
        }
        $script:common = @{ IsoPath = $script:Iso; AdminPassword = $script:Pw; TailscaleAuthKey = $script:Key; TailscaleMsiPath = $script:Msi }
    }

    It '-WhatIf runs all checks, prints actions and changes nothing' {
        $out = & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf 6>&1 | Out-String
        foreach ($c in 'Clear-Disk', 'Initialize-Disk', 'New-Partition', 'Format-Volume', 'Expand-WindowsImage') {
            Should -Invoke $c -Times 0 -Exactly
        }
        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Mount-DiskImage -Times 1 -Exactly       # read-only ISO mount for the edition check
        Should -Invoke Dismount-DiskImage -Times 1 -Exactly    # cleaned up in finally
        $out | Should -Match 'What if: Re-read disk by UniqueId'
        $out | Should -Match 'What if: Expand-WindowsImage'
        $out | Should -Match 'What if: Write \\Windows\\Panther\\unattend.xml'
        $out | Should -Match 'nothing was written'
        $out | Should -Match 'Image: Windows 11 Pro \(index 2\)'
    }
    It 'never prints the password or auth key' {
        $out = & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf 6>&1 4>&1 3>&1 5>&1 | Out-String
        $out | Should -Not -Match 'tskey-auth-SECRETKEY123'
        $out | Should -Not -Match ([regex]::Escape('Sup3r<Secret>&"pw'))
        $out | Should -Match '\*{8}'
    }
    It 'leaves no temp folder behind' {
        $before = @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Filter 'fwflash-*' -ErrorAction SilentlyContinue).Count
        & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf 6>&1 | Out-Null
        @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Filter 'fwflash-*' -ErrorAction SilentlyContinue).Count | Should -Be $before
    }
    It 'refuses a non-USB disk before anything else' {
        $nvme = New-FakeDisk -BusType 'NVMe'
        Mock Get-Disk { $nvme }.GetNewClosure()
        { & $script:Builder @script:common -TargetDiskNumber 3 -Confirm:$false } | Should -Throw '*not ''USB''*'
        Should -Invoke Clear-Disk -Times 0 -Exactly
        Should -Invoke Mount-DiskImage -Times 0 -Exactly
    }
    It 'refuses the disk that holds the system drive' {
        Mock Get-Partition { [pscustomobject]@{ DiskNumber = 3; DriveLetter = 'C' } } -ParameterFilter { $DriveLetter -eq 'C' }
        { & $script:Builder @script:common -TargetDiskNumber 3 -Confirm:$false } | Should -Throw '*hosts the running OS*'
        Should -Invoke Clear-Disk -Times 0 -Exactly
    }
    It 'refuses a too large disk but accepts it with -Force (WhatIf)' {
        $big = New-FakeDisk -SizeGB 2000
        Mock Get-Disk { $big }.GetNewClosure()
        { & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf } | Should -Throw '*outside*'
        { & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf -Force 6>&1 | Out-Null } | Should -Not -Throw
    }
    It 'stops on a wrong serial confirmation' {
        Mock Read-Host { 'WRONG' }
        { & $script:Builder @script:common -TargetDiskNumber 3 } | Should -Throw '*did not match*'
        Should -Invoke Clear-Disk -Times 0 -Exactly
    }
    It 'aborts before Clear-Disk when the UniqueId now points to a different disk' {
        $orig = New-FakeDisk
        $swapped = New-FakeDisk -UniqueId 'USBSTOR\SWAPPED' -SizeGB 128
        Mock Get-Disk { param($Number, $UniqueId)
            if ($PSBoundParameters.ContainsKey('UniqueId')) { $swapped } else { $orig } }.GetNewClosure()
        { & $script:Builder @script:common -TargetDiskNumber 3 -Confirm:$false 6>&1 | Out-Null } | Should -Throw '*Disk changed since confirmation*'
        Should -Invoke Clear-Disk -Times 0 -Exactly
    }
    It 'rejects an unknown edition and lists the available ones' {
        { & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf -Edition 'Windows 11 Enterprise' } | Should -Throw '*Windows 11 Home*'
    }
    It 'requires an MSI when a Tailscale key is given' {
        $c = @{ IsoPath = $script:Iso; AdminPassword = $script:Pw; TailscaleAuthKey = $script:Key }
        { & $script:Builder @c -TargetDiskNumber 3 -WhatIf } | Should -Throw '*-TailscaleMsiPath*'
    }
    It 'rejects an MSI that is not signed by Tailscale' {
        Mock Get-AuthenticodeSignature { [pscustomobject]@{ Status = 'NotSigned'; SignerCertificate = $null } }
        { & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf } | Should -Throw '*not validly signed*'
    }
    It 'rejects an HpFirmwareDir that does not exist' {
        { & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf -HpFirmwareDir (Join-Path $TestDrive 'nope') } | Should -Throw '*HpFirmwareDir not found*'
    }
    It 'rejects an HpFirmwareDir without manifest.json' {
        $dir = Join-Path $TestDrive 'hp-empty'; New-Item -ItemType Directory -Path $dir | Out-Null
        { & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf -HpFirmwareDir $dir } | Should -Throw '*no manifest.json*'
    }
    It 'plans the HP firmware copy under -WhatIf and writes nothing' {
        $dir = Join-Path $TestDrive 'hp-ok'; New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content (Join-Path $dir 'manifest.json') '{}'
        $out = & $script:Builder @script:common -TargetDiskNumber 3 -WhatIf -HpFirmwareDir $dir 6>&1 | Out-String
        $out | Should -Match 'What if: Copy HP firmware payload'
        $out | Should -Match 'fwupdate\.ps1'
        Should -Invoke Clear-Disk -Times 0 -Exactly
    }
    Context 'ISO from the image host (-IsoUrl)' {
        BeforeEach {
            # stand-in for Get-FwFlashIso.ps1: records how it was called and returns the fake ISO
            $script:FetchLog = Join-Path $TestDrive 'fetch-args.txt'
            Remove-Item $script:FetchLog -ErrorAction SilentlyContinue
            $stub = @"
[CmdletBinding(SupportsShouldProcess = `$true)]
param([string]`$Url, [string]`$Sha256, [securestring]`$Token, [string]`$OutputDir)
"url=`$Url|sha=`$Sha256|token=`$(if (`$Token) { 'yes' } else { 'no' })|out=`$OutputDir|whatif=`$WhatIfPreference" | Set-Content -LiteralPath '$($script:FetchLog)'
'$($script:Iso)'
"@
            Set-Content -LiteralPath (Join-Path (Split-Path $script:Builder) 'Get-FwFlashIso.ps1') -Value $stub
            $script:isoUrlArgs = @{ AdminPassword = $script:Pw; TailscaleAuthKey = $script:Key; TailscaleMsiPath = $script:Msi }
        }
        It 'downloads first, then builds from the downloaded file (the fetch is never -WhatIf)' {
            $tok = ConvertTo-SecureString 'tok-0123456789abcdef0123456789' -AsPlainText -Force
            $out = & $script:Builder @script:isoUrlArgs -IsoUrl 'https://img.example.com/windows.iso' -IsoToken $tok -IsoSha256 ('ab' * 32) -IsoCacheDir 'X:\cache' -TargetDiskNumber 3 -WhatIf 6>&1 | Out-String
            $out | Should -Match 'Fetching the ISO from the image host'
            $out | Should -Match 'Image: Windows 11 Pro \(index 2\)'
            $line = Get-Content -LiteralPath $script:FetchLog -Raw
            $line | Should -Match 'url=https://img\.example\.com/windows\.iso'
            $line | Should -Match "sha=$('ab' * 32)"
            $line | Should -Match 'token=yes'
            $line | Should -Match 'out=X:\\cache'
            $line | Should -Match 'whatif=False'
            Should -Invoke Clear-Disk -Times 0 -Exactly
        }
        It 'refuses -IsoPath together with -IsoUrl' {
            { & $script:Builder @script:isoUrlArgs -IsoPath $script:Iso -IsoUrl 'https://img.example.com/windows.iso' -TargetDiskNumber 3 -WhatIf } | Should -Throw '*not both*'
        }
        It 'needs one of -IsoPath / -IsoUrl' {
            { & $script:Builder @script:isoUrlArgs -TargetDiskNumber 3 -WhatIf } | Should -Throw '*Give -IsoPath*'
        }
        It 'refuses -IsoSha256 / -IsoCacheDir without -IsoUrl' {
            { & $script:Builder @script:isoUrlArgs -IsoPath $script:Iso -IsoSha256 ('ab' * 32) -TargetDiskNumber 3 -WhatIf } | Should -Throw '*only apply together with -IsoUrl*'
            { & $script:Builder @script:isoUrlArgs -IsoPath $script:Iso -IsoCacheDir 'X:\c' -TargetDiskNumber 3 -WhatIf } | Should -Throw '*only apply together with -IsoUrl*'
        }
    }
    It 'rejects a short admin password' {
        $c = @{ IsoPath = $script:Iso; AdminPassword = (ConvertTo-SecureString 'short' -AsPlainText -Force) }
        { & $script:Builder @c -TargetDiskNumber 3 -WhatIf } | Should -Throw '*at least 8*'
    }
    It 'refuses an existing VHDX path' {
        $existing = Join-Path $TestDrive 'exists.vhdx'; Set-Content $existing 'x'
        { & $script:Builder -IsoPath $script:Iso -AdminPassword $script:Pw -VhdxPath $existing -WhatIf } | Should -Throw '*already exists*'
    }
    It 'PostProcess refuses the running system drive' {
        { & $script:Builder -IsoPath $script:Iso -AdminPassword $script:Pw -PostProcessOnly -WindowsDriveLetter C -WhatIf } | Should -Throw '*running system drive*'
    }
}
