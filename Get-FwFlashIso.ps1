<#
.SYNOPSIS
    Downloads the Windows ISO from your private image host (Cloudflare R2 behind a token-gated Worker) to the
    BUILD PC, resumes interrupted transfers and verifies the SHA256.
.DESCRIPTION
    The ISO is imported once into R2 by the import-image workflow (docs/CLOUDFLARE.md). This script is what the
    builder (New-FwFlashStick.ps1 -IsoUrl ...) and CI call to get it back:

      * GET <Url> with "Authorization: Bearer <token>" (the token is a SecureString and never printed);
      * resumes a partial download (<file>.part) with an HTTP Range request, up to -MaxAttempts times;
      * the expected SHA256 is -Sha256 (pin it: protects against a swapped object) or, when omitted, the value in
        the manifest <Url>.json written by the import pipeline;
      * a file that already exists in -OutputDir with the right hash is reused (no download);
      * a download whose hash does not match is deleted and the script stops.

    The manifest is optional: with -Sha256 a plain or signed URL (SAS link, one-time vendor link) works as well; a manifest
    the server refuses (403/404) is ignored, and the size comes from HEAD or, if that is refused, a one-byte ranged GET.
    The query string of the URL (it may carry a signature) is never printed. http:// is accepted for loopback
    only (tests); credentials in the URL (user:password@host) are refused.

    The path of the verified ISO is written to the success stream, so it can be given to the builder:
        .\New-FwFlashStick.ps1 -IsoPath (.\Get-FwFlashIso.ps1 -Url $u -Sha256 $h -Token $t) ...
.PARAMETER Url
    https URL of the image, e.g. https://images.example.com/windows.iso.
.PARAMETER Sha256
    Expected SHA256 of the ISO (64 hex digits). Without it the manifest <Url>.json is used.
.PARAMETER Token
    Bearer token (SecureString). Default: the environment variable FWFLASH_IMAGE_TOKEN, if set. No token = no
    Authorization header (public object or a signed URL).
.PARAMETER OutputDir
    Download / cache folder (default: %TEMP%\fwflash-iso). The file is named windows-<first 12 hash digits>.iso.
.PARAMETER MaxAttempts
    Download attempts before giving up (default 10). Authentication errors and 404 are not retried.
.PARAMETER RetryDelaySeconds
    Pause between download attempts (default 10).
.PARAMETER MinSizeBytes
    Plausibility floor for the image size (default 1 GB: a Windows ISO is never smaller; catches an error page or a
    wrong URL). Lower it only for tests.
.PARAMETER Force
    Download again even if a verified copy is in OutputDir.
.EXAMPLE
    $t = Read-Host -AsSecureString 'image token'
    .\Get-FwFlashIso.ps1 -Url https://images.example.com/windows.iso -Token $t
    Hash taken from windows.iso.json on the server; prints the local path.
.EXAMPLE
    .\Get-FwFlashIso.ps1 -Url https://images.example.com/windows.iso -Token $t -Sha256 <hash> -WhatIf
    Resolves the expected hash and the size and prints what would be downloaded; writes nothing.
.NOTES
    Windows PowerShell 5.1 or newer (also runs on PowerShell 7 on Linux/macOS, which the tests use).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$Url,

    [ValidatePattern('^[0-9A-Fa-f]{64}$')]
    [string]$Sha256,

    [ValidateScript({ if ($_ -is [securestring]) { $true } else { throw "-Token must be a SecureString, not a plain string. Use: `$secret = Read-Host -AsSecureString 'Token'  (or ConvertTo-SecureString `$text -AsPlainText -Force)" } })]
    [object]$Token,

    [ValidateNotNullOrEmpty()]
    [string]$OutputDir = (Join-Path ([System.IO.Path]::GetTempPath()) 'fwflash-iso'),

    [ValidateRange(1, 100)]
    [int]$MaxAttempts = 10,

    [ValidateRange(0, 300)]
    [int]$RetryDelaySeconds = 10,

    [ValidateRange(1, 1TB)]
    [long]$MinSizeBytes = 1GB,

    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ToolVersion = '1.0.0'



#region ---- pure helpers (unit tested; no side effects) ---------------------------------

function Test-ImageUrl {
    <# Validates the URL and returns it as [uri]. https only (http for loopback, used by the tests). #>
    param([Parameter(Mandatory = $true)][string]$Value)
    $u = $null
    if (-not [System.Uri]::TryCreate($Value.Trim(), [System.UriKind]::Absolute, [ref]$u)) { throw 'The image URL is not an absolute URL.' }
    if ($u.UserInfo) { throw 'The image URL must not contain credentials (user:password@host); use -Token.' }
    if ($u.Fragment) { throw 'The image URL must not contain a #fragment.' }
    $loopback = ($u.IsLoopback)
    if ($u.Scheme -ne 'https' -and -not ($u.Scheme -eq 'http' -and $loopback)) {
        throw "The image URL must use https (got '$($u.Scheme)')."
    }
    if ($u.AbsolutePath -eq '/' -or $u.AbsolutePath -match '/$') { throw 'The image URL must name a file (it ends with a slash).' }
    return $u
}

function Get-SafeUrl {
    <# URL without query string, for messages (a signed URL carries its signature there). #>
    param([Parameter(Mandatory = $true)][uri]$Uri)
    return ('{0}://{1}{2}' -f $Uri.Scheme, $Uri.Authority, $Uri.AbsolutePath)
}

function Get-ManifestUri {
    <# <path>.json next to the image, same query string. #>
    param([Parameter(Mandatory = $true)][uri]$Uri)
    $b = New-Object System.UriBuilder($Uri)
    $b.Path = $b.Path + '.json'
    return $b.Uri
}

function ConvertFrom-ImageManifest {
    <# Parses the manifest written by the import pipeline and checks the fields this tool relies on. #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text, [long]$MinBytes = 1GB)
    try { $m = $Text | ConvertFrom-Json } catch { throw 'The image manifest is not valid JSON.' }
    foreach ($f in 'sha256', 'size') {
        if (-not ($m.PSObject.Properties.Name -contains $f)) { throw "The image manifest has no '$f'." }
    }
    $sha = ([string]$m.sha256).Trim()
    if ($sha -notmatch '^[0-9A-Fa-f]{64}$') { throw 'The image manifest has no valid sha256.' }
    $size = 0L
    if (-not [long]::TryParse(([string]$m.size), [ref]$size) -or $size -lt $MinBytes) {
        throw "The image manifest has an implausible size ('$($m.size)')."
    }
    return [pscustomobject]@{ Sha256 = $sha.ToUpperInvariant(); Size = $size }
}

function Get-CachedFileName {
    param([Parameter(Mandatory = $true)][ValidatePattern('^[0-9A-Fa-f]{64}$')][string]$Sha256)
    return ('windows-{0}.iso' -f $Sha256.Substring(0, 12).ToLowerInvariant())
}

function Assert-BearerToken {
    <# A token goes into an HTTP header: refuse anything that could break out of it. #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value)
    if ($Value -notmatch '^[A-Za-z0-9._~+/=-]{16,512}$') {
        throw 'The token must be 16-512 characters of A-Z a-z 0-9 . _ ~ + / = - (no spaces or line breaks).'
    }
}

function ConvertFrom-SecureStringPlain {
    <# SecureString -> string. Keep the result's lifetime as short as possible. #>
    param([Parameter(Mandatory = $true)][securestring]$Secure)
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Get-Sha256Hex {
    <# .NET hash: Get-FileHash is a script cmdlet on Windows PowerShell 5.1 and returns nothing under -WhatIf. #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try { return ([System.BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-', '') }
    finally { $fs.Dispose(); $sha.Dispose() }
}

function New-FatalError {
    <# An exception the retry loop must not retry (wrong token, missing object, bad hash). #>
    param([Parameter(Mandatory = $true)][string]$Message)
    $e = New-Object System.InvalidOperationException($Message)
    $e.Data['fatal'] = $true
    return $e
}

#endregion

#region ---- HTTP -------------------------------------------------------------------------

function New-ImageHttpClient {
    Add-Type -AssemblyName System.Net.Http
    try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12 } catch { }
    $c = New-Object System.Net.Http.HttpClient
    $c.Timeout = [TimeSpan]::FromMinutes(5)      # time to the response headers; the body is streamed
    $c.DefaultRequestHeaders.UserAgent.ParseAdd("fwflash-iso/$script:ToolVersion")
    return $c
}

function New-ImageRequest {
    param(
        [Parameter(Mandatory = $true)][uri]$Uri,
        [string]$Method = 'GET',
        [string]$TokenPlain,
        [Nullable[long]]$RangeFrom
    )
    $req = New-Object System.Net.Http.HttpRequestMessage ([System.Net.Http.HttpMethod]::new($Method), $Uri)
    if ($TokenPlain) {
        [void]$req.Headers.TryAddWithoutValidation('Authorization', "Bearer $TokenPlain")   # token was validated by Assert-BearerToken
    }
    if ($null -ne $RangeFrom -and $RangeFrom -gt 0) {
        [void]$req.Headers.TryAddWithoutValidation('Range', "bytes=$([long]$RangeFrom)-")
    }
    return $req
}

function Test-ImageResponse {
    <# Throws a fatal error for statuses that a retry cannot fix; returns for success. #>
    param([Parameter(Mandatory = $true)]$Response, [Parameter(Mandatory = $true)][uri]$Uri)
    $code = [int]$Response.StatusCode
    $where = Get-SafeUrl $Uri
    if ($code -eq 401 -or $code -eq 403) { throw (New-FatalError "Access denied by $where (HTTP $code). Check the token (-Token / FWFLASH_IMAGE_TOKEN).") }
    if ($code -eq 404) { throw (New-FatalError "Not found: $where (HTTP 404). Has the image been imported? (docs/CLOUDFLARE.md)") }
}

function Get-ImageManifest {
    <# Fetches <Url>.json. Returns $null when the server has none or refuses it (404, 401/403, other errors): a plain or
       signed URL (SAS link, one-time vendor link) has no manifest, and appending ".json" breaks its signature (403).
       A wrong token is still caught by the download itself. A manifest that exists but is malformed is an error. #>
    param([Parameter(Mandatory = $true)]$Client, [Parameter(Mandatory = $true)][uri]$Uri, [string]$TokenPlain, [long]$MinBytes = 1GB)
    $mUri = Get-ManifestUri $Uri
    $req = New-ImageRequest -Uri $mUri -TokenPlain $TokenPlain
    $resp = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    # 401 to a request that carried a token means the token is wrong (the Worker answers 401); stop here with a clear message
    if ($TokenPlain -and [int]$resp.StatusCode -eq 401) { Test-ImageResponse -Response $resp -Uri $mUri }
    if (-not $resp.IsSuccessStatusCode) {
        Write-Host "No manifest at $(Get-SafeUrl $mUri) (HTTP $([int]$resp.StatusCode))."
        return $null
    }
    $mLen = $resp.Content.Headers.ContentLength
    if ($null -ne $mLen -and $mLen -gt 1MB) { throw "The manifest at $(Get-SafeUrl $mUri) is $mLen bytes: not a manifest." }
    return (ConvertFrom-ImageManifest -Text $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() -MinBytes $MinBytes)
}

function Get-ImageSize {
    <# Size of the image: HEAD first; servers that refuse HEAD (some signed-link CDNs) get a one-byte ranged GET, whose
       Content-Range carries the total. #>
    param([Parameter(Mandatory = $true)]$Client, [Parameter(Mandatory = $true)][uri]$Uri, [string]$TokenPlain)
    # ResponseHeadersRead everywhere: the default buffers the body, and a server that answers HEAD with the whole ISO
    # overflows HttpClient's 2 GB buffer ("Cannot write more bytes to the buffer than the configured maximum")
    $head = $Client.SendAsync((New-ImageRequest -Uri $Uri -Method 'HEAD' -TokenPlain $TokenPlain), [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    $headLen = $null
    if ($head.IsSuccessStatusCode) { $headLen = $head.Content.Headers.ContentLength }
    $headStatus = [int]$head.StatusCode
    $head.Dispose()
    if ($null -ne $headLen) { return [long]$headLen }

    $req = New-ImageRequest -Uri $Uri -TokenPlain $TokenPlain
    [void]$req.Headers.TryAddWithoutValidation('Range', 'bytes=0-0')
    $resp = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    try {
        Test-ImageResponse -Response $resp -Uri $Uri
        $cr = $resp.Content.Headers.ContentRange
        if ([int]$resp.StatusCode -eq 206 -and $null -ne $cr -and $cr.HasLength) { return [long]$cr.Length }
        if ($resp.IsSuccessStatusCode -and $null -ne $resp.Content.Headers.ContentLength -and [int]$resp.StatusCode -eq 200) { return [long]$resp.Content.Headers.ContentLength }
        throw "Cannot determine the image size from $(Get-SafeUrl $Uri) (HEAD: HTTP $headStatus, ranged GET: HTTP $([int]$resp.StatusCode)). Is the link expired?"
    }
    finally { $resp.Dispose() }
}

function Save-ImageFile {
    <# Downloads $Uri to $Part, resuming from its current length. Retries; returns when the part has ExpectedSize bytes. #>
    param(
        [Parameter(Mandatory = $true)]$Client,
        [Parameter(Mandatory = $true)][uri]$Uri,
        [Parameter(Mandatory = $true)][string]$Part,
        [Parameter(Mandatory = $true)][long]$ExpectedSize,
        [string]$TokenPlain,
        [int]$MaxAttempts = 10,
        [int]$RetryDelaySeconds = 10
    )
    $lastError = $null
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $resp = $null; $stream = $null; $fs = $null
        try {
            $have = 0L
            if (Test-Path -LiteralPath $Part) { $have = (Get-Item -LiteralPath $Part).Length }
            if ($have -gt $ExpectedSize) { Remove-Item -LiteralPath $Part -Force; $have = 0L }
            if ($have -eq $ExpectedSize) { return }

            $req = New-ImageRequest -Uri $Uri -TokenPlain $TokenPlain -RangeFrom $have
            $resp = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            Test-ImageResponse -Response $resp -Uri $Uri
            $code = [int]$resp.StatusCode
            if ($code -eq 416) { Remove-Item -LiteralPath $Part -Force -ErrorAction SilentlyContinue; throw 'Server rejected the resume offset (HTTP 416); starting over.' }
            if (-not $resp.IsSuccessStatusCode) { throw "HTTP $code from $(Get-SafeUrl $Uri)" }

            $mode = [System.IO.FileMode]::Append
            if ($code -eq 206) {
                $cr = $resp.Content.Headers.ContentRange
                if ($null -eq $cr -or $cr.From -ne $have) { Remove-Item -LiteralPath $Part -Force -ErrorAction SilentlyContinue; throw 'Server answered a different range than requested; starting over.' }
            }
            else {
                # 200: the server ignored the Range header (or this is the first request): write from the start
                $mode = [System.IO.FileMode]::Create
                $have = 0L
            }
            $len = $resp.Content.Headers.ContentLength
            if ($null -ne $len -and ($have + $len) -ne $ExpectedSize) {
                throw (New-FatalError "Server offers $($have + $len) bytes but the manifest/pin says $ExpectedSize. The image on the server changed: re-import it or update the pin.")
            }

            Write-Host ("download attempt {0}/{1}: {2} of {3} MB present" -f $attempt, $MaxAttempts, [math]::Round($have / 1MB), [math]::Round($ExpectedSize / 1MB))
            $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $fs = New-Object System.IO.FileStream($Part, $mode, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $buf = New-Object byte[] (4MB)
            $total = $have
            $nextReport = [math]::Min($ExpectedSize, $have + [long]($ExpectedSize / 10))
            while (($n = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
                $fs.Write($buf, 0, $n)
                $total += $n
                if ($total -ge $nextReport -and $total -lt $ExpectedSize) {
                    Write-Host ("  {0}%  ({1} MB)" -f [math]::Floor(100 * $total / $ExpectedSize), [math]::Round($total / 1MB))
                    $nextReport = $total + [long]($ExpectedSize / 10)
                }
            }
            $fs.Flush(); $fs.Dispose(); $fs = $null
            if ((Get-Item -LiteralPath $Part).Length -eq $ExpectedSize) { return }
            throw "Transfer ended early ($((Get-Item -LiteralPath $Part).Length) of $ExpectedSize bytes)."
        }
        catch {
            if ($_.Exception.Data['fatal']) { throw }
            $lastError = $_.Exception.Message
            Write-Host "download attempt $attempt failed: $lastError"
            if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds $RetryDelaySeconds }
        }
        finally {
            if ($fs) { $fs.Dispose() }
            if ($stream) { $stream.Dispose() }
            if ($resp) { $resp.Dispose() }
        }
    }
    throw "Download failed after $MaxAttempts attempts. Last error: $lastError"
}

#endregion

#region ---- main ------------------------------------------------------------------------

$client = $null
$tokenPlain = $null
try {
    $uri = Test-ImageUrl -Value $Url
    if ($Token) { $tokenPlain = ConvertFrom-SecureStringPlain $Token }
    elseif ($env:FWFLASH_IMAGE_TOKEN) { $tokenPlain = $env:FWFLASH_IMAGE_TOKEN.Trim() }
    if ($tokenPlain) { Assert-BearerToken -Value $tokenPlain }

    Write-Host "Get-FwFlashIso $script:ToolVersion  source=$(Get-SafeUrl $uri)  token=$(if ($tokenPlain) { 'yes' } else { 'no' })"
    $client = New-ImageHttpClient

    # ---- expected hash and size -----------------------------------------------------------
    $manifest = Get-ImageManifest -Client $client -Uri $uri -TokenPlain $tokenPlain -MinBytes $MinSizeBytes
    $expectedSha = $null
    if ($Sha256) {
        $expectedSha = $Sha256.ToUpperInvariant()
        if ($manifest -and $manifest.Sha256 -ne $expectedSha) {
            throw "The image on the server (manifest sha256 $($manifest.Sha256)) is not the pinned one ($expectedSha). It was probably re-imported: update the pin, or remove -Sha256 to use the manifest."
        }
    }
    elseif ($manifest) { $expectedSha = $manifest.Sha256; Write-Host "Expected SHA256 from the server manifest (pin it with -Sha256 for a stricter check): $expectedSha" }
    else { throw "No -Sha256 given and the server has no manifest ($(Get-SafeUrl (Get-ManifestUri $uri))). Give -Sha256." }

    $size = 0L
    if ($manifest) { $size = $manifest.Size }
    else {
        # no manifest: ask the server for the size
        $size = Get-ImageSize -Client $client -Uri $uri -TokenPlain $tokenPlain
    }
    if ($size -lt $MinSizeBytes) { throw "The image is only $size bytes: this is not a Windows ISO (wrong URL?)." }

    $final = Join-Path $OutputDir (Get-CachedFileName -Sha256 $expectedSha)
    $part = $final + '.part'
    Write-Host ("Image: {0} GB  sha256 {1}" -f [math]::Round($size / 1GB, 2), $expectedSha)

    # ---- cache hit -------------------------------------------------------------------------
    if ((Test-Path -LiteralPath $final -PathType Leaf) -and -not $Force) {
        Write-Host "Found $final - verifying ..."
        if ((Get-Sha256Hex -Path $final) -eq $expectedSha) { Write-Host 'Cached copy verified; nothing to download.'; $final; return }
        Write-Warning 'The cached file does not match; downloading again.'
        if ($PSCmdlet.ShouldProcess($final, 'Delete corrupt cached ISO')) { Remove-Item -LiteralPath $final -Force -WhatIf:$false }
    }

    if (-not $PSCmdlet.ShouldProcess($final, "Download $([math]::Round($size / 1GB, 2)) GB from $(Get-SafeUrl $uri)")) { return }

    [void](New-Item -ItemType Directory -Path $OutputDir -Force -WhatIf:$false)
    if ($Force -and (Test-Path -LiteralPath $part)) { Remove-Item -LiteralPath $part -Force -WhatIf:$false }
    try {
        $have = 0L
        if (Test-Path -LiteralPath $part) { $have = (Get-Item -LiteralPath $part).Length }
        $root = [System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $OutputDir).ProviderPath)
        $free = $null
        try { $free = (New-Object System.IO.DriveInfo($root)).AvailableFreeSpace } catch { }
        if ($null -ne $free -and $free -lt ($size - $have + 1GB)) {
            throw "Not enough free space on ${root}: need $([math]::Round(($size - $have + 1GB) / 1GB, 1)) GB, have $([math]::Round($free / 1GB, 1)) GB."
        }
    }
    catch { if ($_.Exception.Message -like 'Not enough free space*') { throw } }

    Save-ImageFile -Client $client -Uri $uri -Part $part -ExpectedSize $size -TokenPlain $tokenPlain -MaxAttempts $MaxAttempts -RetryDelaySeconds $RetryDelaySeconds

    Write-Host 'Verifying SHA256 ...'
    $got = Get-Sha256Hex -Path $part
    if ($got -ne $expectedSha) {
        Remove-Item -LiteralPath $part -Force -WhatIf:$false
        throw "SHA256 mismatch: got $got, expected $expectedSha. The partial file was deleted."
    }
    Move-Item -LiteralPath $part -Destination $final -Force -WhatIf:$false
    Write-Host "ISO ready: $final"
    $final
}
catch {
    $msg = $_.Exception.Message
    if ($tokenPlain) { $msg = $msg.Replace($tokenPlain, '********') }
    throw $msg      # plain text: the original exception (with URLs) is never printed
}
finally {
    if ($client) { $client.Dispose() }
}

#endregion
