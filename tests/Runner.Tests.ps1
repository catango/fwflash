#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Tests for templates/fwupdate.ps1 (the HP firmware runner that lives on the stick).
# Pure helpers are tested directly. The main flow is exercised on a patched copy whose environment
# functions (CIM, partitions, Start-Process ...) are replaced by test doubles. Nothing is flashed.

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:Runner = Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'templates') 'fwupdate.ps1'
    . ([scriptblock]::Create((Get-FwFlashLibrarySource -Path $script:Runner)))

    # A payload folder exactly as Get-HpFirmwarePayload.ps1 would write it.
    function script:New-FakePayload {
        param([string]$Root, [string]$Platform = '83EF', [string]$Version = '02.30.00', [string]$Silent = '"HpFirmwareUpdRec.exe" -s -b -r')
        $flash = Join-Path $Root 'bios\sp156656'
        New-Item -ItemType Directory -Path $flash -Force | Out-Null
        $names = 'HpFirmwareUpdRec.exe', 'HpFirmwareUpdRec64.exe', 'Q22_023000.bin'
        $files = foreach ($n in $names) {
            $p = Join-Path $flash $n
            [IO.File]::WriteAllBytes($p, [Text.Encoding]::ASCII.GetBytes("payload $n"))
            [ordered]@{ name = $n; size = (Get-Item $p).Length; sha256 = (Get-FileHash $p -Algorithm SHA256).Hash }
        }
        $m = [ordered]@{
            schema = 1; platformId = $Platform
            bios = [ordered]@{
                softpaq = 'SP156656'; title = 'HP Firmware Pack (Q22)'; version = $Version
                flashDir = 'bios/sp156656'; flashTool = 'HpFirmwareUpdRec.exe'; silentInstall = $Silent
                biosImage = 'Q22_023000.bin'; mustReboot = $true
                returnCodes = [ordered]@{ '3010' = @{ state = 'SUCCESS'; text = 'restart required' }; '282' = @{ state = 'CANCEL'; text = 'same version' } }
                files = @($files)
            }
        }
        [IO.File]::WriteAllText((Join-Path $Root 'manifest.json'), ($m | ConvertTo-Json -Depth 8))
    }
}

Describe 'ConvertTo-BiosVersion / Compare-BiosVersion' {
    It 'reads <Text> as <Expected>' -ForEach @(
        @{ Text = 'Q22 Ver. 02.29.01'; Expected = '2.29.1' }
        @{ Text = '02.30.00'; Expected = '2.30.0' }
        @{ Text = 'HP Q22 Ver. 02.35.00 (build 7)'; Expected = '2.35.0' }
    ) { (ConvertTo-BiosVersion $Text).ToString() | Should -Be $Expected }
    It 'returns nothing when there is no version' {
        ConvertTo-BiosVersion 'unknown' | Should -BeNullOrEmpty
        ConvertTo-BiosVersion '' | Should -BeNullOrEmpty
        ConvertTo-BiosVersion $null | Should -BeNullOrEmpty
    }
    It 'compares offered against installed' {
        Compare-BiosVersion -Installed ([version]'2.29.1') -Offered ([version]'2.30.0') | Should -Be 'Newer'
        Compare-BiosVersion -Installed ([version]'2.30.0') -Offered ([version]'2.30.0') | Should -Be 'Same'
        Compare-BiosVersion -Installed ([version]'2.35.0') -Offered ([version]'2.30.0') | Should -Be 'Older'
    }
}

Describe 'Format-BiosVersion' {
    It 'prints versions the way HP does' { Format-BiosVersion ([version]'2.29.1') | Should -Be '02.29.01' }
}

Describe 'Assert-PlatformMatch' {
    It 'accepts the same ID in any case and with spaces' { { Assert-PlatformMatch -ManifestPlatform '83EF' -BoardProduct ' 83ef ' } | Should -Not -Throw }
    It 'refuses another board' { { Assert-PlatformMatch -ManifestPlatform '83EF' -BoardProduct '8000' } | Should -Throw '*wrong-platform*' }
    It 'refuses when the board ID cannot be read' { { Assert-PlatformMatch -ManifestPlatform '83EF' -BoardProduct '' } | Should -Throw '*Could not read*' }
}

Describe 'Read-FwManifest and Test-PayloadIntegrity' {
    It 'reads a valid manifest' {
        New-FakePayload -Root (Join-Path $TestDrive 'ok')
        (Read-FwManifest -Dir (Join-Path $TestDrive 'ok')).bios.version | Should -Be '02.30.00'
    }
    It 'complains about a missing manifest' { { Read-FwManifest -Dir (Join-Path $TestDrive 'nothing') } | Should -Throw '*manifest.json not found*' }
    It 'rejects <Why>' -ForEach @(
        @{ Why = 'a path-traversal flashDir'; Edit = { param($m) $m.bios.flashDir = '../../Windows' }; Match = '*relative path*' }
        @{ Why = 'an absolute flashDir'; Edit = { param($m) $m.bios.flashDir = 'C:/x' }; Match = '*relative path*' }
        @{ Why = 'a flash tool with a path'; Edit = { param($m) $m.bios.flashTool = '..\evil.exe' }; Match = '*Unsafe flashTool*' }
        @{ Why = 'a bad platform ID'; Edit = { param($m) $m.platformId = 'ZZZZ' }; Match = '*Bad platformId*' }
        @{ Why = 'an unknown schema'; Edit = { param($m) $m.schema = 2 }; Match = '*schema*' }
        @{ Why = 'a bad version'; Edit = { param($m) $m.bios.version = 'latest' }; Match = '*not a BIOS version*' }
    ) {
        $d = Join-Path $TestDrive ('bad' + [Guid]::NewGuid().ToString('N')); New-FakePayload -Root $d
        $m = Get-Content (Join-Path $d 'manifest.json') -Raw | ConvertFrom-Json
        & $Edit $m
        [IO.File]::WriteAllText((Join-Path $d 'manifest.json'), ($m | ConvertTo-Json -Depth 8))
        { Read-FwManifest -Dir $d } | Should -Throw $Match
    }
    It 'passes integrity for an untouched payload' {
        $d = Join-Path $TestDrive 'int1'; New-FakePayload -Root $d
        @(Test-PayloadIntegrity -Dir $d -Manifest (Read-FwManifest -Dir $d)).Count | Should -Be 0
    }
    It 'still hashes under -WhatIf (Windows PowerShell 5.1 Get-FileHash prints instead of working under -WhatIf)' {
        $d = Join-Path $TestDrive 'int-whatif'; New-FakePayload -Root $d
        $m = Read-FwManifest -Dir $d
        $old = $WhatIfPreference; $WhatIfPreference = $true
        try { $p = @(Test-PayloadIntegrity -Dir $d -Manifest $m) } finally { $WhatIfPreference = $old }
        $p.Count | Should -Be 0
    }
    It 'detects a modified BIOS image' {
        $d = Join-Path $TestDrive 'int2'; New-FakePayload -Root $d
        [IO.File]::WriteAllBytes((Join-Path $d 'bios\sp156656\Q22_023000.bin'), [Text.Encoding]::ASCII.GetBytes('payload Q22_023000.bi!'))
        $p = @(Test-PayloadIntegrity -Dir $d -Manifest (Read-FwManifest -Dir $d))
        $p.Count | Should -Be 1
        $p[0] | Should -Match 'Q22_023000.bin'
    }
    It 'detects a missing file' {
        $d = Join-Path $TestDrive 'int3'; New-FakePayload -Root $d
        Remove-Item (Join-Path $d 'bios\sp156656\HpFirmwareUpdRec.exe')
        (@(Test-PayloadIntegrity -Dir $d -Manifest (Read-FwManifest -Dir $d)) -join ';') | Should -Match 'missing: HpFirmwareUpdRec.exe'
    }
}

Describe 'Get-FlashCommand' {
    It 'accepts HP''s silent command' {
        $c = Get-FlashCommand -SilentInstall '"HpFirmwareUpdRec.exe" -s -b -r' -FlashTool 'HpFirmwareUpdRec.exe'
        $c.Tool | Should -Be 'HpFirmwareUpdRec.exe'
        $c.Arguments | Should -Be @('-s', '-b', '-r')
    }
    It 'refuses <Why>' -ForEach @(
        @{ Why = 'a different tool'; Cmd = '"other.exe" -s -r'; Match = '*manifest flash tool*' }
        @{ Why = 'shell metacharacters'; Cmd = '"HpFirmwareUpdRec.exe" -s -r & calc'; Match = '*Unexpected flash command*' }
        @{ Why = 'a long switch'; Cmd = '"HpFirmwareUpdRec.exe" -s --evil -r'; Match = '*Unexpected flash command*' }
        @{ Why = 'a command without -r (it would reboot by itself)'; Cmd = '"HpFirmwareUpdRec.exe" -s -b'; Match = '*lacks -r*' }
    ) { { Get-FlashCommand -SilentInstall $Cmd -FlashTool 'HpFirmwareUpdRec.exe' } | Should -Throw $Match }
}

Describe 'Get-FlashOutcome' {
    BeforeAll { $script:Rc = (@{ '3010' = @{ state = 'SUCCESS'; text = 'restart' }; '290' = @{ state = 'CANCEL'; text = 'Bitlocker is enabled' } } | ConvertTo-Json | ConvertFrom-Json) }
    It 'treats 3010 as staged' { (Get-FlashOutcome -ExitCode 3010 -ReturnCodes $script:Rc).Staged | Should -BeTrue }
    It 'explains known failures' {
        $o = Get-FlashOutcome -ExitCode 290 -ReturnCodes $script:Rc
        $o.Staged | Should -BeFalse; $o.Text | Should -Match 'Bitlocker'
    }
    It 'handles unknown exit codes' {
        $o = Get-FlashOutcome -ExitCode 77 -ReturnCodes $script:Rc
        $o.Staged | Should -BeFalse; $o.State | Should -Be 'UNKNOWN'
    }
}

Describe 'Compare-BiosSetting' {
    It 'reports changed, added and removed settings only' {
        $before = @(
            [pscustomobject]@{ Class = 'E'; Name = 'Boot Order'; Value = 'USB,NVMe' }
            [pscustomobject]@{ Class = 'E'; Name = 'VT-d'; Value = 'Enable' }
            [pscustomobject]@{ Class = 'S'; Name = 'Asset'; Value = 'x' })
        $after = @(
            [pscustomobject]@{ Class = 'E'; Name = 'Boot Order'; Value = 'NVMe,USB' }
            [pscustomobject]@{ Class = 'E'; Name = 'VT-d'; Value = 'Enable' }
            [pscustomobject]@{ Class = 'E'; Name = 'New'; Value = '1' })
        $d = @(Compare-BiosSetting -Before $before -After $after)
        $d.Count | Should -Be 3
        ($d | Where-Object Setting -eq 'Boot Order').After | Should -Be 'NVMe,USB'
        ($d | Where-Object Setting -eq 'Asset').After | Should -Be '(absent)'
        ($d | Where-Object Setting -eq 'New').Before | Should -Be '(absent)'
    }
    It 'is empty for identical snapshots' {
        $s = @([pscustomobject]@{ Class = 'E'; Name = 'A'; Value = '1' })
        @(Compare-BiosSetting -Before $s -After $s).Count | Should -Be 0
    }
}

Describe 'fwupdate.ps1 main flow (doubles for the environment)' {
    BeforeAll {
        # Copy of the runner with the real environment functions replaced by test doubles.
        $src = Get-Content -LiteralPath $script:Runner -Raw
        $marker = '#region ---- main'
        $head = $src.Substring(0, $src.IndexOf($marker))
        $tail = $src.Substring($src.IndexOf($marker))
        $doubles = @'
function Test-Administrator { $global:FwDouble.Admin }
function Get-SystemFact { [pscustomobject]@{ BoardProduct = $global:FwDouble.Board; Model = 'HP ProDesk 600 G4 DM'; BiosString = $global:FwDouble.BiosString; BiosDate = $null; Installed = (ConvertTo-BiosVersion $global:FwDouble.BiosString) } }
function Get-StickFact { [pscustomobject]@{ DiskNumber = 3; BusType = 'USB'; OnUsb = $true; EspSizeMB = 300 } }
function Get-BiosSettingSnapshot { $global:FwDouble.Settings }
function Read-TypedConfirmation { param([string]$Expected) $global:FwDouble.Asked += $Expected; return ($global:FwDouble.Answer -ceq $Expected) }
function Start-Process { param($FilePath, $ArgumentList, $WorkingDirectory, [switch]$Wait, [switch]$PassThru) $global:FwDouble.Started += ,@($FilePath, ($ArgumentList -join ' ')); [pscustomobject]@{ ExitCode = $global:FwDouble.ExitCode } }

'@
        $script:Copy = Join-Path $TestDrive 'fwupdate-test.ps1'
        [IO.File]::WriteAllText($script:Copy, $head + $doubles + $tail)
    }
    BeforeEach {
        $script:Payload = Join-Path $TestDrive ('pl' + [Guid]::NewGuid().ToString('N'))
        $script:Logs = Join-Path $TestDrive ('lg' + [Guid]::NewGuid().ToString('N'))
        New-FakePayload -Root $script:Payload
        $global:FwDouble = @{
            Admin = $true; Board = '83EF'; BiosString = 'Q22 Ver. 02.29.01'; ExitCode = 3010
            Settings = @([pscustomobject]@{ Class = 'E'; Name = 'Boot Order'; Value = 'USB' }); Answer = 'FLASH 02.30.00'; Asked = @(); Started = @()
        }
    }
    AfterAll { Remove-Variable -Name FwDouble -Scope Global -ErrorAction SilentlyContinue }

    It 'Report mode changes nothing and never starts the flash tool' {
        $out = & $script:Copy -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 | Out-String
        $out | Should -Match 'Offered vs installed : Newer'
        $out | Should -Match 'Report only'
        $global:FwDouble.Started.Count | Should -Be 0
        Test-Path (Join-Path $script:Logs 'flash-pending.json') | Should -BeFalse
    }
    It 'Flash -WhatIf passes the gates, asks nothing and starts nothing' {
        $out = & $script:Copy -Mode Flash -WhatIf -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 *>&1 | Out-String
        $out | Should -Match 'Gates passed'
        $out | Should -Match 'WhatIf: not written'
        $out | Should -Not -Match 'Running: HpFirmwareUpdRec'
        $global:FwDouble.Asked.Count | Should -Be 0
        $global:FwDouble.Started.Count | Should -Be 0
        @(Get-ChildItem $script:Logs -Filter 'bios-settings-before*' -ErrorAction SilentlyContinue).Count | Should -Be 0
    }
    It 'Flash with the typed phrase runs HP''s command once and records the pending flash' {
        $null = & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1
        $global:FwDouble.Asked | Should -Be @('FLASH 02.30.00')
        $global:FwDouble.Started.Count | Should -Be 1
        $global:FwDouble.Started[0][0] | Should -Match 'HpFirmwareUpdRec\.exe$'
        $global:FwDouble.Started[0][1] | Should -Be '-s -b -r'
        $pending = Get-Content (Join-Path $script:Logs 'flash-pending.json') -Raw | ConvertFrom-Json
        $pending.fromVersion | Should -Be '02.29.01'
        $pending.toVersion | Should -Be '02.30.00'
        @(Get-ChildItem $script:Logs -Filter 'bios-settings-before*').Count | Should -Be 1
    }
    It 'a wrong confirmation phrase flashes nothing' {
        $global:FwDouble.Answer = 'flash 02.30.00'
        $null = & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1
        $global:FwDouble.Started.Count | Should -Be 0
        Test-Path (Join-Path $script:Logs 'flash-pending.json') | Should -BeFalse
    }
    It 'refuses without administrator rights' {
        $global:FwDouble.Admin = $false
        { & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 } | Should -Throw '*elevated*'
        $global:FwDouble.Started.Count | Should -Be 0
    }
    It 'refuses a wrong board' {
        $global:FwDouble.Board = '8000'
        { & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 } | Should -Throw '*wrong-platform*'
        $global:FwDouble.Started.Count | Should -Be 0
    }
    It 'refuses the same version and a downgrade' {
        $global:FwDouble.BiosString = 'Q22 Ver. 02.30.00'
        { & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 } | Should -Throw '*already installed*'
        $global:FwDouble.BiosString = 'Q22 Ver. 02.35.00'
        { & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 } | Should -Throw '*OLDER*'
        $global:FwDouble.Started.Count | Should -Be 0
    }
    It 'refuses a tampered payload' {
        [IO.File]::WriteAllBytes((Join-Path $script:Payload 'bios\sp156656\Q22_023000.bin'), [byte[]](1, 2, 3))
        { & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 } | Should -Throw '*integrity*'
        $global:FwDouble.Started.Count | Should -Be 0
    }
    It 'requires the NO BACKUP phrase when settings cannot be exported' {
        $global:FwDouble.Settings = $null
        $null = & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1
        $global:FwDouble.Asked[0] | Should -Be 'NO BACKUP'
        $global:FwDouble.Started.Count | Should -Be 0     # answer was the FLASH phrase, not NO BACKUP
    }
    It 'does not record a pending flash when HP''s tool fails' {
        $global:FwDouble.ExitCode = 290
        { & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 } | Should -Throw '*did not stage*'
        Test-Path (Join-Path $script:Logs 'flash-pending.json') | Should -BeFalse
    }
    It 'Verify reports the applied BIOS and the settings diff' {
        $null = & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1
        $global:FwDouble.BiosString = 'Q22 Ver. 02.30.00'
        $global:FwDouble.Settings = @([pscustomobject]@{ Class = 'E'; Name = 'Boot Order'; Value = 'NVMe' })
        $out = & $script:Copy -Mode Verify -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 | Out-String
        $out | Should -Match 'VERIFIED'
        $out | Should -Match '1 differ'
    }
    It 'Verify says NOT APPLIED when the BIOS did not change' {
        $null = & $script:Copy -Mode Flash -PayloadDir $script:Payload -LogDir $script:Logs 6>&1
        $out = & $script:Copy -Mode Verify -PayloadDir $script:Payload -LogDir $script:Logs 6>&1 | Out-String
        $out | Should -Match 'NOT APPLIED'
    }
}
