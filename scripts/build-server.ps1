<#
.SYNOPSIS
    Native Windows build & packaging script for `libghostty-vt` + `fugue-server.exe`.
.EXAMPLE
    .\scripts\build-server.ps1 -Arch x86_64
    .\scripts\build-server.ps1 -Arch arm64 -Static
#>
param(
    [ValidateSet("x86_64", "arm64")]
    [string]$Arch = "x86_64",
    [switch]$Static,
    [switch]$RunTests
)

$ErrorActionPreference = "Stop"
$RepoDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$GhosttySrc = Join-Path $RepoDir ".cache\ghostty"
$VtOut = Join-Path $RepoDir ".cache\ghostty-vt-windows-$Arch"
$DistDir = Join-Path $RepoDir "dist\server\windows-$Arch"

$Zig = Get-Command zig -ErrorAction SilentlyContinue
if (-not $Zig) {
    throw "zig (0.17.0) not found on PATH. Install Zig 0.17.0 before building libghostty-vt."
}

if (-not (Test-Path (Join-Path $GhosttySrc ".git"))) {
    New-Item -ItemType Directory -Force -Path (Split-Path $GhosttySrc) | Out-Null
    Write-Host "==> Cloning Ghostty (pinned commit 93967b7f9478e94dcbb42125c8a90f34feb40d75)"
    git clone --filter=blob:none --no-checkout https://github.com/ghostty-org/ghostty.git $GhosttySrc
    git -C $GhosttySrc fetch origin 93967b7f9478e94dcbb42125c8a90f34feb40d75 --depth=1
    git -C $GhosttySrc checkout 93967b7f9478e94dcbb42125c8a90f34feb40d75
    $Patch = Join-Path $RepoDir "scripts\patches\ghostty-readline-resize.patch"
    if (Test-Path $Patch) {
        git -C $GhosttySrc apply $Patch
    }
}

$ZigTarget = if ($Arch -eq "arm64") { "aarch64-windows-msvc" } else { "x86_64-windows-msvc" }
Write-Host "==> Building libghostty-vt ($ZigTarget) -> $VtOut"
Push-Location $GhosttySrc
try {
    & zig build -Demit-lib-vt=true -Demit-xcframework=false "-Dtarget=$ZigTarget" -Doptimize=ReleaseFast --prefix $VtOut
} finally {
    Pop-Location
}

$env:FUGUE_GHOSTTY_VT_DIR = $VtOut
$env:FUGUE_GHOSTTY_STATIC = if ($Static) { "1" } else { "0" }
if (-not $Static) {
    $env:PATH = "$(Join-Path $VtOut 'bin');$env:PATH"
}

Push-Location (Join-Path $RepoDir "server")
try {
    if ($RunTests) {
        Write-Host "==> Running Rust workspace tests on Windows ($Arch)"
        python (Join-Path $PSScriptRoot "cargo-test.py")
        # PowerShell goes on after a program that failed.
        if ($LASTEXITCODE) { throw "The server's tests failed." }
    }
    Write-Host "==> Building release fugue-server.exe"
    cargo build --release --bin fugue-server --bin fugue-host --bin fugue
    if ($LASTEXITCODE) { throw "The release build failed." }
} finally {
    Pop-Location
}

New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
Copy-Item -Force (Join-Path $RepoDir "server\target\release\fugue-server.exe") $DistDir
Copy-Item -Force (Join-Path $RepoDir "server\target\release\fugue-host.exe") (Join-Path $DistDir "Fugue Host.exe")
# The `fugue` CLI beside the server: its terminals find it there.
Copy-Item -Force (Join-Path $RepoDir "server\target\release\fugue.exe") $DistDir
if (-not $Static -and (Test-Path (Join-Path $VtOut "bin\ghostty-vt.dll"))) {
    Copy-Item -Force (Join-Path $VtOut "bin\ghostty-vt.dll") $DistDir
}
Write-Host "==> Packaged Windows server in $DistDir"
