$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path $PSScriptRoot -Parent
$Flutter = Join-Path $env:LOCALAPPDATA "mlrc-accs\flutter\bin\flutter.bat"
$RustTarget = "C:\temp\mlrc_target"

Push-Location (Join-Path $RepoRoot "rust_backend")
try {
    $env:CARGO_TARGET_DIR = $RustTarget
    & cargo test -- --test-threads=1
    if ($LASTEXITCODE -ne 0) { throw "Rust unit tests failed." }
    & cargo build --release
    if ($LASTEXITCODE -ne 0) { throw "Rust release backend build failed." }
} finally {
    Pop-Location
}

Push-Location (Join-Path $RepoRoot "screen_mirror")
try {
    $env:PUB_CACHE = Join-Path $RepoRoot ".toolchain-sandbox\pub-cache"
    & $Flutter test
    if ($LASTEXITCODE -ne 0) { throw "Flutter unit tests failed." }
    $env:MLRC_RUST_BACKEND_DLL = Join-Path $RustTarget "release\mlrc_accs_backend.dll"
    & $Flutter test test\rust_transport_test.dart
    if ($LASTEXITCODE -ne 0) { throw "Dart/Rust FFI integration test failed." }
} finally {
    Pop-Location
}
