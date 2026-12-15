# Standalone mx CLI installer for Windows (PowerShell 5.1+ / 7+).
# Resolves latest release via HTTP redirect (zero GitHub API quota),
# verifies SHA-256, smoke-tests `mx.exe version`, and swaps atomically.
param(
  [string]$Version = $env:MX_VERSION,
  [string]$InstallDir = $(if ($env:MX_INSTALL_DIR) { $env:MX_INSTALL_DIR } else { Join-Path $env:USERPROFILE ".local\bin" }),
  [string]$Repo = $(if ($env:MX_REPO) { $env:MX_REPO } else { "opraying/mbt-xtool" })
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Resolve-LatestTag([string]$r) {
  $req = [System.Net.HttpWebRequest]::Create("https://github.com/$r/releases/latest")
  $req.AllowAutoRedirect = $true
  $resp = $req.GetResponse()
  try {
    $finalUri = $resp.ResponseUri.AbsoluteUri
    if ($finalUri -match '/releases/tag/([^/?#]+)') {
      return $Matches[1]
    }
    throw "Unexpected latest release URL for ${r}: $finalUri"
  } finally {
    $resp.Close()
  }
}

if (-not $Version) {
  Write-Host "• Resolving latest release for $Repo..."
  $Version = Resolve-LatestTag $Repo
}

$WinArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$Triple = switch ($WinArch.ToUpperInvariant()) {
  "ARM64" { "windows-arm64" }
  default { "windows-x86_64" }
}
$Archive = "mx-$Version-$Triple.zip"
$Sums = "SHA256SUMS-cli-$Version.txt"
$BaseUrl = "https://github.com/$Repo/releases/download/$Version"
$TmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("mx-install-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null

try {
  Write-Host "• Downloading $Archive ($Version)..."
  $ArchivePath = Join-Path $TmpDir $Archive
  $SumsPath = Join-Path $TmpDir $Sums
  Invoke-WebRequest -Uri "$BaseUrl/$Archive" -OutFile $ArchivePath
  Invoke-WebRequest -Uri "$BaseUrl/$Sums" -OutFile $SumsPath

  $Expected = $null
  foreach ($line in Get-Content $SumsPath) {
    $parts = $line.Trim() -split '\s+'
    if ($parts.Length -ge 2 -and ($parts[1] -eq $Archive -or $parts[1] -eq "*$Archive")) {
      $Expected = $parts[0].ToLowerInvariant()
      break
    }
  }
  if (-not $Expected) { throw "Checksum entry for $Archive not found in $Sums" }

  $Actual = (Get-FileHash -Algorithm SHA256 -Path $ArchivePath).Hash.ToLowerInvariant()
  if ($Actual -ne $Expected) { throw "SHA-256 mismatch: expected $Expected, got $Actual" }
  Write-Host "✓ SHA-256 verified ($($Expected.Substring(0,16))...)"

  $ExtractDir = Join-Path $TmpDir "extract"
  Expand-Archive -Path $ArchivePath -DestinationPath $ExtractDir -Force
  $NewExe = Join-Path $ExtractDir "mx.exe"
  if (-not (Test-Path $NewExe)) {
    $NewExe = (Get-ChildItem -Path $ExtractDir -Recurse -Filter "mx.exe" | Select-Object -First 1).FullName
  }
  if (-not $NewExe) { throw "mx.exe not found inside $Archive" }

  $VerOut = & $NewExe version
  if ($LASTEXITCODE -ne 0) { throw "Smoke test failed for downloaded mx.exe" }

  New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
  $TargetExe = Join-Path $InstallDir "mx.exe"
  $OldExe = Join-Path $InstallDir "mx.exe.old"
  if (Test-Path $OldExe) { Remove-Item -Force $OldExe -ErrorAction SilentlyContinue }
  if (Test-Path $TargetExe) { Move-Item -Force $TargetExe $OldExe }
  Copy-Item -Force $NewExe $TargetExe
  if (Test-Path $OldExe) { Remove-Item -Force $OldExe -ErrorAction SilentlyContinue }

  Write-Host "✓ Installed $VerOut -> $TargetExe"
} finally {
  Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
}
