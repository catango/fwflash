#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeDiscovery {
    # needed at discovery time for -ForEach
    $script:Nasty = @('p<a>s&s"w\ord''x', "it's", '<>&"''', 'a]]>b', '{{ADMIN_USER}}', '$(calc)', 'back`tick', "curly$([char]0x2018)quote$([char]0x2019)", "u$([char]0xFC)n$([char]0xEF)$([char]0x20AC)ode")
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    . ([scriptblock]::Create((Get-FwFlashLibrarySource)))
    $script:TemplateDir = Join-Path $script:RepoRoot 'templates'
}

Describe 'escaping' {
    It 'XML-escapes <>&"''' {
        ConvertTo-XmlEscaped -Value '<>&"''' | Should -Be '&lt;&gt;&amp;&quot;&apos;'
    }
    It 'rejects control characters in XML values' {
        { ConvertTo-XmlEscaped -Value "a$([char]1)b" } | Should -Throw
    }
    It 'doubles single quotes for PowerShell literals' {
        ConvertTo-PsSingleQuoted -Value "it's" | Should -Be "it''s"
    }
    It 'also doubles typographic single quotes (PowerShell treats them as quotes)' {
        ConvertTo-PsSingleQuoted -Value "a$([char]0x2018)b$([char]0x2019)" | Should -Be "a$([char]0x2018)$([char]0x2018)b$([char]0x2019)$([char]0x2019)"
    }
    It 'rejects line breaks in PowerShell literals' {
        { ConvertTo-PsSingleQuoted -Value "a`nb" } | Should -Throw
    }
}

Describe 'Expand-Template' {
    It 'substitutes known placeholders' {
        Expand-Template -Template 'x={{A}};y={{B}}' -Values @{ A = '1'; B = '2' } -Escape Xml | Should -Be 'x=1;y=2'
    }
    It 'throws on a leftover (unknown) placeholder and names it' {
        { Expand-Template -Template '{{A}} {{MISSING}}' -Values @{ A = '1' } -Escape Xml } | Should -Throw '*{{MISSING}}*'
    }
    It 'does not re-expand placeholder-like text inside a value (single pass)' {
        Expand-Template -Template '{{A}}|{{B}}' -Values @{ A = '{{B}}'; B = 'x' } -Escape Xml | Should -Be '{{B}}|x'
    }
    It 'lists placeholder names once' {
        Get-TemplatePlaceholder -Text '{{A}}{{B}}{{A}}' | Should -Be @('A', 'B')
    }
    It 'returns no names for text without placeholders' {
        @(Get-TemplatePlaceholder -Text 'plain {x} {{ not }}').Count | Should -Be 0
    }
}

Describe 'templates/unattend.xml' {
    BeforeAll {
        $script:Xml = Get-Content -LiteralPath (Join-Path $script:TemplateDir 'unattend.xml') -Raw
        $script:XmlKeys = Get-TemplatePlaceholder -Text $script:Xml
        function script:New-XmlValues([string]$Password) {
            @{ COMPUTER_NAME = 'FWFLASH'; ADMIN_USER = 'fwadmin'; ADMIN_PASSWORD = $Password
               LOCALE = 'en-US'; INPUT_LOCALE = 'en-US'; TIME_ZONE = 'UTC' }
        }
    }
    It 'uses the documented placeholders only' {
        foreach ($k in 'COMPUTER_NAME', 'ADMIN_USER', 'ADMIN_PASSWORD', 'LOCALE', 'INPUT_LOCALE', 'TIME_ZONE') {
            $script:XmlKeys | Should -Contain $k
        }
    }
    It 'is not well-formed as a raw template only if placeholders break it (sanity: renders cleanly)' {
        { Test-RenderedXml -Text (Expand-Template -Template $script:Xml -Values (New-XmlValues 'x') -Escape Xml) } | Should -Not -Throw
    }
    It 'renders valid XML and round-trips password <_>' -ForEach $script:Nasty {
        $pw = $_
        $out = Expand-Template -Template $script:Xml -Values (New-XmlValues $pw) -Escape Xml
        { Test-RenderedXml -Text $out } | Should -Not -Throw
        $doc = [xml]$out
        $ns = New-Object System.Xml.XmlNamespaceManager $doc.NameTable
        $ns.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
        $values = $doc.SelectNodes('//u:Password/u:Value', $ns) | ForEach-Object { $_.InnerText }
        @($values).Count | Should -BeGreaterOrEqual 2          # AutoLogon + LocalAccount
        foreach ($v in $values) { $v | Should -BeExactly $pw }
    }
    It 'leaves no placeholder behind' {
        $out = Expand-Template -Template $script:Xml -Values (New-XmlValues 'x') -Escape Xml
        @(Get-TemplatePlaceholder -Text $out).Count | Should -Be 0
    }
    It 'prevents automatic device encryption (oobeSystem) and has no Server-only or discouraged settings' {
        $doc = [xml]$script:Xml
        $ns = New-Object System.Xml.XmlNamespaceManager $doc.NameTable
        $ns.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
        $doc.SelectSingleNode("//u:settings[@pass='oobeSystem']/u:component[@name='Microsoft-Windows-SecureStartup-FilterDriver']/u:PreventDeviceEncryption", $ns).InnerText | Should -Be 'true'
        $script:Xml | Should -Not -Match 'SkipMachineOOBE|SkipUserOOBE|HideLocalAccountScreen'
        # SanPolicy is only valid in offlineServicing, so it must not be in this first-boot file
        $script:Xml | Should -Not -Match 'SanPolicy'
    }
    It 'skips the OOBE pages it can skip' {
        foreach ($t in 'HideEULAPage', 'HideOnlineAccountScreens', 'HideWirelessSetupInOOBE') {
            $script:Xml | Should -Match "<$t>true</$t>"
        }
        $script:Xml | Should -Match '<ProtectYourPC>3</ProtectYourPC>'
    }
    It 'contains the RDP firewall group and the first-logon command' {
        $script:Xml | Should -Match ([regex]::Escape('@FirewallAPI.dll,-28752'))
        $script:Xml | Should -Match ([regex]::Escape('C:\Setup\firstlogon.ps1'))
    }
}

Describe 'templates/firstlogon.ps1' {
    BeforeAll {
        $script:Ps = Get-Content -LiteralPath (Join-Path $script:TemplateDir 'firstlogon.ps1') -Raw
        function script:New-PsValues([string]$Key) {
            @{ TAILSCALE_AUTHKEY = $Key; TAILSCALE_HOSTNAME = 'fwflash'; NTFY_TOPIC = 'topic' }
        }
    }
    It 'parses as a template (placeholders sit inside string literals)' {
        { Test-RenderedPowerShell -Text $script:Ps } | Should -Not -Throw
    }
    It 'renders parseable PowerShell and round-trips auth key <_>' -ForEach $script:Nasty {
        $key = $_
        $out = Expand-Template -Template $script:Ps -Values (New-PsValues $key) -Escape PowerShell
        { Test-RenderedPowerShell -Text $out } | Should -Not -Throw
        # evaluate only the $TailscaleAuthKey assignment from the rendered script
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($out, [ref]$null, [ref]$null)
        $assign = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$TailscaleAuthKey' }, $true)
        $assign.Count | Should -Be 1
        $TailscaleAuthKey = $null
        Invoke-Expression $assign[0].Extent.Text
        $TailscaleAuthKey | Should -BeExactly $key
    }
    It 'renders empty optional values' {
        $out = Expand-Template -Template $script:Ps -Values (New-PsValues '') -Escape PowerShell
        { Test-RenderedPowerShell -Text $out } | Should -Not -Throw
    }
    It 'detects broken PowerShell' {
        { Test-RenderedPowerShell -Text "if (`$x {" } | Should -Throw
    }
    It 'detects broken embedded here-string scripts' {
        $bad = "`$s = @'`nif (`$x {`n'@`n"
        { Test-RenderedPowerShell -Text $bad } | Should -Throw '*Embedded*'
    }
    It 'keeps the documented behaviours' {
        $script:Ps | Should -Match 'LocalSubnet'
        $script:Ps | Should -Match '100\.64\.0\.0/10'
        $script:Ps | Should -Match 'NewDiskPolicy OnlineAll'
        $script:Ps | Should -Match 'TS_UNATTENDEDMODE=always'
        $script:Ps | Should -Match 'TS_ALLOWINCOMINGCONNECTIONS=always'
        $script:Ps | Should -Match 'TS_INSTALLUPDATES=never'
        $script:Ps | Should -Match 'TS_NOLAUNCH=yes'
        $script:Ps | Should -Match 'AtStartup'
        $script:Ps | Should -Match '--unattended'
        $script:Ps | Should -Match 'ip\.txt'
    }
}

Describe 'templates/fwupdate.ps1 (HP firmware runner)' {
    It 'parses as PowerShell and has no template placeholders' {
        $path = Join-Path $script:TemplateDir 'fwupdate.ps1'
        $tokens = $null; $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errs)
        $errs | Should -BeNullOrEmpty
        (Get-Content -LiteralPath $path -Raw) | Should -Not -Match '\{\{[A-Za-z0-9_]+\}\}'
    }
    It 'is ASCII only (Windows PowerShell 5.1 reads BOM-less files as ANSI)' {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $script:TemplateDir 'fwupdate.ps1'))
        @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }
    It 'passes the builder''s own PowerShell validation' {
        { Test-RenderedPowerShell -Text (Get-Content -LiteralPath (Join-Path $script:TemplateDir 'fwupdate.ps1') -Raw) } | Should -Not -Throw
    }
}
