# Agent Relay desktop: Windows pre-check. Read-only. Run in PowerShell on a
# pilot machine, as the user who will use the app:
#
#   powershell -ExecutionPolicy Bypass -File .\windows-check.ps1 -Setup .\<the Setup.exe> -Allowlist .\windows-allowlist.csv
#
# 1. Checks the downloaded Setup.exe against the allowlist hashes.
# 2. Shows whether AppLocker (if configured) would let this user run the
#    installer and, if installed, the app.
# 3. If the app is installed, checks every installed .exe/.dll against the
#    allowlist (to catch a different or tampered build).
param(
  [Parameter(Mandatory = $true)][string]$Setup,
  [Parameter(Mandatory = $true)][string]$Allowlist
)
$ErrorActionPreference = 'Stop'
$rows = Import-Csv -Path $Allowlist
$problems = 0

# 1. Installer hash
$setupHash = (Get-FileHash -Algorithm SHA256 -Path $Setup).Hash.ToLower()
$match = $rows | Where-Object { $_.kind -eq 'installer' -and $_.sha256 -eq $setupHash } | Select-Object -First 1
if ($match) { Write-Host "OK       installer matches ($($match.arch)): $setupHash"; $arch = $match.arch }
else { Write-Host "FAIL     installer hash $setupHash is not in the allowlist: wrong or tampered download"; $problems++; $arch = $null }

# 2. AppLocker (only meaningful if their IT uses it)
function Test-Run([string]$Path) {
  try {
    $policy = Get-AppLockerPolicy -Effective -ErrorAction Stop
    $r = $policy | Test-AppLockerPolicy -Path $Path -User $env:USERNAME -ErrorAction Stop
    return $r.PolicyDecision
  } catch { return "unknown ($($_.Exception.Message))" }
}
$d = Test-Run (Resolve-Path $Setup).Path
Write-Host "INFO     AppLocker decision for the installer: $d"
if ($d -like 'Denied*') { $problems++ }

# 3. Installed app, if present
$root = Join-Path $env:LOCALAPPDATA 'Programs\AgentRelay'
$tree = Get-ChildItem -Path $root -Directory -ErrorAction SilentlyContinue |
  ForEach-Object { Get-ChildItem -Path $_.FullName -Directory -Filter 'AgentRelay-Windows-*' -ErrorAction SilentlyContinue } |
  Sort-Object FullName | Select-Object -Last 1
if (-not $tree) {
  Write-Host "INFO     app not installed yet under $root (install, then rerun for the app checks)"
} else {
  $exe = Join-Path $tree.FullName 'bin\agent-relay.exe'
  if (Test-Path $exe) {
    $d = Test-Run $exe
    Write-Host "INFO     AppLocker decision for the app: $d"
    if ($d -like 'Denied*') { $problems++ }
  }
  $treeArch = $tree.Name -replace '^AgentRelay-Windows-', ''
  $want = @{}
  $rows | Where-Object { $_.kind -eq 'installed' -and $_.arch -eq $treeArch } | ForEach-Object { $want[$_.file.ToLower()] = $_.sha256 }
  $bad = 0; $seen = 0
  Get-ChildItem -Path $tree.FullName -Recurse -File -Include *.exe, *.dll | ForEach-Object {
    $seen++
    $rel = (Join-Path $tree.Name $_.FullName.Substring($tree.FullName.Length + 1)).ToLower()
    $h = (Get-FileHash -Algorithm SHA256 -Path $_.FullName).Hash.ToLower()
    if (-not $want.ContainsKey($rel)) { Write-Host "FAIL     not in the allowlist: $rel"; $bad++ }
    elseif ($want[$rel] -ne $h) { Write-Host "FAIL     hash differs: $rel"; $bad++ }
  }
  if ($bad -eq 0) { Write-Host "OK       $seen installed files match the allowlist ($treeArch)" } else { $problems += $bad }
}

Write-Host ''
if ($problems -eq 0) { Write-Host 'No problems found. SmartScreen may still warn: More info > Run anyway.'; exit 0 }
Write-Host "$problems problem(s). Send this output to your Agent Relay contact."; exit 1
