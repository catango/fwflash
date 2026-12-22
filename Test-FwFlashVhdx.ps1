<#
.SYNOPSIS
    Optional Hyper-V integration test: builds a VHDX with New-FwFlashStick.ps1, boots it in a
    Generation 2 VM and checks the unattended configuration through PowerShell Direct.

.DESCRIPTION
    1. Builds a VHDX from the ISO (the real builder, VHDX path).
    2. Creates a Gen2 VM (Secure Boot template MicrosoftWindows, 4 GB RAM, Default Switch or the
       switch you name) and boots it.
    3. Waits up to -TimeoutMinutes (default 30) for C:\Setup\ip.txt via PowerShell Direct.
    4. Asserts: RDP enabled with NLA, RDP firewall RemoteAddress = LocalSubnet + 100.64.0.0/10,
       Windows Update blocked (NoAutoUpdate=1, UsoSvc disabled, wuauserv not running), hibernate off, startup task present, Tailscale installed when a key
       was given. Prints a PASS/FAIL table; exit code 1 if anything failed.
    5. Removes the VM and the VHDX unless -KeepVm.

    If Hyper-V is not available the test is SKIPPED (exit code 0). It needs an elevated shell.
    The test password is generated randomly (it deliberately contains XML-special characters to
    exercise escaping) and is never printed.

.PARAMETER IsoPath
    Windows ISO.
.PARAMETER Edition
    Image name (default 'Windows 11 Pro').
.PARAMETER WorkDir
    Folder for the VHDX (default %TEMP%\fwflash-vhdx-test). Needs the VHDX size free.
.PARAMETER SwitchName
    Virtual switch to attach (default 'Default Switch').
.PARAMETER AdminPassword
    Optional SecureString for the guest admin 'fwadmin'. Without it a random password is used
    (and not recorded), so pass one together with -KeepVm if you want to log in to the VM.
.PARAMETER TailscaleAuthKey
    Optional. Together with -TailscaleMsiPath, Tailscale is installed and asserted.
.PARAMETER TailscaleMsiPath
    Tailscale MSI (required with -TailscaleAuthKey).
.PARAMETER TimeoutMinutes
    How long to wait for C:\Setup\ip.txt (default 30).
.PARAMETER ExistingVhdx
    Use this already built VHDX (built by New-FwFlashStick.ps1 with the SAME -AdminPassword) instead of
    building one; it is not deleted afterwards. The first boot modifies it, so verify it offline first
    (Test-FwFlashImage.ps1).
.PARAMETER KeepVm
    Keep the VM and VHDX after the test (for debugging).
.EXAMPLE
    .\Test-FwFlashVhdx.ps1 -IsoPath D:\Win11.iso
.NOTES
    Requires Windows 10/11 Pro with the Hyper-V feature, elevated PowerShell 5.1+.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'Throw-away random test password for a throw-away VM')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'AdminPassword', Justification = 'Declared [object] only to give a friendly error for plain strings; ValidateScript enforces SecureString')]
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$IsoPath,
    [string]$Edition = 'Windows 11 Pro',
    [string]$WorkDir = (Join-Path ([System.IO.Path]::GetTempPath()) 'fwflash-vhdx-test'),
    [string]$SwitchName = 'Default Switch',
    [ValidateScript({ if ($_ -is [securestring]) { $true } else { throw "-AdminPassword must be a SecureString, not a plain string. Use: `$secret = Read-Host -AsSecureString 'AdminPassword'  (or ConvertTo-SecureString `$text -AsPlainText -Force)" } })]
    [object]$AdminPassword,
    [ValidateScript({ if ($_ -is [securestring]) { $true } else { throw "-TailscaleAuthKey must be a SecureString, not a plain string. Use: `$secret = Read-Host -AsSecureString 'TailscaleAuthKey'  (or ConvertTo-SecureString `$text -AsPlainText -Force)" } })]
    [object]$TailscaleAuthKey,
    [string]$TailscaleMsiPath,
    [ValidateRange(5, 240)][int]$TimeoutMinutes = 30,
    [string]$ExistingVhdx,
    [switch]$KeepVm
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Skip([string]$Reason) {
    Write-Host "SKIPPED: $Reason" -ForegroundColor Yellow
    exit 0
}

# ---- prerequisites: skip gracefully when Hyper-V is missing ------------------------------
if ($env:OS -ne 'Windows_NT') { Write-Skip 'not running on Windows.' }
if (-not (Get-Command New-VM -ErrorAction SilentlyContinue)) { Write-Skip 'Hyper-V PowerShell module not installed.' }
try {
    $feature = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -ErrorAction Stop
    if ($feature.State -ne 'Enabled') { Write-Skip 'Hyper-V feature is not enabled.' }
}
catch { Write-Skip "cannot determine Hyper-V state ($($_.Exception.Message))." }
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run from an elevated PowerShell.' }
if ($TailscaleAuthKey -and -not $TailscaleMsiPath) { throw '-TailscaleAuthKey needs -TailscaleMsiPath.' }
if (-not (Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue)) {
    Write-Skip "virtual switch '$SwitchName' not found (pass -SwitchName)."
}

$builder = Join-Path $PSScriptRoot 'New-FwFlashStick.ps1'
$stamp   = Get-Date -Format 'yyyyMMdd-HHmmss'
$vmName  = "fwflash-test-$stamp"
$vhdx    = Join-Path $WorkDir "$vmName.vhdx"
if ($ExistingVhdx) {
    if (-not $AdminPassword) { throw '-ExistingVhdx needs the -AdminPassword that image was built with.' }
    $vhdx = (Resolve-Path -LiteralPath $ExistingVhdx).ProviderPath
}
$adminUser = 'fwadmin'

# Random password containing XML/PowerShell-special characters on purpose.
if ($AdminPassword) {
    $securePw = $AdminPassword
    $plainPw = (New-Object System.Net.NetworkCredential('', $AdminPassword)).Password
}
else {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] 12; $rng.GetBytes($bytes)
    $plainPw = 'Aa1<&>' + (([Convert]::ToBase64String($bytes)) -replace '[^A-Za-z0-9]', 'x')
    $securePw = ConvertTo-SecureString $plainPw -AsPlainText -Force
}
$cred = New-Object System.Management.Automation.PSCredential($adminUser, $securePw)

$results = New-Object System.Collections.Generic.List[object]
function Add-Result([string]$Name, [bool]$Ok, [string]$Detail) {
    $results.Add([pscustomobject]@{ Check = $Name; Result = $(if ($Ok) { 'PASS' } else { 'FAIL' }); Detail = $Detail })
}

try {
    [void](New-Item -ItemType Directory -Path $WorkDir -Force)

    # ---- 1. build the VHDX with the real tool ----------------------------------------------
    if ($ExistingVhdx) { Write-Host "Using existing VHDX $vhdx" }
    else {
        Write-Host "Building VHDX $vhdx ..."
        $buildArgs = @{ IsoPath = $IsoPath; Edition = $Edition; VhdxPath = $vhdx; AdminUser = $adminUser
                        AdminPassword = $securePw; Confirm = $false }
        if ($TailscaleAuthKey) { $buildArgs.TailscaleAuthKey = $TailscaleAuthKey; $buildArgs.TailscaleMsiPath = $TailscaleMsiPath }
        & $builder @buildArgs
    }

    # ---- 2. VM -----------------------------------------------------------------------------
    Write-Host "Creating VM $vmName ..."
    $null = New-VM -Name $vmName -Generation 2 -MemoryStartupBytes 4GB -VHDPath $vhdx -SwitchName $SwitchName
    Set-VM -Name $vmName -StaticMemory -ProcessorCount 2 -AutomaticCheckpointsEnabled $false -CheckpointType Disabled
    Set-VMFirmware -VMName $vmName -EnableSecureBoot On -SecureBootTemplate 'MicrosoftWindows'
    Set-VMFirmware -VMName $vmName -FirstBootDevice (Get-VMHardDiskDrive -VMName $vmName)
    Start-VM -Name $vmName

    # ---- 3. wait for C:\Setup\ip.txt through PowerShell Direct ----------------------------
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $ready = $false
    Write-Host "Waiting up to $TimeoutMinutes min for C:\Setup\ip.txt ..."
    while ((Get-Date) -lt $deadline -and -not $ready) {
        Start-Sleep -Seconds 20
        try {
            $ready = [bool](Invoke-Command -VMName $vmName -Credential $cred -ErrorAction Stop -ScriptBlock { Test-Path 'C:\Setup\ip.txt' })
        }
        catch { Write-Host ("  {0:HH:mm:ss} guest not ready yet (VM state: {1})" -f (Get-Date), (Get-VM -Name $vmName).State) }
    }
    Add-Result 'C:\Setup\ip.txt appears within timeout' $ready "timeout $TimeoutMinutes min"
    if (-not $ready) { throw 'ip.txt did not appear - see results below.' }

    # ---- 4. assertions inside the guest -----------------------------------------------------
    $withTs = [bool]$TailscaleAuthKey
    $g = Invoke-Command -VMName $vmName -Credential $cred -ErrorAction Stop -ArgumentList $withTs -ScriptBlock {
        param($WithTailscale)
        $ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
        $rules = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction SilentlyContinue)
        $addr = @($rules | ForEach-Object { , @((Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $_).RemoteAddress) })
        $wu = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
        $uso = Get-Service -Name UsoSvc -ErrorAction SilentlyContinue
        $au = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ErrorAction SilentlyContinue
        $task = Get-ScheduledTask -TaskName 'FwFlash-Startup' -ErrorAction SilentlyContinue
        [pscustomobject]@{
            Deny        = (Get-ItemProperty $ts).fDenyTSConnections
            Nla         = (Get-ItemProperty "$ts\WinStations\RDP-Tcp").UserAuthentication
            RuleCount   = $rules.Count
            Enabled     = @($rules | Where-Object { $_.Enabled -eq 'True' }).Count
            Addresses   = $addr
            WuStart     = $(if ($wu) { [string]$wu.StartType } else { 'missing' })
            WuStatus    = $(if ($wu) { [string]$wu.Status } else { 'missing' })
            UsoStart    = $(if ($uso) { [string]$uso.StartType } else { 'missing' })
            NoAutoUpdate = $(if ($au -and $au.PSObject.Properties['NoAutoUpdate']) { $au.NoAutoUpdate } else { $null })
            HiberOff    = ((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power').HibernateEnabled -eq 0)
            HiberFile   = (Test-Path 'C:\hiberfil.sys')
            TaskFound   = [bool]$task
            TaskTrigger = $(if ($task) { @($task.Triggers | ForEach-Object { $_.CimClass.CimClassName }) -join ',' } else { '' })
            TaskUser    = $(if ($task) { [string]$task.Principal.UserId } else { '' })
            TsInstalled = (Test-Path (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'))
            TsService   = [bool](Get-Service -Name Tailscale -ErrorAction SilentlyContinue)
            IpTxt       = (Get-Content 'C:\Setup\ip.txt' -Raw)
            Done        = (Test-Path 'C:\Setup\firstlogon.done')
            Disks       = @(Get-Disk | ForEach-Object { '{0}:{1}:{2}' -f $_.Number, $_.BusType, $(if ($_.IsOffline) { 'offline' } else { 'online' }) })
        }
    }
    Add-Result 'first-logon script completed' $g.Done 'C:\Setup\firstlogon.done'
    Add-Result 'RDP enabled' ($g.Deny -eq 0) "fDenyTSConnections=$($g.Deny)"
    Add-Result 'NLA required' ($g.Nla -eq 1) "UserAuthentication=$($g.Nla)"
    Add-Result 'RDP firewall rules present and enabled' ($g.RuleCount -gt 0 -and $g.Enabled -eq $g.RuleCount) "$($g.Enabled)/$($g.RuleCount) enabled"
    # Windows reports 100.64.0.0/10 as 100.64.0.0/255.192.0.0 - accept both spellings.
    $okAddr = $g.RuleCount -gt 0
    foreach ($a in $g.Addresses) {
        $flat = @($a)
        if (-not ($flat -contains 'LocalSubnet') -or -not (($flat -contains '100.64.0.0/10') -or ($flat -contains '100.64.0.0/255.192.0.0')) -or $flat.Count -ne 2) { $okAddr = $false }
    }
    Add-Result 'RDP firewall RemoteAddress = LocalSubnet + 100.64.0.0/10' $okAddr (($g.Addresses | ForEach-Object { @($_) -join '+' }) -join ' | ')
    # Windows' update-health service (WaaSMedicSvc) puts wuauserv back to Manual, so its start type proves nothing.
    # What keeps updates (and update reboots) away is the policy NoAutoUpdate=1 plus UsoSvc disabled; wuauserv may
    # stay Manual but must not be running.
    Add-Result 'Windows Update blocked (NoAutoUpdate=1, UsoSvc disabled, wuauserv not running)' ($g.NoAutoUpdate -eq 1 -and $g.UsoStart -in @('Disabled', 'missing') -and $g.WuStatus -ne 'Running') "NoAutoUpdate=$($g.NoAutoUpdate) UsoSvc=$($g.UsoStart) wuauserv=$($g.WuStart)/$($g.WuStatus)"
    Add-Result 'hibernate off' ($g.HiberOff -and -not $g.HiberFile) "HibernateEnabled=0:$($g.HiberOff) hiberfil.sys:$($g.HiberFile)"
    Add-Result 'startup task present (boot trigger, SYSTEM)' ($g.TaskFound -and $g.TaskTrigger -match 'BootTrigger' -and $g.TaskUser -match 'SYSTEM') "$($g.TaskTrigger) / $($g.TaskUser)"
    if ($withTs) { Add-Result 'Tailscale installed' ($g.TsInstalled -and $g.TsService) "exe=$($g.TsInstalled) service=$($g.TsService)" }
    Write-Host "`n--- guest ip.txt ---`n$($g.IpTxt)`n--- guest disks: $($g.Disks -join ', ') ---"
}
catch {
    Add-Result 'test run' $false (($_.Exception.Message) -replace [regex]::Escape($plainPw), '********')
}
finally {
    if (-not $KeepVm) {
        if (Get-VM -Name $vmName -ErrorAction SilentlyContinue) {
            Stop-VM -Name $vmName -TurnOff -Force -ErrorAction SilentlyContinue
            Remove-VM -Name $vmName -Force -ErrorAction SilentlyContinue
        }
        if (-not $ExistingVhdx -and (Test-Path -LiteralPath $vhdx)) {
            try { Dismount-DiskImage -ImagePath $vhdx -ErrorAction SilentlyContinue | Out-Null } catch { }
            Remove-Item -LiteralPath $vhdx -Force -ErrorAction SilentlyContinue
        }
    }
    else { Write-Host "VM '$vmName' and '$vhdx' kept (-KeepVm). Log in as $adminUser with the password you passed (a random one is not recorded)." }
}

$results | Format-Table -AutoSize -Wrap | Out-String | Write-Host
if ($env:GITHUB_STEP_SUMMARY) {
    $md = New-Object System.Text.StringBuilder
    [void]$md.AppendLine('### Hyper-V boot test')
    [void]$md.AppendLine('| Check | Result | Detail |'); [void]$md.AppendLine('|---|---|---|')
    foreach ($r in $results) { [void]$md.AppendLine(('| {0} | {1} | {2} |' -f $r.Check, $r.Result, (([string]$r.Detail) -replace '\|', '/'))) }
    [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, $md.ToString())
}
$failed = @($results | Where-Object Result -eq 'FAIL').Count
if ($failed -gt 0) { Write-Host "$failed check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
exit 0
