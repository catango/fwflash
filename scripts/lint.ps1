# PSScriptAnalyzer with the CI settings (product code strict, tests without the fixture-only rules).
# Used by `mise run lint`.
Import-Module PSScriptAnalyzer
$root = Join-Path $PSScriptRoot '..'
$settings = Join-Path $root 'PSScriptAnalyzerSettings.psd1'
$skip = 'PSAvoidUsingConvertToSecureStringWithPlainText', 'PSAvoidUsingInvokeExpression', 'PSAvoidUsingPlainTextForPassword'
$r = @(Invoke-ScriptAnalyzer -Path $root -Recurse -Settings $settings |
       Where-Object { $_.ScriptPath -notmatch '[\\/](tests|\.psmodules|node_modules)[\\/]' })
$r += @(Invoke-ScriptAnalyzer -Path (Join-Path $root 'tests') -Recurse -Settings $settings -ExcludeRule $skip)
$r | Format-Table Severity, RuleName, ScriptName, Line, Message -AutoSize -Wrap | Out-String -Width 200 | Write-Host
if ($r.Count -gt 0) { exit 1 }
Write-Host 'PSScriptAnalyzer: clean'
