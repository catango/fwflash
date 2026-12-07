# Shared helpers for the Pester tests (dot-sourced from BeforeAll blocks).
# New-FwFlashStick.ps1 is a script with mandatory parameters, so it cannot simply be
# dot-sourced. Instead its top-level function definitions and variable assignments are
# extracted with the PowerShell parser and evaluated in the test scope.

$script:RepoRoot = Split-Path -Parent $PSScriptRoot

function Get-FwFlashScriptPath { Join-Path $script:RepoRoot 'New-FwFlashStick.ps1' }

function Get-FwFlashLibrarySource {
    param([string]$Path = (Get-FwFlashScriptPath))
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors) { throw "Parse error in ${Path}: $($errors[0].Message)" }
    $parts = foreach ($st in $ast.EndBlock.Statements) {
        if ($st -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
            $st -is [System.Management.Automation.Language.AssignmentStatementAst]) { $st.Extent.Text }
    }
    return ($parts -join [Environment]::NewLine)
}

# Storage / DISM cmdlets do not exist off Windows; define inert stubs (with the parameters the
# builder uses, so Mock -ParameterFilter works) so that Pester can Mock them. On Windows the real
# cmdlets are kept and mocked as they are.
function Initialize-FwFlashStub {
    $sig = [ordered]@{
        'Get-Disk'                   = 'Number,UniqueId'
        'Get-Partition'              = 'DiskNumber,DriveLetter'
        'Clear-Disk'                 = 'Number,[switch]RemoveData,[switch]RemoveOEM'
        'Initialize-Disk'            = 'Number,PartitionStyle'
        'New-Partition'              = 'DiskNumber,Size,GptType,DriveLetter,[switch]UseMaximumSize'
        'Format-Volume'              = 'Partition,FileSystem,NewFileSystemLabel'
        'Set-Disk'                   = 'Number,IsOffline,IsReadOnly'
        'Mount-DiskImage'            = 'ImagePath,StorageType,Access,[switch]PassThru'
        'Dismount-DiskImage'         = 'ImagePath'
        'Get-DiskImage'              = 'ImagePath,@InputObject'
        'Get-Volume'                 = 'DriveLetter,@InputObject'
        'Get-WindowsImage'           = 'ImagePath,Index'
        'Expand-WindowsImage'        = 'ImagePath,Index,ApplyPath'
        'Get-CimInstance'            = 'ClassName'
        'Get-AuthenticodeSignature'  = 'LiteralPath'
        'Write-VolumeCache'          = 'DriveLetter'
        'New-VHD'                    = 'Path,SizeBytes,[switch]Dynamic'
        'Remove-PartitionAccessPath' = 'AccessPath,@InputObject'
        'Remove-Partition'           = 'DiskNumber,PartitionNumber'
    }
    foreach ($name in $sig.Keys) {
        if (Get-Command $name -ErrorAction SilentlyContinue) { continue }
        $params = foreach ($p in $sig[$name].Split(',')) {
            if ($p.StartsWith('[switch]')) { '[switch]$' + $p.Substring(8) }
            elseif ($p.StartsWith('@'))    { '[Parameter(ValueFromPipeline)]$' + $p.Substring(1) }
            else                           { '$' + $p }
        }
        $body = [scriptblock]::Create('[CmdletBinding(SupportsShouldProcess)] param(' + ($params -join ', ') + ')')
        Set-Item -Path "function:global:$name" -Value $body
    }
}

# Copy of the builder with the single Test-Prerequisite call removed, so the control flow can be
# exercised with mocks on any OS (the real check needs Windows + elevation). The templates
# folder is resolved relative to the copy, so the repo's templates are copied alongside.
function New-PatchedBuilderCopy {
    param([Parameter(Mandatory = $true)][string]$Directory)
    $src = Get-Content -LiteralPath (Get-FwFlashScriptPath) -Raw
    $pattern = '(?m)^    Test-Prerequisite\r?$'
    if ([regex]::Matches($src, $pattern).Count -ne 1) { throw 'Expected exactly one Test-Prerequisite call line.' }
    $patched = [regex]::Replace($src, $pattern, '    # Test-Prerequisite (disabled in tests)')
    $null = New-Item -ItemType Directory -Path $Directory -Force
    Copy-Item -Path (Join-Path $script:RepoRoot 'templates') -Destination $Directory -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'Get-FwFlashIso.ps1') -Destination $Directory -Force
    $dest = Join-Path $Directory 'New-FwFlashStick.ps1'
    Set-Content -LiteralPath $dest -Value $patched -Encoding UTF8
    return $dest
}

# ---- local image server (HttpListener in a background runspace) --------------------------
# Serves one file at /<Name> and an optional manifest at /<Name>.json, with bearer-token check and HTTP Range
# support, so Get-FwFlashIso.ps1 can be tested end to end without a network. Options:
#   -DropFirstAfter N  the first body transfer is cut after N bytes (connection aborted) -> exercises resume
#   -IgnoreRange       always answers 200 with the full body (server without Range support)
function Start-TestImageServer {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$Name = 'windows.iso',
        [string]$Token,
        [string]$ManifestJson,
        [long]$DropFirstAfter = 0,
        [switch]$IgnoreRange,
        [int]$ManifestStatus = 0,
        [switch]$RejectHead
    )
    $state = [hashtable]::Synchronized(@{ Ready = $false; Error = $null; Requests = 0; RangeHeaders = (New-Object System.Collections.ArrayList) })
    $ps = [powershell]::Create()
    $null = $ps.AddScript({
        param($file, $name, $token, $manifest, $drop, $ignoreRange, $manifestStatus, $rejectHead, $state)
        $listener = $null
        try {
            for ($try = 0; $try -lt 20 -and -not $listener; $try++) {
                $port = Get-Random -Minimum 20000 -Maximum 60000
                $l = New-Object System.Net.HttpListener
                $l.Prefixes.Add("http://localhost:$port/")
                try { $l.Start(); $listener = $l; $state.Port = $port } catch { $l.Close() }
            }
            if (-not $listener) { throw 'no free port' }
            $state.Listener = $listener
            $state.Ready = $true
            $bytes = [System.IO.File]::ReadAllBytes($file)
            while ($listener.IsListening) {
                $ctx = $listener.GetContext()
                $req = $ctx.Request; $res = $ctx.Response
                try {
                    $state.Requests++
                    $res.KeepAlive = $false      # no lingering connections: HttpListener.Stop() on Windows waits for them
                    $path = $req.Url.AbsolutePath
                    if ($token -and $req.Headers['Authorization'] -ne "Bearer $token") { $res.StatusCode = 401; $res.ContentLength64 = 0; $res.Close(); continue }
                    if ($path -eq "/$name.json" -and $manifestStatus) { $res.StatusCode = $manifestStatus; $res.ContentLength64 = 0; $res.Close(); continue }
                    if ($path -eq "/$name" -and $rejectHead -and $req.HttpMethod -eq 'HEAD') { $res.StatusCode = 403; $res.ContentLength64 = 0; $res.Close(); continue }
                    if ($path -eq "/$name.json" -and $manifest) {
                        $b = [System.Text.Encoding]::UTF8.GetBytes($manifest)
                        $res.ContentType = 'application/json'; $res.ContentLength64 = $b.Length
                        $res.OutputStream.Write($b, 0, $b.Length); $res.Close(); continue
                    }
                    if ($path -ne "/$name") { $res.StatusCode = 404; $res.ContentLength64 = 0; $res.Close(); continue }
                    $start = 0L
                    $rh = $req.Headers['Range']
                    if ($rh) { [void]$state.RangeHeaders.Add($rh) }
                    $end = $bytes.Length - 1; $ranged = $false
                    if ($rh -and -not $ignoreRange -and $rh -match '^bytes=(\d+)-(\d*)$') { $start = [long]$Matches[1]; $ranged = $true; if ($Matches[2]) { $end = [math]::Min([long]$Matches[2], $bytes.Length - 1) } }
                    if ($start -ge $bytes.Length) { $res.StatusCode = 416; $res.ContentLength64 = 0; $res.Close(); continue }
                    $count = $end - $start + 1
                    if ($ranged) {
                        $res.StatusCode = 206
                        $res.AddHeader('Content-Range', "bytes $start-$end/$($bytes.Length)")
                    }
                    $res.ContentLength64 = $count
                    if ($req.HttpMethod -eq 'HEAD') { $res.Close(); continue }
                    if ($drop -gt 0 -and -not $state.Dropped) {
                        $state.Dropped = $true
                        $res.OutputStream.Write($bytes, [int]$start, [int][math]::Min($drop, $count))
                        $res.OutputStream.Flush()
                        $res.Abort(); continue
                    }
                    $res.OutputStream.Write($bytes, [int]$start, [int]$count)
                    $res.Close()
                }
                catch { try { $res.Abort() } catch { } }
            }
        }
        catch { if (-not $state.Ready) { $state.Error = $_.Exception.Message } }
    }).AddArgument($FilePath).AddArgument($Name).AddArgument($Token).AddArgument($ManifestJson).AddArgument($DropFirstAfter).AddArgument([bool]$IgnoreRange).AddArgument($ManifestStatus).AddArgument([bool]$RejectHead).AddArgument($state)
    $handle = $ps.BeginInvoke()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $state.Ready -and -not $state.Error -and $sw.Elapsed.TotalSeconds -lt 15) { Start-Sleep -Milliseconds 50 }
    if (-not $state.Ready) { throw "test image server did not start: $($state.Error)" }
    return [pscustomobject]@{ Url = "http://localhost:$($state.Port)/$Name"; State = $state; PowerShell = $ps; Handle = $handle }
}

function Stop-TestImageServer {
    param($Server)
    if (-not $Server) { return }
    # Abort() drops pending requests at once (Stop() waits for them and hung the pwsh-on-Windows CI job for hours);
    # BeginStop() with a timeout so a stuck server thread can never block the test run.
    try { $Server.State.Listener.Abort() } catch { }
    try {
        $stop = $Server.PowerShell.BeginStop($null, $null)
        [void]$stop.AsyncWaitHandle.WaitOne(5000)
    } catch { }
}
