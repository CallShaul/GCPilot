#!/usr/bin/env bash
# GCPilot cross-platform (Tauri) — one-time setup + build for macOS (Windows: setup.ps1).
set -euo pipefail
cd "$(dirname "$0")"

echo "== GCPilot (Tauri) setup =="

if ! command -v cargo >/dev/null 2>&1; then
  echo "Rust not found. Install it (https://rustup.rs):"
  echo "  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
  exit 1
fi

# Tauri CLI (v2) via cargo — no Node required (we ship a static frontend).
if ! cargo tauri --version >/dev/null 2>&1; then
  echo "Installing tauri-cli (v2)…"
  cargo install tauri-cli --version "^2.0" --locked
fi

case "${1:-dev}" in
  dev)   echo "Launching dev build…"; cargo tauri dev ;;
  build) echo "Building release bundle…"; cargo tauri build ;;
  *)     echo "usage: ./setup.sh [dev|build]"; exit 1 ;;
esac
