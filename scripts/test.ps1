# Runs the Pester suite (same settings as CI). Used by `mise run test`.
Import-Module Pester -RequiredVersion 5.7.1
$c = New-PesterConfiguration
$c.Run.Path = Join-Path $PSScriptRoot '..' 'tests'
$c.Run.Exit = $true
$c.Output.Verbosity = 'Normal'
Invoke-Pester -Configuration $c
