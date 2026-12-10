# GCPilot cross-platform (Tauri) - one-time setup + build for Windows 11.
# Run in PowerShell:  powershell -ExecutionPolicy Bypass -File .\setup.ps1 dev   (or ... build)
# (Windows' default policy, Restricted, refuses a plain ./setup.ps1.)
# ASCII only: Windows PowerShell 5.1 reads this BOM-less file as Windows-1252 (test_windows_scripts.sh).
param([string]$Task = "dev")
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

Write-Host "== GCPilot (Tauri) setup - Windows =="

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
  Write-Host "Rust not found. Install from https://rustup.rs (or: winget install Rustlang.Rustup)"
  exit 1
}

# Windows 11 ships WebView2; nothing to install. gcloud CLI must be on PATH for auth.

# Via cmd: under "Stop", PowerShell 5.1 turns cargo's "no such command: tauri" on stderr into an abort.
cmd /c "cargo tauri --version >nul 2>&1"
if ($LASTEXITCODE -ne 0) {
  Write-Host "Installing tauri-cli (v2)..."
  cargo install tauri-cli --version "^2.0" --locked
}

switch ($Task) {
  "dev"   { Write-Host "Launching dev build..."; cargo tauri dev }
  "build" { Write-Host "Building release .exe / installer..."; cargo tauri build }
  default { Write-Host "usage: ./setup.ps1 [dev|build]"; exit 1 }
}
