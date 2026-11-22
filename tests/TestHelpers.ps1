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

# Storage / DISM cmdlets do not exist off Windows; define inert stubs so Pester can Mock them.
function Initialize-FwFlashStub {
    $stubs = 'Get-Disk', 'Get-Partition', 'Clear-Disk', 'Initialize-Disk', 'New-Partition', 'Format-Volume',
             'Set-Partition', 'Add-PartitionAccessPath', 'Remove-PartitionAccessPath', 'Mount-DiskImage',
             'Dismount-DiskImage', 'Get-DiskImage', 'Get-Volume', 'Get-WindowsImage', 'Expand-WindowsImage',
             'Get-CimInstance', 'Set-Disk'
    foreach ($s in $stubs) {
        if (-not (Get-Command $s -ErrorAction SilentlyContinue)) {
            Set-Item -Path "function:global:$s" -Value { param() }
        }
    }
}
