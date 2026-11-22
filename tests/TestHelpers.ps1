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
    $dest = Join-Path $Directory 'New-FwFlashStick.ps1'
    Set-Content -LiteralPath $dest -Value $patched -Encoding UTF8
    return $dest
}
