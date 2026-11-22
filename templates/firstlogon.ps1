<#
.SYNOPSIS
    First-logon configuration for the FWFLASH headless firmware-flash stick.

.DESCRIPTION
    TEMPLATE. New-FwFlashStick.ps1 replaces the placeholders in the configuration block below and writes
    the result to C:\Setup\firstlogon.ps1 on the stick. Do not edit values by hand
    in the rendered copy - re-run the builder (or -PostProcessOnly) instead.

    Runs once (unattend.xml FirstLogonCommands), as the auto-logged-on admin:
      * RDP on, NLA required, RDP firewall rules limited to LocalSubnet + Tailscale CGNAT
      * network profile Private, no sleep / hibernate / fast startup
      * Windows Update disabled
      * internal (NVMe) disks online
      * Wake-on-LAN (best effort)
      * Tailscale MSI install (silent) if C:\Setup\tailscale.msi is present
      * SYSTEM startup task (C:\Setup\startup.ps1) that, at every boot, onlines the
        internal disks, joins Tailscale if needed and writes C:\Setup\ip.txt

    SECURITY: the rendered copy of this file and C:\Setup\fwflash.config.json contain
    the Tailscale auth key in plaintext. Wipe the stick after use.

    Placeholders (names in double braces, used only in the configuration block below;
    the builder escapes each value for a PowerShell single-quoted string):
      TAILSCALE_AUTHKEY, TAILSCALE_HOSTNAME, NTFY_TOPIC
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- configuration
$TailscaleAuthKey  = '{{TAILSCALE_AUTHKEY}}'     # empty = do not join Tailscale
$TailscaleHostname = '{{TAILSCALE_HOSTNAME}}'
$NtfyTopic         = '{{NTFY_TOPIC}}'            # empty = no push notification
$AllowedRdpSources = @('LocalSubnet', '100.64.0.0/10')
$SetupDir          = 'C:\Setup'
$TailscaleMsi      = Join-Path $SetupDir 'tailscale.msi'
$RdpFirewallGroup  = '@FirewallAPI.dll,-28752'   # "Remote Desktop" (language independent)
$TaskName          = 'FwFlash-Startup'
# --------------------------------------------------------------------------------

$null = New-Item -ItemType Directory -Path $SetupDir -Force
$marker = Join-Path $SetupDir 'firstlogon.done'
if (Test-Path -LiteralPath $marker) { return }

# The transcript never contains the auth key: it is only ever passed to child
# processes from the startup script, which does not echo its arguments.
try { Start-Transcript -Path (Join-Path $SetupDir 'firstlogon.log') -Append | Out-Null } catch { }

function Invoke-Step {
    param([string]$Name, [scriptblock]$Action)
    try {
        & $Action
        Write-Output ("[ OK ] {0}" -f $Name)
    }
    catch {
        Write-Output ("[FAIL] {0}: {1}" -f $Name, $_.Exception.Message)
    }
}

# ---- RDP + NLA ------------------------------------------------------------------
Invoke-Step 'RDP enabled, NLA required' {
    $ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    Set-ItemProperty -Path $ts -Name fDenyTSConnections -Value 0 -Type DWord
    Set-ItemProperty -Path "$ts\WinStations\RDP-Tcp" -Name UserAuthentication -Value 1 -Type DWord
    Set-Service -Name TermService -StartupType Automatic
    if ((Get-Service TermService).Status -ne 'Running') { Start-Service TermService }
}

Invoke-Step 'RDP firewall rules limited to LAN + Tailscale' {
    # Every rule of the group (Domain/Private and Public variants, TCP and UDP) is
    # enabled and restricted, so the Tailscale adapter (usually "Public") is covered too.
    $rules = Get-NetFirewallRule -Group $RdpFirewallGroup
    if (-not $rules) { throw "no firewall rules found in group $RdpFirewallGroup" }
    $rules | Set-NetFirewallRule -Enabled True -Profile Any -RemoteAddress $AllowedRdpSources
}

# ---- Network profile ------------------------------------------------------------
Invoke-Step 'Network profile Private' {
    Get-NetConnectionProfile |
        Where-Object { $_.NetworkCategory -ne 'Private' } |
        Set-NetConnectionProfile -NetworkCategory Private
}

# ---- Power ----------------------------------------------------------------------
Invoke-Step 'No sleep / hibernate / fast startup' {
    & powercfg.exe /hibernate off
    foreach ($setting in 'standby-timeout-ac', 'standby-timeout-dc', 'hibernate-timeout-ac',
                         'hibernate-timeout-dc', 'monitor-timeout-ac', 'disk-timeout-ac') {
        & powercfg.exe /change $setting 0
    }
    $power = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
    Set-ItemProperty -Path $power -Name HiberbootEnabled -Value 0 -Type DWord
}

# ---- Windows Update -------------------------------------------------------------
Invoke-Step 'Windows Update blocked' {
    $pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
    $null = New-Item -Path $pol -Force
    Set-ItemProperty -Path $pol -Name NoAutoUpdate -Value 1 -Type DWord
    foreach ($svc in 'wuauserv', 'UsoSvc') {
        if (Get-Service -Name $svc -ErrorAction SilentlyContinue) {
            Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
            Set-Service -Name $svc -StartupType Disabled
        }
    }
}

# ---- Internal disks online ------------------------------------------------------
# NewDiskPolicy only affects disks that appear *after* the change; disks that are
# already present and offline (typical for a USB-booted Windows) are onlined explicitly.
# The same logic runs again from the startup task at every boot.
Invoke-Step 'Internal disks online' {
    Set-StorageSetting -NewDiskPolicy OnlineAll
    Get-Disk | Where-Object { $_.BusType -ne 'USB' -and -not $_.IsBoot -and -not $_.IsSystem } |
        ForEach-Object {
            if ($_.IsOffline)  { Set-Disk -Number $_.Number -IsOffline  $false }
            if ($_.IsReadOnly) { Set-Disk -Number $_.Number -IsReadOnly $false }
        }
}

# ---- Wake-on-LAN (best effort) --------------------------------------------------
Invoke-Step 'Wake-on-LAN (best effort)' {
    foreach ($nic in (Get-NetAdapter -Physical -ErrorAction SilentlyContinue)) {
        try { Set-NetAdapterPowerManagement -Name $nic.Name -WakeOnMagicPacket Enabled -ErrorAction Stop } catch { }
        foreach ($kw in '*WakeOnMagicPacket', 'S5WakeOnLan', '*S5WakeOnLan') {
            try {
                if (Get-NetAdapterAdvancedProperty -Name $nic.Name -RegistryKeyword $kw -ErrorAction SilentlyContinue) {
                    Set-NetAdapterAdvancedProperty -Name $nic.Name -RegistryKeyword $kw -RegistryValue 1 -ErrorAction Stop
                }
            } catch { }
        }
    }
}

# ---- Tailscale install ----------------------------------------------------------
if ($TailscaleAuthKey -ne '') {
    Invoke-Step 'Tailscale installed' {
        if (-not (Test-Path -LiteralPath $TailscaleMsi)) { throw "$TailscaleMsi not found - Tailscale not installed" }
        $msiArgs = @('/i', "`"$TailscaleMsi`"", '/qn', '/norestart',
                     '/L*v', "`"$(Join-Path $SetupDir 'tailscale-msi.log')`"",
                     'TS_UNATTENDEDMODE=always', 'TS_ALLOWINCOMINGCONNECTIONS=always',
                     'TS_INSTALLUPDATES=never', 'TS_NOLAUNCH=yes')
        $p = Start-Process -FilePath msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
        if ($p.ExitCode -notin 0, 3010) { throw "msiexec exit code $($p.ExitCode)" }
    }
}

# ---- Startup script + task ------------------------------------------------------
# Values for the startup script live in a config file (ACL: SYSTEM + Administrators).
Invoke-Step 'Startup config written' {
    $cfgPath = Join-Path $SetupDir 'fwflash.config.json'
    [pscustomobject]@{
        TailscaleAuthKey  = $TailscaleAuthKey
        TailscaleHostname = $TailscaleHostname
        NtfyTopic         = $NtfyTopic
    } | ConvertTo-Json | Set-Content -LiteralPath $cfgPath -Encoding UTF8
    & icacls.exe $cfgPath /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' | Out-Null
}

$startupScript = Join-Path $SetupDir 'startup.ps1'
Invoke-Step 'Startup script written' {
    # Single-quoted here-string: nothing in it is expanded or templated.
    $content = @'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'
$SetupDir = 'C:\Setup'
try { Start-Transcript -Path (Join-Path $SetupDir 'startup.log') -Append | Out-Null } catch { }

$cfg = $null
$cfgPath = Join-Path $SetupDir 'fwflash.config.json'
if (Test-Path -LiteralPath $cfgPath) { $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json }
function Get-Cfg([string]$Name) {
    if ($null -ne $cfg -and $cfg.PSObject.Properties.Name -contains $Name) { return [string]$cfg.$Name }
    return ''
}

# 1. Internal disks online (a USB-booted Windows may force them offline on every boot)
try {
    Get-Disk | Where-Object { $_.BusType -ne 'USB' -and -not $_.IsBoot -and -not $_.IsSystem } |
        ForEach-Object {
            if ($_.IsOffline)  { Set-Disk -Number $_.Number -IsOffline  $false }
            if ($_.IsReadOnly) { Set-Disk -Number $_.Number -IsReadOnly $false }
        }
} catch { Write-Output "disk online: $($_.Exception.Message)" }

# 2. Wait for a usable IPv4 address (max 3 min)
$deadline = (Get-Date).AddMinutes(3)
do {
    $lan = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '127.0.0.1' -and $_.IPAddress -notlike '100.*' })
    if ($lan.Count -eq 0) { Start-Sleep -Seconds 5 }
} while ($lan.Count -eq 0 -and (Get-Date) -lt $deadline)

$ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'

function Write-IpInfo {
    $tsIp = 'n/a'
    if (Test-Path -LiteralPath $ts) {
        try { $v = (& $ts ip -4 2>$null | Select-Object -First 1); if ($v) { $tsIp = $v } } catch { }
    }
    $lanIps = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '127.0.0.1' -and $_.IPAddress -notlike '100.*' } |
        ForEach-Object { $_.IPAddress })
    $macs = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up' |
        ForEach-Object { $_.MacAddress })
    $nvme = @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object BusType -eq 'NVMe' |
        ForEach-Object { '{0} fw={1}' -f $_.FriendlyName, $_.FirmwareVersion })
    if ($nvme.Count -eq 0) { $nvme = @('none detected') }
    $text = @(
        ('Time        : {0:s}' -f (Get-Date)),
        ('Hostname    : {0}' -f $env:COMPUTERNAME),
        ('LAN IP      : {0}' -f ($lanIps -join ', ')),
        ('Tailscale IP: {0}' -f $tsIp),
        ('MAC         : {0}' -f ($macs -join ', ')),
        ('NVMe        : {0}' -f ($nvme -join '; '))
    ) -join "`r`n"
    Set-Content -LiteralPath (Join-Path $SetupDir 'ip.txt') -Value $text -Encoding ASCII
    return $text
}

$null = Write-IpInfo   # first version as soon as the LAN is up

# 3. Tailscale: join only if the node is not already logged in, so a single-use
#    auth key is not replayed on every boot.
$key = Get-Cfg 'TailscaleAuthKey'
if ($key -ne '' -and (Test-Path -LiteralPath $ts)) {
    try {
        $svc = Get-Service -Name Tailscale -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Running') { Start-Service -Name Tailscale }
        $state = ''
        for ($i = 0; $i -lt 24 -and $state -eq ''; $i++) {
            try { $state = [string]((& $ts status --json 2>$null | ConvertFrom-Json).BackendState) } catch { }
            if ($state -eq '') { Start-Sleep -Seconds 5 }
        }
        if ($state -ne 'Running') {
            $hn = Get-Cfg 'TailscaleHostname'
            $upArgs = @('up', "--auth-key=$key", '--unattended', '--reset', '--timeout=90s')
            if ($hn -ne '') { $upArgs += "--hostname=$hn" }
            & $ts @upArgs 2>&1 | ForEach-Object { $_ -replace [regex]::Escape($key), '********' } | Write-Output
        }
        else { Write-Output "Tailscale already running - not re-authenticating" }
    } catch { Write-Output "tailscale: $($_.Exception.Message -replace [regex]::Escape($key), '********')" }
}

$text = Write-IpInfo

# 4. Optional push notification
$topic = Get-Cfg 'NtfyTopic'
if ($topic -ne '') {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-RestMethod -Uri ('https://ntfy.sh/' + [uri]::EscapeDataString($topic)) -Method Post `
            -Body $text -Headers @{ Title = 'FWFLASH is up' } -TimeoutSec 20 | Out-Null
    } catch { Write-Output "ntfy: $($_.Exception.Message)" }
}
try { Stop-Transcript | Out-Null } catch { }
'@
    Set-Content -LiteralPath $startupScript -Value $content -Encoding UTF8
}

Invoke-Step 'Startup task registered' {
    $action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$startupScript`""
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $princ   = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $set     = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
        -Principal $princ -Settings $set -Force | Out-Null
}

# Run it once now so C:\Setup\ip.txt exists without a reboot.
Invoke-Step 'Startup script run once' {
    Start-Process -FilePath powershell.exe -Wait -WindowStyle Hidden `
        -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $startupScript
}

# ---- Diagnostics (no secrets) -----------------------------------------------------
Invoke-Step 'Disk and BitLocker state logged' {
    Get-Disk | Select-Object Number, FriendlyName, BusType, IsOffline, IsReadOnly, IsBoot | Format-Table -AutoSize | Out-String | Write-Output
    & manage-bde.exe -status C: 2>&1 | Out-String | Write-Output
}

# ---- Clean up the answer file (Windows strips passwords from it; delete the rest) ---
Invoke-Step 'unattend.xml removed from the image' {
    Remove-Item -LiteralPath 'C:\Windows\Panther\unattend.xml' -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath 'C:\Windows\Panther\Unattend' -Recurse -Force -ErrorAction SilentlyContinue
}

Set-Content -LiteralPath $marker -Value (Get-Date -Format s)
try { Stop-Transcript | Out-Null } catch { }
