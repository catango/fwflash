#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Tests for Get-FwFlashIso.ps1. A local HttpListener plays the image host (bearer token, manifest, Range).

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:Fetcher = Join-Path (Split-Path -Parent $PSScriptRoot) 'Get-FwFlashIso.ps1'
    . ([scriptblock]::Create((Get-FwFlashLibrarySource -Path $script:Fetcher)))

    $script:Tok = 'tok-0123456789abcdef0123456789abcdef'
    $script:SecTok = ConvertTo-SecureString $script:Tok -AsPlainText -Force

    function script:New-FakeIso {
        param([string]$Directory, [int]$Size = 3MB)
        $p = Join-Path $Directory 'src.iso'
        $b = New-Object byte[] $Size
        (New-Object System.Random 42).NextBytes($b)
        [System.IO.File]::WriteAllBytes($p, $b)
        return $p
    }
    function script:New-ManifestJson([string]$Path) {
        @{ sha256 = (Get-Sha256Hex -Path $Path).ToLower(); size = (Get-Item $Path).Length; name = 'windows.iso' } | ConvertTo-Json
    }
}

Describe 'Test-ImageUrl' {
    It 'accepts https and normal paths' {
        (Test-ImageUrl 'https://images.example.com/windows.iso').Host | Should -Be 'images.example.com'
    }
    It 'accepts http only for loopback' {
        { Test-ImageUrl 'http://localhost:8080/windows.iso' } | Should -Not -Throw
        { Test-ImageUrl 'http://127.0.0.1/windows.iso' } | Should -Not -Throw
        { Test-ImageUrl 'http://images.example.com/windows.iso' } | Should -Throw '*https*'
    }
    It 'rejects credentials, fragments, directories and non-URLs' {
        { Test-ImageUrl 'https://user:pw@images.example.com/windows.iso' } | Should -Throw '*credentials*'
        { Test-ImageUrl 'https://images.example.com/windows.iso#x' } | Should -Throw '*fragment*'
        { Test-ImageUrl 'https://images.example.com/' } | Should -Throw '*file*'
        { Test-ImageUrl 'not a url' } | Should -Throw '*absolute*'
        { Test-ImageUrl 'ftp://images.example.com/windows.iso' } | Should -Throw '*https*'
    }
}

Describe 'URL helpers' {
    It 'Get-SafeUrl drops the query string' {
        Get-SafeUrl ([uri]'https://h.example/a/windows.iso?sig=SECRET&x=1') | Should -Be 'https://h.example/a/windows.iso'
    }
    It 'Get-ManifestUri appends .json to the path and keeps the query' {
        (Get-ManifestUri ([uri]'https://h.example/a/windows.iso?sig=S')).AbsoluteUri | Should -Be 'https://h.example/a/windows.iso.json?sig=S'
    }
}

Describe 'ConvertFrom-ImageManifest' {
    It 'reads sha256 and size' {
        $h = 'ab' * 32
        $m = ConvertFrom-ImageManifest -Text (@{ sha256 = $h; size = 6000000000 } | ConvertTo-Json)
        $m.Sha256 | Should -Be $h.ToUpper()
        $m.Size | Should -Be 6000000000
    }
    It 'rejects bad JSON, missing or bad fields and implausible sizes' {
        { ConvertFrom-ImageManifest -Text 'nope' } | Should -Throw '*valid JSON*'
        { ConvertFrom-ImageManifest -Text '{"size":6000000000}' } | Should -Throw "*no 'sha256'*"
        { ConvertFrom-ImageManifest -Text '{"sha256":"zz","size":6000000000}' } | Should -Throw '*valid sha256*'
        { ConvertFrom-ImageManifest -Text (@{ sha256 = ('ab' * 32); size = 1000 } | ConvertTo-Json) } | Should -Throw '*implausible*'
    }
    It 'honours a lower floor for tests' {
        { ConvertFrom-ImageManifest -Text (@{ sha256 = ('ab' * 32); size = 1000 } | ConvertTo-Json) -MinBytes 100 } | Should -Not -Throw
    }
}

Describe 'Get-CachedFileName / Assert-BearerToken' {
    It 'names the cache file after the first 12 hash digits' {
        Get-CachedFileName -Sha256 ('AB' * 32) | Should -Be 'windows-abababababab.iso'
    }
    It 'accepts URL-safe tokens' { { Assert-BearerToken 'abcDEF0123456789._~+/=-xyz' } | Should -Not -Throw }
    It 'rejects short tokens, spaces and line breaks' {
        { Assert-BearerToken 'short' } | Should -Throw
        { Assert-BearerToken ('a' * 20 + ' b') } | Should -Throw
        { Assert-BearerToken ('a' * 20 + "`r`nX-Evil: 1") } | Should -Throw
    }
}

Describe 'Get-FwFlashIso.ps1 against a local image server' {
    BeforeEach {
        $script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ('fwiso-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Work
        $script:Src = New-FakeIso -Directory $script:Work
        $script:Hash = Get-Sha256Hex -Path $script:Src
        $script:Out = Join-Path $script:Work 'cache'
        $script:Srv = $null
    }
    AfterEach {
        Stop-TestImageServer $script:Srv
        Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'downloads, verifies the hash from the manifest and returns the path' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -ManifestJson (New-ManifestJson $script:Src)
        $p = & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -OutputDir $script:Out -MinSizeBytes 1KB -RetryDelaySeconds 0 6>$null
        $p | Should -Be (Join-Path $script:Out ('windows-{0}.iso' -f $script:Hash.Substring(0, 12).ToLower()))
        Get-Sha256Hex -Path $p | Should -Be $script:Hash
        Test-Path "$p.part" | Should -BeFalse
    }

    It 'uses -Sha256 when the server has no manifest' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok
        $p = & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -Sha256 $script:Hash -OutputDir $script:Out -MinSizeBytes 1KB 6>$null
        Get-Sha256Hex -Path $p | Should -Be $script:Hash
    }

    It 'fails without -Sha256 and without a manifest' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok
        { & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -OutputDir $script:Out -MinSizeBytes 1KB 6>$null } | Should -Throw '*Give -Sha256*'
    }

    It 'refuses a pin that differs from the manifest' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -ManifestJson (New-ManifestJson $script:Src)
        { & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -Sha256 ('00' * 32) -OutputDir $script:Out -MinSizeBytes 1KB 6>$null } | Should -Throw '*not the pinned one*'
    }

    It 'stops at once on a wrong token (no retries) and never prints the token' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -ManifestJson (New-ManifestJson $script:Src)
        $bad = ConvertTo-SecureString 'wrong-token-0123456789abcdef' -AsPlainText -Force
        $err = $null
        try { & $script:Fetcher -Url $script:Srv.Url -Token $bad -OutputDir $script:Out -MinSizeBytes 1KB 6>$null } catch { $err = $_.Exception.Message }
        $err | Should -BeLike '*Access denied*'
        $err | Should -Not -BeLike '*wrong-token*'
        $script:Srv.State.Requests | Should -BeLessOrEqual 2
    }

    It 'rejects a token that is not header-safe before any request' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src
        $bad = ConvertTo-SecureString "aaaaaaaaaaaaaaaaaaaa`r`nX: y" -AsPlainText -Force
        { & $script:Fetcher -Url $script:Srv.Url -Token $bad -Sha256 $script:Hash -OutputDir $script:Out -MinSizeBytes 1KB 6>$null } | Should -Throw '*token must be*'
        $script:Srv.State.Requests | Should -Be 0
    }

    It 'resumes after the connection is cut mid-body' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -ManifestJson (New-ManifestJson $script:Src) -DropFirstAfter 1MB
        $p = & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -OutputDir $script:Out -MinSizeBytes 1KB -RetryDelaySeconds 0 6>$null
        Get-Sha256Hex -Path $p | Should -Be $script:Hash
        @($script:Srv.State.RangeHeaders).Count | Should -BeGreaterOrEqual 1
        @($script:Srv.State.RangeHeaders)[0] | Should -Match '^bytes=\d+-$'
    }

    It 'starts over when the server ignores Range' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -ManifestJson (New-ManifestJson $script:Src) -DropFirstAfter 1MB -IgnoreRange
        $p = & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -OutputDir $script:Out -MinSizeBytes 1KB -RetryDelaySeconds 0 6>$null
        Get-Sha256Hex -Path $p | Should -Be $script:Hash
    }

    It 'deletes the download and fails on a hash mismatch' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok
        { & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -Sha256 ('00' * 32) -OutputDir $script:Out -MinSizeBytes 1KB 6>$null } | Should -Throw '*SHA256 mismatch*'
        @(Get-ChildItem -LiteralPath $script:Out -Force).Count | Should -Be 0
    }

    It 'reuses a verified cached copy without downloading again' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -ManifestJson (New-ManifestJson $script:Src)
        $null = & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -OutputDir $script:Out -MinSizeBytes 1KB 6>$null
        $before = $script:Srv.State.Requests
        $p = & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -OutputDir $script:Out -MinSizeBytes 1KB 6>$null
        Test-Path $p | Should -BeTrue
        ($script:Srv.State.Requests - $before) | Should -Be 1      # only the manifest request
    }

    It 'replaces a corrupt cached copy' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -ManifestJson (New-ManifestJson $script:Src)
        $p = & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -OutputDir $script:Out -MinSizeBytes 1KB 6>$null
        [System.IO.File]::WriteAllBytes($p, [byte[]](1..10))
        $p2 = & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -OutputDir $script:Out -MinSizeBytes 1KB 6>$null 3>$null
        Get-Sha256Hex -Path $p2 | Should -Be $script:Hash
    }

    It 'writes nothing under -WhatIf' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -ManifestJson (New-ManifestJson $script:Src)
        $r = & $script:Fetcher -Url $script:Srv.Url -Token $script:SecTok -OutputDir $script:Out -MinSizeBytes 1KB -WhatIf 6>$null
        $r | Should -BeNullOrEmpty
        Test-Path $script:Out | Should -BeFalse
    }

    It 'downloads from a signed-style URL: pinned hash, manifest refused with 403 (regression: CI ISO_URL)' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -ManifestStatus 403
        $p = & $script:Fetcher -Url $script:Srv.Url -Sha256 $script:Hash -OutputDir $script:Out -MinSizeBytes 1KB 6>$null
        Get-Sha256Hex -Path $p | Should -Be $script:Hash
    }

    It 'finds the size with a ranged GET when the server rejects HEAD' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -RejectHead
        $p = & $script:Fetcher -Url $script:Srv.Url -Sha256 $script:Hash -OutputDir $script:Out -MinSizeBytes 1KB 6>$null
        Get-Sha256Hex -Path $p | Should -Be $script:Hash
    }

    It 'still reports a wrong token when there is no manifest' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok
        $bad = ConvertTo-SecureString 'wrong-token-0123456789abcdef' -AsPlainText -Force
        { & $script:Fetcher -Url $script:Srv.Url -Token $bad -Sha256 $script:Hash -OutputDir $script:Out -MinSizeBytes 1KB 6>$null } | Should -Throw '*Access denied*'
    }

    It 'reports a missing object' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -Name 'other.iso'
        $u = $script:Srv.Url -replace 'other\.iso$', 'windows.iso'
        { & $script:Fetcher -Url $u -Token $script:SecTok -Sha256 $script:Hash -OutputDir $script:Out -MinSizeBytes 1KB 6>$null } | Should -Throw '*Not found*'
    }

    It 'takes the token from FWFLASH_IMAGE_TOKEN' {
        $script:Srv = Start-TestImageServer -FilePath $script:Src -Token $script:Tok -ManifestJson (New-ManifestJson $script:Src)
        $old = $env:FWFLASH_IMAGE_TOKEN
        try {
            $env:FWFLASH_IMAGE_TOKEN = $script:Tok
            $p = & $script:Fetcher -Url $script:Srv.Url -OutputDir $script:Out -MinSizeBytes 1KB 6>$null
            Test-Path $p | Should -BeTrue
        }
        finally { $env:FWFLASH_IMAGE_TOKEN = $old }
    }
}
