<#
.SYNOPSIS
  Install the `ask` and `localmodels-status` commands into your PowerShell profile.
.DESCRIPTION
  Idempotent: re-running replaces the managed block rather than appending to it.
#>
[CmdletBinding()]
param([switch]$Uninstall)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

$begin = '# >>> local-models setup >>>'
$end   = '# <<< local-models setup <<<'

$block = @"
$begin
`$LocalModelsRoot = '$root'
function ask { & (Join-Path `$LocalModelsRoot 'ask.ps1') @args }
function localmodels-status { & (Join-Path `$LocalModelsRoot 'status.ps1') @args }
Set-Alias lmstatus localmodels-status
$end
"@

# Install into every PowerShell edition present on this machine.
$profiles = @()
$profiles += $PROFILE.CurrentUserAllHosts
$pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
if ($pwsh) {
  $p7 = & $pwsh.Source -NoProfile -Command '$PROFILE.CurrentUserAllHosts'
  if ($p7) { $profiles += $p7 }
}
$profiles = $profiles | Where-Object { $_ } | Select-Object -Unique

foreach ($p in $profiles) {
  $dir = Split-Path $p -Parent
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  if (-not (Test-Path $p))   { New-Item -ItemType File -Path $p | Out-Null }

  $content = Get-Content $p -Raw -ErrorAction SilentlyContinue
  if ($null -eq $content) { $content = '' }

  # Strip any previously managed block.
  $pattern = [regex]::Escape($begin) + '[\s\S]*?' + [regex]::Escape($end)
  $content = [regex]::Replace($content, $pattern, '').TrimEnd()

  if (-not $Uninstall) {
    $content = ($content + "`r`n`r`n" + $block).TrimStart()
  }

  Set-Content -Path $p -Value $content -Encoding UTF8
  if ($Uninstall) { Write-Host "removed from $p" -ForegroundColor Yellow }
  else            { Write-Host "installed into $p" -ForegroundColor Green }
}

if (-not $Uninstall) {
  Write-Host "`nOpen a new terminal, then try:  ask `"what does chmod 755 mean`"" -ForegroundColor Cyan
}
