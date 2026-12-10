param(
    [Parameter(Mandatory = $true)]
    [string]$NdkDirectory
)

$ErrorActionPreference = "Stop"

$NdkDirectory = [System.IO.Path]::GetFullPath($NdkDirectory)
$NdkMetadata = Join-Path $NdkDirectory "source.properties"
if (-not (Test-Path -LiteralPath $NdkMetadata)) {
    throw "Android NDK metadata was not found at '$NdkMetadata'. Install the Flutter-required NDK version and retry."
}

$NdkBin = Join-Path $NdkDirectory "toolchains\llvm\prebuilt\windows-x86_64\bin"
if (-not (Test-Path -LiteralPath $NdkBin)) {
    throw "Windows Android NDK toolchain was not found at '$NdkBin'."
}
if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    throw "Cargo was not found on PATH. Install Rust and rerun this script."
}
if (-not (Get-Command rustup -ErrorAction SilentlyContinue)) {
    throw "Rustup was not found on PATH. Install Rust with rustup and rerun this script."
}

$RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$ManifestPath = Join-Path $RepoRoot "rust_backend\Cargo.toml"
$JniLibsPath = Join-Path $RepoRoot "screen_mirror\android\app\src\main\jniLibs"

# openh264-sys2's C/C++ output tree is very deep. Under the default
# workspace target directory it exceeds MAX_PATH on this class of machine
# (same failure family as the host-side cl.exe D8050 incident). Default
# cargo's target directory to a short path unless the caller set one.
if ([string]::IsNullOrWhiteSpace($env:CARGO_TARGET_DIR)) {
    $env:CARGO_TARGET_DIR = Join-Path $env:TEMP "mlrc_target"
    New-Item -ItemType Directory -Path $env:CARGO_TARGET_DIR -Force | Out-Null
}
$RustTargetRoot = [System.IO.Path]::GetFullPath($env:CARGO_TARGET_DIR)
$Targets = @(
    @{
        Triple = "armv7-linux-androideabi"
        Abi = "armeabi-v7a"
        NdkTriple = "arm-linux-androideabi"
        Linker = "armv7a-linux-androideabi23-clang.cmd"
    },
    @{
        Triple = "aarch64-linux-android"
        Abi = "arm64-v8a"
        NdkTriple = "aarch64-linux-android"
        Linker = "aarch64-linux-android23-clang.cmd"
    },
    @{
        Triple = "x86_64-linux-android"
        Abi = "x86_64"
        NdkTriple = "x86_64-linux-android"
        Linker = "x86_64-linux-android23-clang.cmd"
    }
)

$InstalledTargets = @(& rustup target list --installed)
if ($LASTEXITCODE -ne 0) {
    throw "Could not query installed Rust targets."
}
$MissingTargets = @($Targets | Where-Object { $_.Triple -notin $InstalledTargets })
if ($MissingTargets.Count -gt 0) {
    $TargetNames = @($MissingTargets | ForEach-Object { $_.Triple })
    Write-Host "Installing Rust Android targets: $($TargetNames -join ', ')" -ForegroundColor Cyan
    & rustup target add @TargetNames
    if ($LASTEXITCODE -ne 0) {
        throw "Installing Rust Android targets failed with exit code $LASTEXITCODE."
    }
}

# The backend now pulls in openh264-sys2, whose build script compiles
# hundreds of C/C++ translation units through cc-rs. Rustc's per-target
# LINKER setting alone is not enough: cc-rs must be told to use the NDK
# clang/clang++ wrappers plus llvm-ar/llvm-ranlib, and the NDK location
# must be exported so cc-rs can locate its binutils for each target.
$env:ANDROID_NDK_HOME = $NdkDirectory
$env:ANDROID_NDK_ROOT = $NdkDirectory

$Archiver = Join-Path $NdkBin "llvm-ar.exe"
$Ranlib = Join-Path $NdkBin "llvm-ranlib.exe"
foreach ($Tool in @($Archiver, $Ranlib)) {
    if (-not (Test-Path -LiteralPath $Tool)) {
        throw "NDK binutils are missing ('$Tool'). Reinstall the NDK toolchain and retry."
    }
}

foreach ($Target in $Targets) {
    $LinkerPath = Join-Path $NdkBin $Target.Linker
    $CxxLinker = $Target.Linker -replace '-clang\.cmd$', '-clang++.cmd'
    $CompilerPathCpp = Join-Path $NdkBin $CxxLinker
    if (-not (Test-Path -LiteralPath $LinkerPath)) {
        throw "NDK linker for '$($Target.Triple)' was not found at '$LinkerPath'."
    }
    if (-not (Test-Path -LiteralPath $CompilerPathCpp)) {
        throw "NDK C++ compiler for '$($Target.Triple)' was not found at '$CompilerPathCpp'."
    }

    $TargetEnvKey = $Target.Triple.ToUpperInvariant().Replace('-', '_')
    Set-Item -Path "Env:CARGO_TARGET_${TargetEnvKey}_LINKER" -Value $LinkerPath
    Set-Item -Path "Env:CC" -Value $LinkerPath
    Set-Item -Path "Env:CXX" -Value $CompilerPathCpp
    Set-Item -Path "Env:AR" -Value $Archiver
    Set-Item -Path "Env:RANLIB" -Value $Ranlib

    # openh264's Android C++ objects use libc++_shared. NDK clang ignores the
    # previous -static-libstdc++ flag, so leave the runtime dynamic and package
    # the matching ABI-specific NDK library beside the backend .so.
    Set-Item -Path "Env:CARGO_TARGET_${TargetEnvKey}_RUSTFLAGS" `
        -Value "-C link-arg=-lc++_shared"

    Write-Host "Building Rust Android library for $($Target.Abi)..." -ForegroundColor Cyan
    & cargo build --release --manifest-path $ManifestPath --target $Target.Triple
    if ($LASTEXITCODE -ne 0) {
        throw "Rust build for '$($Target.Triple)' failed with exit code $LASTEXITCODE."
    }

    $BuiltLibrary = Join-Path $RustTargetRoot "$($Target.Triple)\release\libmlrc_accs_backend.so"
    if (-not (Test-Path -LiteralPath $BuiltLibrary)) {
        throw "Rust build completed but did not produce '$BuiltLibrary'."
    }

    $AbiDirectory = Join-Path $JniLibsPath $Target.Abi
    New-Item -ItemType Directory -Path $AbiDirectory -Force | Out-Null
    Copy-Item -LiteralPath $BuiltLibrary -Destination (Join-Path $AbiDirectory "libmlrc_accs_backend.so") -Force

    $CxxRuntime = Join-Path $NdkDirectory "toolchains\llvm\prebuilt\windows-x86_64\sysroot\usr\lib\$($Target.NdkTriple)\libc++_shared.so"
    if (-not (Test-Path -LiteralPath $CxxRuntime)) {
        throw "NDK C++ runtime was not found for '$($Target.Abi)' at '$CxxRuntime'."
    }
    Copy-Item -LiteralPath $CxxRuntime -Destination (Join-Path $AbiDirectory "libc++_shared.so") -Force
}

Write-Host "Android Rust libraries built and packaged in '$JniLibsPath'." -ForegroundColor Green
