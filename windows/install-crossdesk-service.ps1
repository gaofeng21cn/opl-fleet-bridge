param(
    [string]$SourceDir = "",
    [string]$InstallDir = "$env:ProgramData\OPLFleetBridge\crossdesk-host",
    [string]$BackupDir = "$env:ProgramData\OPLFleetBridge\backups\crossdesk-unattended-$(Get-Date -Format 'yyyyMMdd-HHmmss')",
    [string]$ServerEndpoint = "",
    [int]$WaitSeconds = 15,
    [switch]$SkipServiceStart
)

$ErrorActionPreference = "Stop"

$IdentityPrincipal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $IdentityPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "install-crossdesk-service.ps1 must run in an elevated Administrator shell."
}

$ScriptDir = $PSScriptRoot
$RootDir = Split-Path -Parent $ScriptDir
$ResolvedSource = if ($SourceDir) { $SourceDir } else { Join-Path $RootDir "helpers\crossdesk-host" }
if (-not (Test-Path (Join-Path $ResolvedSource "opl-crossdesk-host.exe"))) {
    throw "Missing opl-crossdesk-host.exe in source directory: $ResolvedSource"
}
if (-not (Test-Path (Join-Path $ResolvedSource "opl-crossdesk-service.exe"))) {
    throw "Missing opl-crossdesk-service.exe in source directory: $ResolvedSource"
}
if (-not (Test-Path (Join-Path $ResolvedSource "crossdesk_session_helper.exe"))) {
    throw "Missing crossdesk_session_helper.exe in source directory: $ResolvedSource"
}

$UnattendedRoot = Join-Path $env:ProgramData "CrossDeskUnattended"
$UnattendedHostDir = Join-Path $UnattendedRoot "host"
if (Test-Path $UnattendedHostDir) {
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    Copy-Item -Recurse -Force $UnattendedHostDir (Join-Path $BackupDir "host")
    Write-Output "Backed up existing unattended host state to: $BackupDir"
}

$ExistingSvc = Get-Service -Name "CrossDeskService" -ErrorAction SilentlyContinue
if ($ExistingSvc -and $ExistingSvc.Status -ne "Stopped") {
    Write-Output "Stopping existing CrossDeskService before updating service binary path..."
    Stop-Service -Name "CrossDeskService" -Force -ErrorAction SilentlyContinue
    $ExistingSvc.WaitForStatus("Stopped", [TimeSpan]::FromSeconds(15))
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$TargetServiceExe = Join-Path $InstallDir "opl-crossdesk-service.exe"
$FilesToCopy = @("opl-crossdesk-host.exe", "opl-crossdesk-service.exe", "crossdesk_session_helper.exe", "wgc_plugin.dll")
foreach ($FileName in $FilesToCopy) {
    $SrcPath = Join-Path $ResolvedSource $FileName
    if (Test-Path $SrcPath) {
        Copy-Item -Force $SrcPath (Join-Path $InstallDir $FileName)
    }
}
$UsbmmiddSrc = Join-Path $ResolvedSource "usbmmidd_v2"
if (Test-Path $UsbmmiddSrc) {
    $UsbmmiddDst = Join-Path $InstallDir "usbmmidd_v2"
    if (Test-Path $UsbmmiddDst) { Remove-Item -Recurse -Force $UsbmmiddDst }
    Copy-Item -Recurse -Force $UsbmmiddSrc $UsbmmiddDst
}

if ($ServerEndpoint) {
    New-Item -ItemType Directory -Force -Path $UnattendedHostDir | Out-Null
    $IniPath = Join-Path $UnattendedHostDir "config.ini"
    $HostPort = $ServerEndpoint.Split(":", 2)
    $CfgHost = $HostPort[0].Trim()
    $CfgPort = if ($HostPort.Length -gt 1 -and $HostPort[1]) { $HostPort[1].Trim() } else { "443" }
    $IniBody = @(
        "[Settings]",
        "enable_self_hosted = true",
        "signal_server_host = $CfgHost",
        "signal_server_port = $CfgPort"
    ) -join "`r`n"
    [System.IO.File]::WriteAllText($IniPath, "$IniBody`r`n", [System.Text.UTF8Encoding]::new($false))
}

& $TargetServiceExe --install
if ($LASTEXITCODE -ne 0) {
    throw "opl-crossdesk-service.exe --install failed with exit code $LASTEXITCODE"
}

if ($SkipServiceStart) {
    Write-Output "Service installed at $TargetServiceExe (start skipped by -SkipServiceStart)."
    exit 0
}

& $TargetServiceExe --start
if ($LASTEXITCODE -ne 0) {
    throw "opl-crossdesk-service.exe --start failed with exit code $LASTEXITCODE"
}

$StatusPath = Join-Path $UnattendedHostDir "status.json"
$Deadline = (Get-Date).AddSeconds([Math]::Max(5, $WaitSeconds))
$Ready = $false
while ((Get-Date) -lt $Deadline) {
    if (Test-Path $StatusPath) {
        try {
            $StatusObj = Get-Content $StatusPath -Raw | ConvertFrom-Json
            if ($StatusObj.unattendedService -eq $true -and $StatusObj.running -eq $true) {
                $Ready = $true
                Write-Output ("CrossDeskService ready: deviceId={0} server={1}:{2} connected={3} pid={4}" -f $StatusObj.deviceId, $StatusObj.serverHost, $StatusObj.serverPort, $StatusObj.connected, $StatusObj.pid)
                break
            }
        } catch {
            # Ignore transient write-in-progress read errors.
        }
    }
    Start-Sleep -Milliseconds 500
}

if (-not $Ready) {
    Write-Warning "CrossDeskService started, but $StatusPath did not report unattendedService=true & running=true within ${WaitSeconds}s."
}
