#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:Script = Get-FwFlashScriptPath
    $script:Cmd    = Get-Command $script:Script
}

Describe 'New-FwFlashStick.ps1 parameter declaration' {
    It 'declares the three parameter sets with Disk as default' {
        $script:Cmd.ParameterSets.Name | Should -Contain 'Disk'
        $script:Cmd.ParameterSets.Name | Should -Contain 'Vhdx'
        $script:Cmd.ParameterSets.Name | Should -Contain 'PostProcess'
        ($script:Cmd.ParameterSets | Where-Object IsDefault).Name | Should -Be 'Disk'
    }
    It 'supports ShouldProcess (-WhatIf / -Confirm)' {
        $script:Cmd.Parameters.Keys | Should -Contain 'WhatIf'
        $script:Cmd.Parameters.Keys | Should -Contain 'Confirm'
    }
    It 'takes the ISO from -IsoPath or -IsoUrl (neither is mandatory on its own; the script requires one at run time)' {
        $script:Cmd.Parameters.Keys | Should -Contain 'IsoUrl'
        $script:Cmd.Parameters['IsoPath'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -Not -Contain $true
    }
    It 'validates -IsoSha256 as 64 hex digits' {
        { & $script:Script -IsoUrl https://h.example/windows.iso -IsoSha256 xyz -TargetDiskNumber 1 -WhatIf } | Should -Throw
    }
    It 'keeps target parameters in their own sets' {
        $script:Cmd.Parameters['TargetDiskNumber'].ParameterSets.Keys | Should -Be @('Disk')
        $script:Cmd.Parameters['VhdxPath'].ParameterSets.Keys         | Should -Be @('Vhdx')
        $script:Cmd.Parameters['VhdxSizeGB'].ParameterSets.Keys       | Should -Be @('Vhdx')
        $script:Cmd.Parameters['WindowsDriveLetter'].ParameterSets.Keys | Should -Be @('PostProcess')
    }
    It 'refuses a plain string for every secret with a message that says how to fix it' {
        $secure = ConvertTo-SecureString 'x' -AsPlainText -Force
        foreach ($name in 'AdminPassword', 'TailscaleAuthKey', 'IsoToken') {
            $bad = @{ $name = 'plain-text' }
            $err = $null
            try { & $script:Script -IsoPath 'D:\x.iso' -TargetDiskNumber 1 -WhatIf @bad } catch { $err = $_.Exception.Message }
            $err | Should -Match "-$name must be a SecureString"
            $err | Should -Match 'Read-Host -AsSecureString'
            $err | Should -Not -Match 'plain-text'
        }
        $v = $script:Cmd.Parameters['TailscaleAuthKey'].Attributes.Where({ $_ -is [System.Management.Automation.ValidateScriptAttribute] })
        $v.ScriptBlock.InvokeWithContext(@{}, @([psvariable]::new('_', $secure))) | Should -Be $true
    }
    It 'has comment-based help with synopsis and examples' {
        $h = Get-Help $script:Script
        $h.Synopsis | Should -Not -BeNullOrEmpty
        @($h.Examples.Example).Count | Should -BeGreaterThan 1
    }
}

Describe 'New-FwFlashStick.ps1 parameter validation (fails at binding, before any work)' {
    It 'rejects -TargetDiskNumber together with -VhdxPath' {
        { & $script:Script -IsoPath x.iso -TargetDiskNumber 1 -VhdxPath y.vhdx -WhatIf } | Should -Throw
    }
    It 'rejects -VhdxSizeGB with -TargetDiskNumber' {
        { & $script:Script -IsoPath x.iso -TargetDiskNumber 1 -VhdxSizeGB 64 -WhatIf } | Should -Throw
    }
    It 'makes -WindowsDriveLetter and -PostProcessOnly mandatory in the PostProcess set' {
        # (checked via metadata: invoking without them would prompt interactively)
        foreach ($n in 'WindowsDriveLetter', 'PostProcessOnly') {
            $script:Cmd.Parameters[$n].ParameterSets['PostProcess'].IsMandatory | Should -BeTrue
        }
    }
    It 'rejects -PostProcessOnly together with a target disk' {
        { & $script:Script -IsoPath x.iso -PostProcessOnly -WindowsDriveLetter E -TargetDiskNumber 1 -WhatIf } | Should -Throw
    }
    It 'makes the target mandatory in the Disk and Vhdx sets' {
        $script:Cmd.Parameters['TargetDiskNumber'].ParameterSets['Disk'].IsMandatory | Should -BeTrue
        $script:Cmd.Parameters['VhdxPath'].ParameterSets['Vhdx'].IsMandatory         | Should -BeTrue
    }
    It 'rejects <Name>=<Value>' -ForEach @(
        @{ Name = 'ComputerName';       Value = 'THISNAMEISWAYTOOLONG' }
        @{ Name = 'ComputerName';       Value = '12345' }
        @{ Name = 'ComputerName';       Value = 'bad_name' }
        @{ Name = 'AdminUser';          Value = 'a/b' }
        @{ Name = 'AdminUser';          Value = 'x@y' }
        @{ Name = 'Locale';             Value = 'english' }
        @{ Name = 'InputLocale';        Value = '409' }
        @{ Name = 'TimeZone';           Value = 'Not/AZone' }
        @{ Name = 'TailscaleHostname';  Value = 'Has_Underscore' }
        @{ Name = 'TailscaleHostname';  Value = '-lead' }
        @{ Name = 'NtfyTopic';          Value = 'a b' }
        @{ Name = 'NtfyTopic';          Value = 'x/../y' }
    ) {
        $splat = @{ IsoPath = 'x.iso'; TargetDiskNumber = 1; WhatIf = $true; $Name = $Value }
        { & $script:Script @splat } | Should -Throw
    }
    It 'rejects -VhdxSizeGB below 32' {
        { & $script:Script -IsoPath x.iso -VhdxPath y.vhdx -VhdxSizeGB 8 -WhatIf } | Should -Throw
    }
    It 'rejects a malformed -WindowsDriveLetter' {
        { & $script:Script -IsoPath x.iso -PostProcessOnly -WindowsDriveLetter 'EE' -WhatIf } | Should -Throw
    }
}
