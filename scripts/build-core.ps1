$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $PSScriptRoot
cargo build --release --manifest-path (Join-Path $RootDir "rust\xtool_core\Cargo.toml")
