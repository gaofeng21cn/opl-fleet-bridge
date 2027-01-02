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

$MirrorOrigin = ("https:", "", "dl.medopl.com") -join "/"
$GithubOrgOrigin = ("https:", "", "github.com", "gaofeng21cn") -join "/"

try {
    # 1. Build self-contained fleet-link host bundle (pure-JS werift WebRTC, zero node_modules, zero wrtc)
    $LinkHostDir = Join-Path $RootDir "modules\fleet-link\host"
    Push-Location $LinkHostDir
    try {
        & npm ci --no-audit --no-fund
        if ($LASTEXITCODE -ne 0) { throw "npm ci failed for fleet-link/host" }
        & npm run build:bundle
        if ($LASTEXITCODE -ne 0) { throw "npm run build:bundle failed for fleet-link/host" }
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

    # 3. Copy bridge runtime scripts and modules cleanly (zero node_modules, zero bundled crossdesk-host)
    Copy-Item (Join-Path $RootDir "product-version.json") (Join-Path $StageDir "product-version.json")
    New-Item -ItemType Directory -Force -Path (Join-Path $StageDir "scripts") | Out-Null
    Copy-Item (Join-Path $RootDir "scripts\supervise-modules.mjs") (Join-Path $StageDir "scripts\supervise-modules.mjs")
    Copy-Item (Join-Path $RootDir "scripts\gateway-catalog-sync.mjs") (Join-Path $StageDir "scripts\gateway-catalog-sync.mjs")
    New-Item -ItemType Directory -Force -Path (Join-Path $StageDir "windows") | Out-Null
    Copy-Item (Join-Path $WindowsDir "gateway-worker.mjs") (Join-Path $StageDir "windows\gateway-worker.mjs")
    Copy-Item (Join-Path $WindowsDir "link-bridge-sync.mjs") (Join-Path $StageDir "windows\link-bridge-sync.mjs")
    Copy-Item (Join-Path $WindowsDir "install-crossdesk-service.ps1") (Join-Path $StageDir "windows\install-crossdesk-service.ps1")
    Copy-Item (Join-Path $WindowsDir "modules.json") (Join-Path $StageDir "windows\modules.json")

    # Stage self-contained modules/fleet-link/host bundle
    $BundleDir = Join-Path $LinkHostDir "bundle"
    $StageLinkHost = Join-Path $StageDir "modules\fleet-link\host"
    New-Item -ItemType Directory -Force -Path $StageLinkHost | Out-Null
    Copy-Item (Join-Path $BundleDir "package.json") (Join-Path $StageLinkHost "package.json")
    Copy-Item -Recurse (Join-Path $BundleDir "dist") (Join-Path $StageLinkHost "dist")
    Copy-Item -Recurse (Join-Path $BundleDir "vendor") (Join-Path $StageLinkHost "vendor")
    $BuildInfoJson = (@{ appVersion = $Version; appBuild = [string]$BuildNumber } | ConvertTo-Json -Compress) + "`n"
    [System.IO.File]::WriteAllText((Join-Path $StageLinkHost "build-info.json"), $BuildInfoJson, [System.Text.UTF8Encoding]::new($false))

    # Stage modules/fleet-host lightweight ESM source (runs inside WSL2 OPL-Linux when enabled)
    $SrcFleetHost = Join-Path $RootDir "modules\fleet-host"
    $StageFleetHost = Join-Path $StageDir "modules\fleet-host"
    New-Item -ItemType Directory -Force -Path $StageFleetHost | Out-Null
    Copy-Item (Join-Path $SrcFleetHost "package.json") (Join-Path $StageFleetHost "package.json")
    Copy-Item -Recurse (Join-Path $SrcFleetHost "src") (Join-Path $StageFleetHost "src")

    # 4. Emit standalone on-demand opl-crossdesk-host-win32-x64.zip (+ .sha256) and embed runtime manifest
    # instead of bundling 21 MB+ helpers\crossdesk-host inside OPL-Fleet-Bridge-Windows-Embedded.zip.
    $CrossDeskStandaloneName = "opl-crossdesk-host-win32-x64.zip"
    $CrossDeskStandaloneZip = Join-Path $DistDir $CrossDeskStandaloneName
    $CrossDeskStandaloneShaFile = "$CrossDeskStandaloneZip.sha256"
    $ResolvedCrossDeskHost = if ($CrossDeskHostBinary) { $CrossDeskHostBinary } else { $env:OPL_BRIDGE_CROSSDESK_HOST_BINARY }
    $CrossDeskManifestPath = Join-Path $RootDir "scripts\crossdesk-host-manifest.json"
    $WinCdSha256 = ""
    $WinCdSize = 0
    $UpstreamWinAsset = "opl-crossdesk-host-windows-x64.zip"
    $UpstreamWinTag = "v0.2.0"
    $UpstreamWinUrl = "$GithubOrgOrigin/opl-crossdesk-host/releases/download/$UpstreamWinTag/$UpstreamWinAsset"

    if ($ResolvedCrossDeskHost -and (Test-Path $ResolvedCrossDeskHost)) {
        $CdPackStage = Join-Path $DistDir ".stage-win-crossdesk"
        if (Test-Path $CdPackStage) { Remove-Item -Recurse -Force $CdPackStage }
        New-Item -ItemType Directory -Force -Path $CdPackStage | Out-Null
        Copy-Item $ResolvedCrossDeskHost (Join-Path $CdPackStage "opl-crossdesk-host.exe")
        $SourceDir = Split-Path -Parent $ResolvedCrossDeskHost
        foreach ($SiblingName in @("opl-crossdesk-service.exe", "crossdesk_session_helper.exe", "wgc_plugin.dll")) {
            $SiblingPath = Join-Path $SourceDir $SiblingName
            if (Test-Path $SiblingPath) {
                Copy-Item $SiblingPath (Join-Path $CdPackStage $SiblingName)
            }
        }
        $SiblingUsb = Join-Path $SourceDir "usbmmidd_v2"
        if (Test-Path $SiblingUsb) {
            Copy-Item -Recurse -Force $SiblingUsb (Join-Path $CdPackStage "usbmmidd_v2")
        }
        if (Test-Path $CrossDeskStandaloneZip) { Remove-Item -Force $CrossDeskStandaloneZip }
        Compress-Archive -Path (Join-Path $CdPackStage "*") -DestinationPath $CrossDeskStandaloneZip -CompressionLevel Optimal
        Remove-Item -Recurse -Force $CdPackStage -ErrorAction SilentlyContinue
        $WinCdSha256 = (Get-FileHash -Algorithm SHA256 $CrossDeskStandaloneZip).Hash.ToLowerInvariant()
        $WinCdSize = (Get-Item $CrossDeskStandaloneZip).Length
        [System.IO.File]::WriteAllText($CrossDeskStandaloneShaFile, "$WinCdSha256  $CrossDeskStandaloneName`n", [System.Text.Encoding]::ASCII)
    } elseif (($env:OPL_BRIDGE_SKIP_CROSSDESK_HOST -ne "1") -and (Test-Path $CrossDeskManifestPath)) {
        $ManifestData = Get-Content $CrossDeskManifestPath -Raw | ConvertFrom-Json
        if ($ManifestData.tag) { $UpstreamWinTag = [string]$ManifestData.tag }
        $WinEntry = $ManifestData.platforms."windows-x64"
        if ($WinEntry -and $WinEntry.url -and $WinEntry.sha256) {
            if ($WinEntry.asset) { $UpstreamWinAsset = [string]$WinEntry.asset }
            $UpstreamWinUrl = [string]$WinEntry.url
            if (Test-Path $CrossDeskStandaloneZip) { Remove-Item -Force $CrossDeskStandaloneZip }
            Invoke-WebRequest -Uri $UpstreamWinUrl -OutFile $CrossDeskStandaloneZip -UseBasicParsing
            $ActualHash = (Get-FileHash -Algorithm SHA256 $CrossDeskStandaloneZip).Hash.ToLowerInvariant()
            $ExpectedHash = ([string]$WinEntry.sha256).ToLowerInvariant()
            if ($ActualHash -ne $ExpectedHash) {
                throw "SHA-256 mismatch for ${CrossDeskStandaloneZip}: expected $ExpectedHash got $ActualHash"
            }
            $WinCdSha256 = $ActualHash
            $WinCdSize = (Get-Item $CrossDeskStandaloneZip).Length
            [System.IO.File]::WriteAllText($CrossDeskStandaloneShaFile, "$WinCdSha256  $CrossDeskStandaloneName`n", [System.Text.Encoding]::ASCII)
        }
    }

    if ($WinCdSha256) {
        $RuntimeManifestObj = [ordered]@{
            schema = "opl_crossdesk_runtime_manifest.v1"
            version = $Version
            platforms = [ordered]@{
                "win32-x64" = [ordered]@{
                    version = "v$Version"
                    asset = $CrossDeskStandaloneName
                    format = "zip"
                    binary = "opl-crossdesk-host.exe"
                    sha256 = $WinCdSha256
                    sizeBytes = [int64]$WinCdSize
                    urls = @(
                        "$MirrorOrigin/fleet-bridge-releases/v$Version/$CrossDeskStandaloneName",
                        "$MirrorOrigin/fleet-bridge-releases/download/v$Version/$CrossDeskStandaloneName",
                        "$GithubOrgOrigin/opl-fleet-bridge/releases/download/v$Version/$CrossDeskStandaloneName",
                        "$MirrorOrigin/crossdesk-host-releases/$UpstreamWinTag/$UpstreamWinAsset",
                        $UpstreamWinUrl
                    )
                }
            }
        }
        $RuntimeManifestJson = ($RuntimeManifestObj | ConvertTo-Json -Depth 6) + "`n"
        [System.IO.File]::WriteAllText(
            (Join-Path $StageLinkHost "crossdesk-runtime-manifest.json"),
            $RuntimeManifestJson,
            [System.Text.UTF8Encoding]::new($false)
        )
    }

    # 5. Pack Windows Embedded ZIP and manifest.json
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
    if (Test-Path $CrossDeskStandaloneZip) {
        $CdFile = Get-Item $CrossDeskStandaloneZip
        Write-Output "Standalone CrossDesk Runtime: $CrossDeskStandaloneZip ($([Math]::Round($CdFile.Length / 1MB, 2)) MB)"
    }
} finally {
    if (Test-Path $StageDir) { Remove-Item -Recurse -Force $StageDir -ErrorAction SilentlyContinue }
}
