param([string]$Configuration = "Release")
$ErrorActionPreference = "Stop"
$Root = Split-Path $PSScriptRoot -Parent
$HostPackage = Join-Path $Root "modules/fleet-link/host"
npm ci --prefix $HostPackage
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
npm run build --prefix $HostPackage
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

dotnet publish "$PSScriptRoot/pulse-fuel/src/OPLFleetAgent.Provider/OPLFleetAgent.Provider.csproj" -c $Configuration -r win-x64 --self-contained false -o "$PSScriptRoot/runtime"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
dotnet publish "$PSScriptRoot/OPLFleetBridge.Tray/OPLFleetBridge.Tray.csproj" -c $Configuration -r win-x64 --self-contained false -o "$PSScriptRoot/runtime"
exit $LASTEXITCODE
