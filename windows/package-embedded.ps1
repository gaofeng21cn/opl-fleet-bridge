param(
    [ValidateSet("Release", "Debug")]
    [string]$Configuration = "Release",
    [string]$OutputDir = "",
    [switch]$FrameworkDependent,
    [string]$CrossDeskHostBinary = ""
)

$ErrorActionPreference = "Stop"
$WindowsDir = $PSScriptRoot
$RootDir = Split-Path -Parent $WindowsDir
$DistDir = if ($OutputDir) { $OutputDir } else { Join-Path $RootDir "dist" }
New-Item -ItemType Directory -Force -Path $DistDir | Out-Null

$ProductVersionJson = Get-Content (Join-Path $RootDir "product-version.json") -Raw | ConvertFrom-Json
$Version = [string]$ProductVersionJson.version
$VersionParts = $Version.Split(".")
if ($VersionParts.Length -lt 3) {
    throw "Invalid product-version.json version: $Version"
}
$BuildNumber = ([int]$VersionParts[0] * 1000000) + ([int]$VersionParts[1] * 10000) + ([int]$VersionParts[2] * 100)

$StageDir = Join-Path $DistDir ".stage-win-embedded"
if (Test-Path $StageDir) { Remove-Item -Recurse -Force $StageDir }
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

try {
    # 1. Build fleet-link host
    $LinkHostDir = Join-Path $RootDir "modules\fleet-link\host"
    Push-Location $LinkHostDir
    try {
        & npm ci
        if ($LASTEXITCODE -ne 0) { throw "npm ci failed for fleet-link/host" }
        & npm run build
        if ($LASTEXITCODE -ne 0) { throw "npm run build failed for fleet-link/host" }
    } finally {
        Pop-Location
    }

    # 2. Publish OPLFleetBridge.Tray
    $TrayProject = Join-Path $WindowsDir "OPLFleetBridge.Tray\OPLFleetBridge.Tray.csproj"
    $SelfContainedArg = if ($FrameworkDependent) { "false" } else { "true" }
    & dotnet publish $TrayProject `
        -c $Configuration `
        -r win-x64 `
        --self-contained $SelfContainedArg `
        -p:PublishSingleFile=true `
        -p:EnableCompressionInSingleFile=true `
        -p:IncludeNativeLibrariesForSelfExtract=true `
        -p:DebugType=None `
        -p:DebugSymbols=false `
        -p:Version=$Version `
        -o $StageDir
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed for OPLFleetBridge.Tray" }
    if (-not (Test-Path (Join-Path $StageDir "OPLFleetBridge.exe"))) {
        throw "Published OPLFleetBridge.exe is missing"
    }
    Get-ChildItem $StageDir -Filter "*.pdb" | Remove-Item -Force -ErrorAction SilentlyContinue

    # 3. Copy bridge runtime scripts and modules cleanly (no node_modules dev bloat)
    Copy-Item (Join-Path $RootDir "product-version.json") (Join-Path $StageDir "product-version.json")
    New-Item -ItemType Directory -Force -Path (Join-Path $StageDir "scripts") | Out-Null
    Copy-Item (Join-Path $RootDir "scripts\supervise-modules.mjs") (Join-Path $StageDir "scripts\supervise-modules.mjs")
    New-Item -ItemType Directory -Force -Path (Join-Path $StageDir "windows") | Out-Null
    Copy-Item (Join-Path $WindowsDir "gateway-worker.mjs") (Join-Path $StageDir "windows\gateway-worker.mjs")
    Copy-Item (Join-Path $WindowsDir "link-bridge-sync.mjs") (Join-Path $StageDir "windows\link-bridge-sync.mjs")
    Copy-Item (Join-Path $WindowsDir "install-crossdesk-service.ps1") (Join-Path $StageDir "windows\install-crossdesk-service.ps1")
    Copy-Item (Join-Path $WindowsDir "modules.json") (Join-Path $StageDir "windows\modules.json")

    # Stage modules/fleet-link/host production closure
    $StageLinkHost = Join-Path $StageDir "modules\fleet-link\host"
    New-Item -ItemType Directory -Force -Path $StageLinkHost | Out-Null
    Copy-Item (Join-Path $LinkHostDir "package.json") (Join-Path $StageLinkHost "package.json")
    Copy-Item (Join-Path $LinkHostDir "package-lock.json") (Join-Path $StageLinkHost "package-lock.json")
    Copy-Item -Recurse (Join-Path $LinkHostDir "dist") (Join-Path $StageLinkHost "dist")
    if (Test-Path (Join-Path $LinkHostDir "vendor")) {
        Copy-Item -Recurse (Join-Path $LinkHostDir "vendor") (Join-Path $StageLinkHost "vendor")
    }
    Push-Location $StageLinkHost
    try {
        & npm ci --omit=dev --ignore-scripts --no-audit --no-fund
        if ($LASTEXITCODE -ne 0) { throw "npm ci --omit=dev failed for staged fleet-link/host" }
    } finally {
        Pop-Location
    }
    # Prune optional heavy native prebuilds not matching win32-x64 inside staged node_modules
    $PrebuildsToDrop = @(
        "node_modules\**\prebuilds\darwin-*",
        "node_modules\**\prebuilds\linux-*",
        "node_modules\**\prebuilds\android-*",
        "node_modules\@roamhq\wrtc-darwin-*",
        "node_modules\@roamhq\wrtc-linux-*"
    )
    foreach ($pattern in $PrebuildsToDrop) {
        Get-Item (Join-Path $StageLinkHost $pattern) -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }
    Get-ChildItem (Join-Path $StageLinkHost "node_modules") -Include "*.map","*.d.ts","*.d.mts","*.d.cts" -Recurse -File -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue

    # Stage modules/fleet-host lightweight ESM source (runs inside WSL2 OPL-Linux when enabled)
    $SrcFleetHost = Join-Path $RootDir "modules\fleet-host"
    $StageFleetHost = Join-Path $StageDir "modules\fleet-host"
    New-Item -ItemType Directory -Force -Path $StageFleetHost | Out-Null
    Copy-Item (Join-Path $SrcFleetHost "package.json") (Join-Path $StageFleetHost "package.json")
    Copy-Item -Recurse (Join-Path $SrcFleetHost "src") (Join-Path $StageFleetHost "src")

    # Stage bundled headless opl-crossdesk-host helper & Windows Service payload when configured
    $ResolvedCrossDeskHost = if ($CrossDeskHostBinary) { $CrossDeskHostBinary } else { $env:OPL_BRIDGE_CROSSDESK_HOST_BINARY }
    $StageCrossDeskDir = Join-Path $StageDir "helpers\crossdesk-host"
    $CrossDeskManifestPath = Join-Path $RootDir "scripts\crossdesk-host-manifest.json"
    $CrossDeskBinaries = @("opl-crossdesk-host.exe", "opl-crossdesk-service.exe", "crossdesk_session_helper.exe", "wgc_plugin.dll")
    if ($ResolvedCrossDeskHost -and (Test-Path $ResolvedCrossDeskHost)) {
        New-Item -ItemType Directory -Force -Path $StageCrossDeskDir | Out-Null
        Copy-Item $ResolvedCrossDeskHost (Join-Path $StageCrossDeskDir "opl-crossdesk-host.exe")
        $SourceDir = Split-Path -Parent $ResolvedCrossDeskHost
        foreach ($SiblingName in @("opl-crossdesk-service.exe", "crossdesk_session_helper.exe", "wgc_plugin.dll")) {
            $SiblingPath = Join-Path $SourceDir $SiblingName
            if (Test-Path $SiblingPath) {
                Copy-Item $SiblingPath (Join-Path $StageCrossDeskDir $SiblingName)
            }
        }
        $SiblingUsb = Join-Path $SourceDir "usbmmidd_v2"
        if (Test-Path $SiblingUsb) {
            Copy-Item -Recurse -Force $SiblingUsb (Join-Path $StageCrossDeskDir "usbmmidd_v2")
        }
    } elseif (($env:OPL_BRIDGE_SKIP_CROSSDESK_HOST -ne "1") -and (Test-Path $CrossDeskManifestPath)) {
        $ManifestData = Get-Content $CrossDeskManifestPath -Raw | ConvertFrom-Json
        $WinEntry = $ManifestData.platforms."windows-x64"
        if ($WinEntry -and $WinEntry.url -and $WinEntry.sha256) {
            $CdZip = Join-Path $DistDir "opl-crossdesk-host-windows-x64.zip"
            Invoke-WebRequest -Uri ([string]$WinEntry.url) -OutFile $CdZip
            $ActualHash = (Get-FileHash -Algorithm SHA256 $CdZip).Hash.ToLowerInvariant()
            if ($ActualHash -ne ([string]$WinEntry.sha256).ToLowerInvariant()) {
                throw "SHA-256 mismatch for ${CdZip}: expected $($WinEntry.sha256) got $ActualHash"
            }
            $CdExtract = Join-Path $DistDir ".extract-crossdesk-host"
            if (Test-Path $CdExtract) { Remove-Item -Recurse -Force $CdExtract }
            Expand-Archive -Path $CdZip -DestinationPath $CdExtract -Force
            New-Item -ItemType Directory -Force -Path $StageCrossDeskDir | Out-Null
            Get-ChildItem $CdExtract -Recurse -File | Where-Object { $_.Name -in $CrossDeskBinaries } | ForEach-Object {
                Copy-Item $_.FullName (Join-Path $StageCrossDeskDir $_.Name)
            }
            $ExtractedUsb = Get-ChildItem $CdExtract -Recurse -Directory -Filter "usbmmidd_v2" | Select-Object -First 1
            if ($ExtractedUsb) {
                Copy-Item -Recurse -Force $ExtractedUsb.FullName (Join-Path $StageCrossDeskDir "usbmmidd_v2")
            }
            Remove-Item -Recurse -Force $CdExtract -ErrorAction SilentlyContinue
        }
    }

    # 4. Pack Windows Embedded ZIP and manifest.json
    $ArchiveName = "OPL-Fleet-Bridge-Windows-Embedded.zip"
    $ManifestName = "OPL-Fleet-Bridge-Windows-Embedded.manifest.json"
    $ArchivePath = Join-Path $DistDir $ArchiveName
    $ManifestPath = Join-Path $DistDir $ManifestName
    $ShaPath = "$ArchivePath.sha256"
    $ManifestShaPath = "$ManifestPath.sha256"
    if (Test-Path $ArchivePath) { Remove-Item -Force $ArchivePath }
    if (Test-Path $ShaPath) { Remove-Item -Force $ShaPath }
    if (Test-Path $ManifestPath) { Remove-Item -Force $ManifestPath }
    if (Test-Path $ManifestShaPath) { Remove-Item -Force $ManifestShaPath }
    Compress-Archive -Path (Join-Path $StageDir "*") -DestinationPath $ArchivePath -CompressionLevel Optimal

    $ArchiveFile = Get-Item $ArchivePath
    $ArchiveSha256 = (Get-FileHash -Algorithm SHA256 $ArchivePath).Hash.ToLowerInvariant()
    [System.IO.File]::WriteAllText($ShaPath, "$ArchiveSha256  $ArchiveName`n", [System.Text.Encoding]::ASCII)

    $ManifestObj = [ordered]@{
        schema = "opl_fleet_bridge_embedded_bundle.v1"
        platform = "win32"
        arch = "x64"
        version = $Version
        build = [string]$BuildNumber
        archive_name = $ArchiveName
        size_bytes = [int64]$ArchiveFile.Length
        sha256 = $ArchiveSha256
    }
    $ManifestJson = ($ManifestObj | ConvertTo-Json -Depth 4) + "`n"
    [System.IO.File]::WriteAllText($ManifestPath, $ManifestJson, [System.Text.UTF8Encoding]::new($false))
    $ManifestSha256 = (Get-FileHash -Algorithm SHA256 $ManifestPath).Hash.ToLowerInvariant()
    [System.IO.File]::WriteAllText($ManifestShaPath, "$ManifestSha256  $ManifestName`n", [System.Text.Encoding]::ASCII)

    Write-Output "Archive: $ArchivePath ($([Math]::Round($ArchiveFile.Length / 1MB, 2)) MB)"
    Write-Output "Manifest: $ManifestPath"
    Write-Output "Manifest SHA256: $ManifestShaPath"
} finally {
    if (Test-Path $StageDir) { Remove-Item -Recurse -Force $StageDir -ErrorAction SilentlyContinue }
}
