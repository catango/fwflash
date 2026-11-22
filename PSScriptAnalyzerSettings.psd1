# Used by CI (.github/workflows/ci.yml) and runnable locally:
#   Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
@{
    Severity     = @('Error', 'Warning')
    IncludeRules = @(
        'PSUseCompatibleSyntax'          # parses as Windows PowerShell 5.1
        'PSAvoidUsingPlainTextForPassword'
        'PSAvoidUsingConvertToSecureStringWithPlainText'
        'PSUseDeclaredVarsMoreThanAssignments'
        'PSAvoidUsingInvokeExpression'
        'PSPossibleIncorrectComparisonWithNull'
        'PSAvoidDefaultValueSwitchParameter'
        'PSUseApprovedVerbs'
        'PSAvoidAssignmentToAutomaticVariable'
        'PSReservedCmdletChar'
        'PSMisleadingBacktick'
    )
    Rules        = @{
        PSUseCompatibleSyntax = @{ Enable = $true; TargetVersions = @('5.1') }
    }
}
