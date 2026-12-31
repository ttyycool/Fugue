<#
.SYNOPSIS
    Serviceized installer & manager for Fugue Server on Windows (single-file GUI + background daemon).
.EXAMPLE
    .\install-service.ps1 -Relay 192.0.2.22:8765
    .\install-service.ps1 status
    .\install-service.ps1 stop
    .\install-service.ps1 start
    .\install-service.ps1 restart
    .\install-service.ps1 logs
    .\install-service.ps1 uninstall
#>
param(
    [Parameter(Position = 0)]
    [ValidateSet("install", "uninstall", "start", "stop", "restart", "status", "logs")]
    [string]$Action = "install",
    [string]$Relay = "",
    [int]$Port = 17777,
    [string]$Token = "",
    [string]$NodeName = $env:COMPUTERNAME,
    [bool]$AllowLan = $true,
    [switch]$NoShortcut
)

$ErrorActionPreference = "Stop"

$StateDir   = Join-Path $env:LOCALAPPDATA "Fugue"
$BinDir     = Join-Path $StateDir "bin"
$ServerExe  = Join-Path $BinDir "fugue-server.exe"
$ConfigFile = Join-Path $StateDir "server-config.json"
$TokenFile  = Join-Path $StateDir "server.token"
$PidFile    = Join-Path $StateDir "server.pid"
$InfoFile   = Join-Path $StateDir "server-info.json"
$LogFile    = Join-Path $StateDir "server.log"
$TaskName   = "FugueServer"
$RunRegPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"

function Get-RunningServerPid {
    if (-not (Test-Path $PidFile)) { return $null }
    $raw = (Get-Content $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
    if (-not $raw) { return $null }
    $pidNum = 0
    if (-not [int]::TryParse($raw.Trim(), [ref]$pidNum)) { return $null }
    $proc = Get-Process -Id $pidNum -ErrorAction SilentlyContinue
    if ($proc -and $proc.ProcessName -like "fugue-server*") { return $pidNum }
    return $null
}

function Stop-FugueServer {
    param([switch]$IncludeUi)
    $running = Get-RunningServerPid
    if ($running) {
        Stop-Process -Id $running -Force -ErrorAction SilentlyContinue
        for ($i = 0; $i -lt 20; $i++) {
            if (-not (Get-Process -Id $running -ErrorAction SilentlyContinue)) { break }
            Start-Sleep -Milliseconds 100
        }
        Write-Host "[fugue-server] Stopped background daemon (PID $running)"
    }
    if ($IncludeUi) {
        # A previous build may still own live terminals in pty-holder mode.
        Get-CimInstance Win32_Process -Filter "Name='fugue-server.exe' OR Name='fugue-server-ui.exe'" |
            Where-Object { $_.ExecutablePath -in @($ServerExe, (Join-Path $BinDir "fugue-server-ui.exe")) -and
                           $_.CommandLine -notmatch '\spty-(host|holder)\b' } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -Force -ErrorAction SilentlyContinue $PidFile, $InfoFile
}

function Start-FugueServer {
    if (-not (Test-Path $ServerExe)) {
        throw "fugue-server.exe not installed at $ServerExe. Run '.\install-service.ps1 install' first."
    }
    $existing = Get-RunningServerPid
    if ($existing) {
        Write-Host "[fugue-server] Already running (PID $existing)"
        return
    }
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    Start-Process -FilePath $ServerExe -ArgumentList @("--minimized", "--auto-start") -WindowStyle Hidden -RedirectStandardOutput $LogFile -RedirectStandardError (Join-Path $StateDir "server-err.log") | Out-Null

    for ($i = 0; $i -lt 30; $i++) {
        $p = Get-RunningServerPid
        if ($p) {
            Write-Host "[fugue-server] Started in background (PID $p)"
            Start-Sleep -Milliseconds 600
            return
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Warning "fugue-server launched, waiting for server.pid... check $LogFile"
}

function Show-FugueStatus {
    $p = Get-RunningServerPid
    $cfg = $null
    if (Test-Path $ConfigFile) {
        $cfg = Get-Content $ConfigFile -Raw | ConvertFrom-Json
    }
    $info = $null
    if (Test-Path $InfoFile) {
        $info = Get-Content $InfoFile -Raw | ConvertFrom-Json
    }
    Write-Host "============================================================"
    Write-Host "  Fugue Server (Windows Service)"
    Write-Host "============================================================"
    if ($p) {
        Write-Host "  Status   : RUNNING (PID $p)" -ForegroundColor Green
    } else {
        Write-Host "  Status   : STOPPED" -ForegroundColor Yellow
    }
    if ($info) {
        Write-Host "  Relay    : $($info.relay_state) $($info.relay_url)"
        Write-Host "  Sessions : $($info.session_count) (blocks: $($info.block_count))"
    }
    if ($cfg) {
        $tok = $cfg.auth_token
        $suffix = if ($tok) { "/mobile?token=$tok" } else { "/mobile" }
        Write-Host "  Token    : $tok"
        if ($info -and $info.relay_url) {
            Write-Host "  Relay URL: $($info.relay_url)$suffix" -ForegroundColor Cyan
        }
        $ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
            Select-Object -ExpandProperty IPAddress -Unique
        foreach ($ip in $ips) {
            Write-Host "  Direct   : http://${ip}:$($cfg.http_port)$suffix"
        }
    }
    Write-Host "  App Exe  : $ServerExe"
    Write-Host "  Config   : $ConfigFile"
    Write-Host "  Log      : $LogFile"
    Write-Host "============================================================"
}

function Install-FugueService {
    $SrcDir = $PSScriptRoot
    $SrcServer = Join-Path $SrcDir "fugue-server.exe"
    if (-not (Test-Path $SrcServer)) {
        $SrcServer = Join-Path (Split-Path -Parent $SrcDir) "dist\server\windows-x86_64\fugue-server.exe"
    }
    if (-not (Test-Path $SrcServer)) {
        throw "Cannot find fugue-server.exe next to install-service.ps1."
    }

    Stop-FugueServer -IncludeUi
    Start-Sleep -Milliseconds 300

    New-Item -ItemType Directory -Force -Path $StateDir, $BinDir | Out-Null
    Copy-Item -Force $SrcServer $ServerExe
    foreach ($name in @("Fugue Host.exe", "ghostty-vt.dll")) {
        $source = Join-Path (Split-Path -Parent $SrcServer) $name
        if (Test-Path -LiteralPath $source) {
            Copy-Item -Force -LiteralPath $source -Destination (Join-Path $BinDir $name)
        }
    }
    # The `fugue` CLI goes beside the server, where its terminals find it.
    $SrcCli = Join-Path (Split-Path -Parent $SrcServer) "fugue.exe"
    if (Test-Path $SrcCli) { Copy-Item -Force $SrcCli (Join-Path $BinDir "fugue.exe") }
    # Clean up legacy split UI binary if upgrading from an older install
    Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $BinDir "fugue-server-ui.exe")

    # Load or initialize server-config.json
    $existing = $null
    if (Test-Path $ConfigFile) {
        try { $existing = Get-Content $ConfigFile -Raw | ConvertFrom-Json } catch {}
    }
    $finalToken = $Token.Trim()
    if (-not $finalToken -and $existing -and $existing.auth_token) { $finalToken = $existing.auth_token }
    if (-not $finalToken -and (Test-Path $TokenFile)) {
        $finalToken = (Get-Content $TokenFile -ErrorAction SilentlyContinue | Select-Object -First 1).Trim()
    }
    if (-not $finalToken) { $finalToken = [guid]::NewGuid().ToString("N") }

    $finalRelay = $Relay.Trim()
    if (-not $finalRelay -and $existing -and $existing.relay_url) { $finalRelay = $existing.relay_url }
    $relayEnabled = -not [string]::IsNullOrWhiteSpace($finalRelay)

    $finalNode = if ($NodeName) { $NodeName } elseif ($existing -and $existing.node_name) { $existing.node_name } else { $env:COMPUTERNAME }
    $finalTid  = if ($existing -and $existing.tunnel_id) { $existing.tunnel_id } else { "" }

    $cfgObj = [ordered]@{
        http_port     = $Port
        allow_lan     = $AllowLan
        auth_token    = $finalToken
        relay_enabled = $relayEnabled
        relay_url     = $finalRelay
        tunnel_id     = $finalTid
        node_name     = $finalNode
    }
    $cfgObj | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 $ConfigFile
    $finalToken | Set-Content -Encoding ASCII $TokenFile

    # Register Windows Scheduled Task (runs single-exe in user session with ConPTY support & tray auto-start)
    try {
        $actionObj  = New-ScheduledTaskAction -Execute $ServerExe -Argument "--minimized --auto-start" -WorkingDirectory $StateDir
        $triggerObj = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $settings   = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
        Register-ScheduledTask -TaskName $TaskName -Action $actionObj -Trigger $triggerObj -Settings $settings -Description "Fugue Server background terminal daemon & tray console" -Force | Out-Null
        Write-Host "[fugue-server] Registered Windows Scheduled Task '$TaskName' (auto-start on logon)"
    } catch {
        Write-Warning "Scheduled Task registration skipped (non-admin): $($_.Exception.Message); falling back to HKCU Run key."
        Set-ItemProperty -Path $RunRegPath -Name $TaskName -Value "`"$ServerExe`" --minimized --auto-start"
    }

    # Try adding firewall rule if elevated
    try {
        $rule = Get-NetFirewallRule -DisplayName "Fugue Server $Port" -ErrorAction SilentlyContinue
        if (-not $rule) {
            New-NetFirewallRule -DisplayName "Fugue Server $Port" -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow | Out-Null
            Write-Host "[fugue-server] Opened Windows Firewall TCP port $Port"
        }
    } catch {
        Write-Warning "Firewall rule requires Administrator privileges (you can click '放行防火墙端口' inside Fugue Server)."
    }

    # Create Desktop & Start Menu shortcuts pointing directly to the unified fugue-server.exe
    if (-not $NoShortcut) {
        try {
            $wsh = New-Object -ComObject WScript.Shell
            $desktopLnk = Join-Path ([Environment]::GetFolderPath("Desktop")) "Fugue Server.lnk"
            $sc = $wsh.CreateShortcut($desktopLnk)
            $sc.TargetPath = $ServerExe
            $sc.WorkingDirectory = $BinDir
            $sc.Description = "Fugue Server 控制面板"
            $sc.Save()

            $startMenuDir = Join-Path ([Environment]::GetFolderPath("Programs")) "Fugue"
            New-Item -ItemType Directory -Force -Path $startMenuDir | Out-Null
            $menuLnk = Join-Path $startMenuDir "Fugue Server.lnk"
            $sc2 = $wsh.CreateShortcut($menuLnk)
            $sc2.TargetPath = $ServerExe
            $sc2.WorkingDirectory = $BinDir
            $sc2.Description = "Fugue Server 控制面板"
            $sc2.Save()
            Write-Host "[fugue-server] Created Desktop & Start Menu shortcuts for Fugue Server"
        } catch {
            Write-Warning "Shortcut creation skipped: $($_.Exception.Message)"
        }
    }

    Start-FugueServer
    Show-FugueStatus
}

function Uninstall-FugueService {
    Stop-FugueServer -IncludeUi
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $RunRegPath -Name $TaskName -ErrorAction SilentlyContinue
    Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path ([Environment]::GetFolderPath("Desktop")) "Fugue Server.lnk")
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue (Join-Path ([Environment]::GetFolderPath("Programs")) "Fugue")
    Write-Host "[fugue-server] Uninstalled scheduled task, autostart entry, and shortcuts (config kept in $StateDir)"
}

switch ($Action) {
    "install"   { Install-FugueService }
    "uninstall" { Uninstall-FugueService }
    "start"     { Start-FugueServer; Show-FugueStatus }
    "stop"      { Stop-FugueServer }
    "restart"   { Stop-FugueServer; Start-FugueServer; Show-FugueStatus }
    "status"    { Show-FugueStatus }
    "logs"      {
        if (Test-Path $LogFile) { Get-Content $LogFile -Tail 80 }
        else { Write-Host "No log file at $LogFile" }
    }
}
