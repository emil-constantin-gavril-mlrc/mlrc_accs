param(
    [Parameter(Mandatory = $true)]
    [string]$WindowsVmUri,

    [Parameter(Mandatory = $true)]
    [string]$AndroidVmUri,

    [string]$Transports = "wifi,usb,bluetooth"
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path $PSScriptRoot -Parent
$Dart = Join-Path $env:LOCALAPPDATA "mlrc-accs\flutter\bin\dart.bat"
$Packages = Join-Path $RepoRoot "screen_mirror\.dart_tool\package_config.json"

Set-Location $RepoRoot
& $Dart "--packages=$Packages" "tests\e2e\run_e2e.dart" $WindowsVmUri $AndroidVmUri $Transports
if ($LASTEXITCODE -ne 0) {
    throw "Physical-device E2E matrix failed."
}
