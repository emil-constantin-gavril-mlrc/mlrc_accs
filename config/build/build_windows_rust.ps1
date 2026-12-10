# Builds the Windows desktop Rust backend (mlrc_accs_backend.dll) and stages
# it next to the Flutter Windows runner executables, so the app's
# DynamicLibrary.open('mlrc_accs_backend.dll') resolves automatically for
# both `flutter run -d windows` (Debug) and `flutter build windows` (Release).
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$ManifestPath = Join-Path $RepoRoot "rust_backend\Cargo.toml"
$RustBin = Join-Path $HOME ".cargo\bin"
if (Test-Path $RustBin) {
    $env:Path = "$RustBin;$env:Path"
}

# openh264-sys2's C build crashed cl.exe (fatal error D8050) whenever the
# cargo target directory lived inside this workspace (OneDrive/AV filter
# interference was the strongest suspect). The stock crates.io crate builds
# cleanly with the target directory outside the workspace, so keep it
# machine-local unless the caller already pinned CARGO_TARGET_DIR elsewhere.
if (-not $env:CARGO_TARGET_DIR) {
    $env:CARGO_TARGET_DIR = "C:\temp\mlrc_target"
}
Write-Host "Using CARGO_TARGET_DIR=$env:CARGO_TARGET_DIR" -ForegroundColor Yellow

& cargo build --release --manifest-path $ManifestPath
if ($LASTEXITCODE -ne 0) {
    throw "Rust backend build failed with exit code $LASTEXITCODE."
}

$BuiltLibrary = Join-Path $env:CARGO_TARGET_DIR "release\mlrc_accs_backend.dll"
if (-not (Test-Path -LiteralPath $BuiltLibrary)) {
    throw "Rust build completed but did not produce '$BuiltLibrary'."
}

foreach ($Configuration in @("Debug", "Release")) {
    $RunnerDirectory = Join-Path $RepoRoot "screen_mirror\build\windows\x64\runner\$Configuration"
    New-Item -ItemType Directory -Path $RunnerDirectory -Force | Out-Null
    Copy-Item -LiteralPath $BuiltLibrary -Destination (Join-Path $RunnerDirectory "mlrc_accs_backend.dll") -Force
}

Write-Host "Windows Rust backend staged into the Flutter runner directories." -ForegroundColor Green
