param(
    [string]$SourceDir = "",
    [string]$InstallDir = "$env:ProgramData\OPLFleetBridge\crossdesk-host",
    [string]$BackupDir = "$env:ProgramData\OPLFleetBridge\backups\crossdesk-unattended-$(Get-Date -Format 'yyyyMMdd-HHmmss')",
    [string]$ServerEndpoint = "",
    [int]$WaitSeconds = 15,
    [switch]$SkipServiceStart,
    [switch]$RemoveStandalone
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
$SharedIdentitySrc = Join-Path $UnattendedHostDir "shared-identity.json"
$SharedIdentityBackup = Join-Path $BackupDir "shared-identity.json"
if (Test-Path $UnattendedHostDir) {
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    $BackupHostDir = Join-Path $BackupDir "host"
    New-Item -ItemType Directory -Force -Path $BackupHostDir | Out-Null
    try {
        if (Test-Path $SharedIdentitySrc) {
            Copy-Item -Force $SharedIdentitySrc $SharedIdentityBackup -ErrorAction Stop
        }
    } catch {
        Write-Warning "Skipping unreadable shared-identity.json backup (SYSTEM ACL): $($_.Exception.Message)"
    }
    $ItemsToCopy = Get-ChildItem -LiteralPath $UnattendedHostDir -Recurse -Force -ErrorAction SilentlyContinue
    $AclWarnings = 0
    foreach ($Item in $ItemsToCopy) {
        $RelPath = $Item.FullName.Substring($UnattendedHostDir.Length).TrimStart('\', '/')
        if (-not $RelPath) { continue }
        $DstItem = Join-Path $BackupHostDir $RelPath
        try {
            if ($Item.PSIsContainer) {
                New-Item -ItemType Directory -Force -Path $DstItem -ErrorAction Stop | Out-Null
            } else {
                $DstParent = Split-Path -Parent $DstItem
                if ($DstParent -and -not (Test-Path $DstParent)) {
                    New-Item -ItemType Directory -Force -Path $DstParent -ErrorAction Stop | Out-Null
                }
                Copy-Item -LiteralPath $Item.FullName -Destination $DstItem -Force -ErrorAction Stop
            }
        } catch {
            $AclWarnings++
        }
    }
    if ($AclWarnings -gt 0) {
        Write-Warning "Backed up $UnattendedHostDir to $BackupDir with $AclWarnings SYSTEM-only ACL item(s) skipped."
    } else {
        Write-Output "Backed up existing unattended host state to: $BackupDir"
    }
}

$ExistingSvc = Get-Service -Name "CrossDeskService" -ErrorAction SilentlyContinue
if ($ExistingSvc -and $ExistingSvc.Status -ne "Stopped") {
    Write-Output "Stopping existing CrossDeskService before updating service binary path..."
    Stop-Service -Name "CrossDeskService" -Force -ErrorAction SilentlyContinue
    $ExistingSvc.WaitForStatus("Stopped", [TimeSpan]::FromSeconds(15))
}

if ($RemoveStandalone) {
    Write-Output "Checking for standalone CrossDesk installation to remove..."
    Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -match '^crossdesk' -and $_.Path -and (-not $_.Path.StartsWith($InstallDir, [StringComparison]::OrdinalIgnoreCase))
    } | ForEach-Object {
        try {
            Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        } catch {}
    }

    $UninstallKeys = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    $Uninstallers = @()
    foreach ($KeyPattern in $UninstallKeys) {
        $Entries = Get-ItemProperty $KeyPattern -ErrorAction SilentlyContinue | Where-Object {
            $_.DisplayName -like '*CrossDesk*' -and (-not $_.InstallLocation -or (-not $_.InstallLocation.StartsWith($InstallDir, [StringComparison]::OrdinalIgnoreCase)))
        }
        if ($Entries) { $Uninstallers += $Entries }
    }
    foreach ($Entry in $Uninstallers) {
        $Cmd = if ($Entry.QuietUninstallString) { $Entry.QuietUninstallString } else { $Entry.UninstallString }
        if ($Cmd) {
            Write-Output "Running standalone uninstaller for $($Entry.DisplayName)..."
            try {
                if ($Cmd -match '^\s*"([^"]+)"\s*(.*)$') {
                    $Exe = $matches[1]
                    $ArgStr = ($matches[2] + " /S").Trim()
                    Start-Process -FilePath $Exe -ArgumentList $ArgStr -Wait -WindowStyle Hidden -ErrorAction Stop
                } elseif (Test-Path $Cmd) {
                    Start-Process -FilePath $Cmd -ArgumentList "/S" -Wait -WindowStyle Hidden -ErrorAction Stop
                }
            } catch {
                Write-Warning "Standalone uninstaller warning: $($_.Exception.Message)"
            }
        }
    }
    foreach ($DefaultUninst in @("$env:ProgramFiles\CrossDesk\uninstall.exe", "${env:ProgramFiles(x86)}\CrossDesk\uninstall.exe")) {
        if (Test-Path $DefaultUninst) {
            try {
                Start-Process -FilePath $DefaultUninst -ArgumentList "/S" -Wait -WindowStyle Hidden -ErrorAction Stop
            } catch {
                Write-Warning "Default uninstaller warning: $($_.Exception.Message)"
            }
        }
    }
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

if ((Test-Path $SharedIdentityBackup) -and -not (Test-Path $SharedIdentitySrc)) {
    New-Item -ItemType Directory -Force -Path $UnattendedHostDir | Out-Null
    Copy-Item -Force $SharedIdentityBackup $SharedIdentitySrc -ErrorAction SilentlyContinue
    Write-Output "Restored shared-identity.json from backup."
}

$PostSvc = Get-CimInstance Win32_Service -Filter "Name='CrossDeskService'" -ErrorAction SilentlyContinue
if (-not $PostSvc -or ($PostSvc.PathName -notlike "*$TargetServiceExe*")) {
    Write-Warning "CrossDeskService registration missing or mismatched after install/uninstall cleanup; re-installing..."
    & $TargetServiceExe --install
    if ($LASTEXITCODE -ne 0) {
        throw "Re-registration of CrossDeskService failed with exit code $LASTEXITCODE"
    }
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
