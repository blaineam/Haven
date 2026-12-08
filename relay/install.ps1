<#
  Haven relay — one-command setup for Windows (x86-64 and Arm64).

  Installs the `haven-relay.exe` static binary and registers a Scheduled Task so it
  RELAUNCHES AUTOMATICALLY ON EVERY LOGON/REBOOT — a true always-on circle mailbox, no
  window, no service account needed. Everything it stores is end-to-end sealed to your
  circle, so the relay can never read anything.

    # PowerShell (no admin needed):
    irm https://wemiller.com/apps/haven/relay/install.ps1 | iex
    # then, once, paste the link the app shows you:
    haven-relay run --link "haven-relay://circle#...."
    # it's now registered to start on every reboot.

  Re-run any time to update the binary.
#>
[CmdletBinding()]
param(
  [string]$Repo = $(if ($env:HAVEN_RELAY_REPO) { $env:HAVEN_RELAY_REPO } else { "blaineam/haven" }),
  [string]$Store = $(if ($env:HAVEN_RELAY_DATA) { $env:HAVEN_RELAY_DATA } else { "" }),  # custom storage path
  [switch]$NoAutostart
)
$ErrorActionPreference = "Stop"
# Threaded into the relay commands so storage dir, auto-start, and the link all agree.
$dataArgs = @()
if ($Store -ne "") { $dataArgs = @("--data", $Store) }

# ── Pick the right prebuilt for this machine's architecture ──────────────────────────────
$arch = $env:PROCESSOR_ARCHITECTURE
switch ($arch) {
  "AMD64" { $target = "x86_64-pc-windows-msvc" }
  "ARM64" { $target = "aarch64-pc-windows-msvc" }
  "x86"   { $target = "x86_64-pc-windows-msvc" }  # 32-bit shell on 64-bit Windows
  default { Write-Error "No prebuilt haven-relay for Windows/$arch. Build from source: cargo build --release -p haven-relay"; return }
}

$dir = Join-Path $env:LOCALAPPDATA "Haven"
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$exe = Join-Path $dir "haven-relay.exe"
$url = "https://github.com/$Repo/releases/latest/download/haven-relay-$target.exe"

Write-Host "▸ Downloading haven-relay ($target)…"
# Download beside the target, CHECK it against the release's SHA256SUMS, and only then move it into
# place: a download that does not match is deleted and nothing is installed or run. (Windows
# PowerShell has no Ed25519; the release signature is checked by the relay itself on every later
# update, and `gh attestation verify` can check this file by hand.)
$new = "$exe.new"
$sumsUrl = "https://github.com/$Repo/releases/latest/download/SHA256SUMS"
try {
  Invoke-WebRequest -Uri $url -OutFile $new -UseBasicParsing
  $sums = (Invoke-WebRequest -Uri $sumsUrl -UseBasicParsing).Content
} catch {
  Remove-Item -Force -ErrorAction SilentlyContinue $new
  Write-Error "Could not download a prebuilt binary and its checksum list (no release asset yet for $target?).`n  Build from source:  cargo build --release -p haven-relay"
  return
}
$assetName = "haven-relay-$target.exe"
$want = $null
foreach ($line in ($sums -split "`r?`n")) {
  $parts = $line.Trim() -split "\s+", 2
  if ($parts.Count -eq 2 -and ($parts[1].TrimStart("*") -eq $assetName)) { $want = $parts[0].ToLower(); break }
}
$got = (Get-FileHash -Algorithm SHA256 -Path $new).Hash.ToLower()
if (-not $want -or $want -ne $got) {
  Remove-Item -Force -ErrorAction SilentlyContinue $new
  Write-Error "The download does not match the release's checksum list (got $got). Nothing was installed."
  return
}
Move-Item -Force -Path $new -Destination $exe
Write-Host "✓ Checksum verified."

# Put it on PATH for this user (so `haven-relay` works in new shells).
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if ($userPath -notlike "*$dir*") {
  [Environment]::SetEnvironmentVariable("Path", "$userPath;$dir", "User")
  $env:Path += ";$dir"
}

# ── Reboot survival: let the binary register the Scheduled Task (platform-detected, threads the
#    storage path, and only starts once a circle is linked) ─────────────────────────────────
if (-not $NoAutostart) {
  & $exe service install @dataArgs
}

Write-Host ""
Write-Host "═══════════════════════════════════════════════════════════════"
Write-Host "✓ Installed: $exe"
Write-Host ""
Write-Host "Make it your circle's mailbox in two steps:"
Write-Host "  1. In the Haven app:  You -> Relay -> add a relay. Copy the haven-relay:// link."
Write-Host "  2. Open a NEW PowerShell window and run once:"
if ($Store -ne "") {
  Write-Host "       haven-relay run --link `"haven-relay://circle#....`" --data `"$Store`""
} else {
  Write-Host "       haven-relay run --link `"haven-relay://circle#....`""
}
Write-Host ""
Write-Host "After that it relaunches automatically on every reboot (Scheduled Task 'HavenRelay')."
Write-Host "  • Start it now without rebooting:   schtasks /Run /TN HavenRelay"
Write-Host "  • Stop auto-start:                  schtasks /Delete /TN HavenRelay /F"
Write-Host "Updates: the relay checks for signed releases and tells you when one is out"
Write-Host "  (haven-relay update --check). To update, stop it and re-run this installer."
Write-Host "The relay only ever moves ciphertext. It cannot read your circle's content."
Write-Host "═══════════════════════════════════════════════════════════════"
