#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    . ([scriptblock]::Create((Get-FwFlashLibrarySource)))
    function script:New-FakeDisk {
        param([int]$Number = 3, [string]$BusType = 'USB', [bool]$IsBoot = $false, [bool]$IsSystem = $false,
              [double]$SizeGB = 64, [string]$Serial = ' SN12345 ', [string]$UniqueId = 'USBSTOR\ABC')
        [pscustomobject]@{ Number = $Number; BusType = $BusType; IsBoot = $IsBoot; IsSystem = $IsSystem
            Size = [uint64]($SizeGB * 1e9); SerialNumber = $Serial; UniqueId = $UniqueId; FriendlyName = 'Fake USB' }
    }
}

Describe 'Assert-SafeTargetDisk' {
    It 'accepts a 64 GB USB data disk' {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk) } | Should -Not -Throw
    }
    It 'refuses a non-USB disk (<_>)' -ForEach 'NVMe', 'SATA', 'SAS', 'SCSI', 'RAID', 'File Backed Virtual', 'Unknown' {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -BusType $_) } | Should -Throw '*not ''USB''*'
    }
    It 'refuses the boot disk even if USB' {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -IsBoot $true) } | Should -Throw '*IsBoot*'
    }
    It 'refuses the system disk even if USB' {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -IsSystem $true) } | Should -Throw '*IsSystem*'
    }
    It 'refuses a disk that hosts the OS, page file or ISO' {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -Number 3) -HostDiskNumber 0, 3 } | Should -Throw '*hosts*'
    }
    It 'accepts when only other disks host the OS' {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -Number 3) -HostDiskNumber 0 } | Should -Not -Throw
    }
    It 'refuses a too large disk (<_> GB)' -ForEach 600, 1000, 2000 {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -SizeGB $_) } | Should -Throw '*outside*'
    }
    It 'refuses a too small disk (<_> GB)' -ForEach 4, 8, 15 {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -SizeGB $_) } | Should -Throw '*outside*'
    }
    It 'accepts the size bounds 16 and 512 GB' -ForEach 16, 512 {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -SizeGB $_) } | Should -Not -Throw
    }
    It '-Force relaxes the size window' {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -SizeGB 1000) -Force } | Should -Not -Throw
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -SizeGB 12) -Force }   | Should -Not -Throw
    }
    It '-Force still enforces an absolute minimum' {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -SizeGB 4) -Force } | Should -Throw '*absolute minimum*'
    }
    It '-Force never relaxes the system-disk checks' {
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -BusType 'NVMe')  -Force } | Should -Throw
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -IsBoot $true)    -Force } | Should -Throw
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -IsSystem $true)  -Force } | Should -Throw
        { Assert-SafeTargetDisk -Disk (New-FakeDisk -Number 0) -HostDiskNumber 0 -Force } | Should -Throw
    }
    It 'reports every violated rule at once' {
        $err = { Assert-SafeTargetDisk -Disk (New-FakeDisk -BusType 'NVMe' -IsBoot $true -IsSystem $true -SizeGB 2000) } |
            Should -Throw -PassThru
        $err.Exception.Message | Should -Match 'BusType'
        $err.Exception.Message | Should -Match 'IsBoot'
        $err.Exception.Message | Should -Match 'IsSystem'
        $err.Exception.Message | Should -Match 'outside'
    }
}

Describe 'Get-DiskSnapshot / Assert-DiskUnchanged' {
    BeforeAll {
        $script:Parts = @(
            [pscustomobject]@{ PartitionNumber = 1; Offset = 1048576; Size = 300MB; Type = 'System' }
            [pscustomobject]@{ PartitionNumber = 2; Offset = 400MB; Size = 10GB; Type = 'Basic' })
    }
    It 'trims the serial number' {
        (Get-DiskSnapshot -Disk (New-FakeDisk) -Partition $script:Parts).SerialNumber | Should -Be 'SN12345'
    }
    It 'passes for an identical re-read' {
        $a = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition $script:Parts
        $b = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition $script:Parts
        { Assert-DiskUnchanged -Expected $a -Current $b } | Should -Not -Throw
    }
    It 'aborts when the UniqueId changed' {
        $a = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition $script:Parts
        $b = Get-DiskSnapshot -Disk (New-FakeDisk -UniqueId 'USBSTOR\OTHER') -Partition $script:Parts
        { Assert-DiskUnchanged -Expected $a -Current $b } | Should -Throw '*UniqueId*'
    }
    It 'aborts when the disk number now belongs to a different disk (serial changed)' {
        $a = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition $script:Parts
        $b = Get-DiskSnapshot -Disk (New-FakeDisk -Serial 'OTHER') -Partition $script:Parts
        { Assert-DiskUnchanged -Expected $a -Current $b } | Should -Throw '*SerialNumber*'
    }
    It 'aborts when the size changed' {
        $a = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition $script:Parts
        $b = Get-DiskSnapshot -Disk (New-FakeDisk -SizeGB 128) -Partition $script:Parts
        { Assert-DiskUnchanged -Expected $a -Current $b } | Should -Throw '*Size*'
    }
    It 'aborts when a partition appeared or disappeared' {
        $a = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition $script:Parts
        $b = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition $script:Parts[0]
        { Assert-DiskUnchanged -Expected $a -Current $b } | Should -Throw '*partition table*'
    }
    It 'handles a disk without partitions' {
        $a = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition @()
        $b = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition $null
        { Assert-DiskUnchanged -Expected $a -Current $b } | Should -Not -Throw
    }
}

Describe 'Confirm-TargetSerial' {
    BeforeAll { $script:Snap = Get-DiskSnapshot -Disk (New-FakeDisk) -Partition @() }
    It 'accepts the serial (case-insensitive, trimmed)' {
        Mock Read-Host { ' sn12345 ' }
        { Confirm-TargetSerial -Snapshot $script:Snap } | Should -Not -Throw
    }
    It 'rejects a wrong answer' {
        Mock Read-Host { 'nope' }
        { Confirm-TargetSerial -Snapshot $script:Snap } | Should -Throw '*did not match*'
    }
    It 'rejects an empty answer' {
        Mock Read-Host { '' }
        { Confirm-TargetSerial -Snapshot $script:Snap } | Should -Throw
    }
    It 'falls back to the UniqueId when the disk reports no serial' {
        $snap = Get-DiskSnapshot -Disk (New-FakeDisk -Serial '') -Partition @()
        Mock Read-Host { 'USBSTOR\ABC' }
        { Confirm-TargetSerial -Snapshot $snap } | Should -Not -Throw
    }
}

Describe 'Resolve-WimEdition' {
    BeforeAll {
        $script:Images = @(
            [pscustomobject]@{ ImageIndex = 1; ImageName = 'Windows 11 Home' }
            [pscustomobject]@{ ImageIndex = 5; ImageName = 'Windows 11 Pro' }
            [pscustomobject]@{ ImageIndex = 6; ImageName = 'Windows 11 Pro N' }
            [pscustomobject]@{ ImageIndex = 7; ImageName = 'Windows 11 Pro for Workstations' })
    }
    It 'matches exactly, not by prefix' {
        Resolve-WimEdition -Image $script:Images -Edition 'Windows 11 Pro' | Should -Be 5
    }
    It 'is case-insensitive and trims' {
        Resolve-WimEdition -Image $script:Images -Edition '  windows 11 pro n ' | Should -Be 6
    }
    It 'lists available editions on mismatch' {
        $e = { Resolve-WimEdition -Image $script:Images -Edition 'Windows 11 Enterprise' } | Should -Throw -PassThru
        $e.Exception.Message | Should -Match 'Windows 11 Home'
        $e.Exception.Message | Should -Match '\[7\] Windows 11 Pro for Workstations'
    }
    It 'fails on an empty image list' {
        { Resolve-WimEdition -Image @() -Edition 'x' } | Should -Throw
    }
}

Describe 'Hide-Secret' {
    It 'masks every occurrence' {
        Hide-Secret -Text 'key=abc and abc' -Secret 'abc' | Should -Be 'key=******** and ********'
    }
    It 'ignores empty secrets' {
        Hide-Secret -Text 'abc' -Secret '', $null | Should -Be 'abc'
    }
}

Describe 'New-StickLayout' {
    BeforeAll {
        Initialize-FwFlashStub
        # The real Format-Volume has dynamic parameters and types -Partition as CimInstance, which a mocked
        # partition object cannot satisfy. A plain function with the same name takes precedence over the
        # cmdlet and can be mocked freely; it is removed again in AfterAll.
        Set-Item -Path function:global:Format-Volume -Value ([scriptblock]::Create(
            '[CmdletBinding(SupportsShouldProcess)] param($Partition, $FileSystem, $NewFileSystemLabel)'))
    }
    AfterAll { Remove-Item -Path function:global:Format-Volume -ErrorAction SilentlyContinue }
    BeforeEach {
        Mock Initialize-Disk { }
        # what Initialize-Disk really does on GPT: it adds a 16 MB MSR first
        Mock Get-Partition { [pscustomobject]@{ PartitionNumber = 1; Type = 'Reserved'; Size = 16MB } }
        Mock Remove-Partition { }
        Mock New-Partition { [pscustomobject]@{ PartitionNumber = 9; DriveLetter = 'Z' } }
        Mock Format-Volume { }
    }
    It 'removes the automatically created MSR before creating ESP, MSR and Windows partitions' {
        $r = New-StickLayout -DiskNumber 3
        Should -Invoke Initialize-Disk -Times 1 -Exactly
        Should -Invoke Remove-Partition -Times 1 -Exactly -ParameterFilter { $PartitionNumber -eq 1 -and $DiskNumber -eq 3 }
        Should -Invoke New-Partition -Times 3 -Exactly
        Should -Invoke New-Partition -Times 1 -Exactly -ParameterFilter { $Size -eq 300MB -and $GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' }
        Should -Invoke New-Partition -Times 1 -Exactly -ParameterFilter { $Size -eq 128MB -and $GptType -eq '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' }
        Should -Invoke New-Partition -Times 1 -Exactly -ParameterFilter { $UseMaximumSize }
        $r.Esp | Should -Not -Be $r.Windows
    }
    It 'formats the ESP as FAT32 without a label and Windows as NTFS' {
        New-StickLayout -DiskNumber 3 | Out-Null
        Should -Invoke Format-Volume -Times 1 -Exactly -ParameterFilter { $FileSystem -eq 'FAT32' -and -not $NewFileSystemLabel }
        Should -Invoke Format-Volume -Times 1 -Exactly -ParameterFilter { $FileSystem -eq 'NTFS' }
    }
}
