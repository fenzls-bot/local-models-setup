<#
.SYNOPSIS
  Install (or remove) the logon scheduled tasks that start LM Studio and Ollama.

.DESCRIPTION
  Both services start from scheduled tasks rather than the usual mechanisms,
  for two different reasons found on this machine:

  LM STUDIO - it has a setting, Settings (Ctrl + ,) -> "Start local LLM service
  on login". While that setting is OFF, LM Studio does not merely ignore
  autostart, it actively DELETES its own HKCU\...\Run entry on launch:

      'LoginItemSync': !enableLocalService ? <remove startup item> : <sync it>

  so a hand-written Run entry gets stripped and the server silently stops
  starting at login.

  OLLAMA - its Startup-folder shortcut is slow. Measured on the 2026-11-29
  reboot: Ollama took 12.2 minutes to start listening, while the LM Studio
  scheduled task managed 2.5 minutes. `ask` defaults to Ollama, so that was a
  12-minute window where the main command failed after every login.

  This script removes the Run entry and moves the Startup shortcut aside, so
  nothing launches twice at logon.

.EXAMPLE
  .\Install-Autostart.ps1
.EXAMPLE
  .\Install-Autostart.ps1 -Uninstall
#>
[CmdletBinding()]
param(
  [string]$LmStudioExe = 'C:\Program Files\LM Studio\LM Studio.exe',
  [string]$OllamaExe   = "$env:LOCALAPPDATA\Programs\Ollama\ollama app.exe",
  [string]$BackupDir   = "$env:USERPROFILE\Backups",
  [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$runKey    = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
$startupLnk = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\Ollama.lnk'
$user = "$env:USERDOMAIN\$env:USERNAME"

if ($Uninstall) {
  foreach ($n in 'LM Studio Local Server', 'Ollama Server') {
    Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Removed task '$n'." -ForegroundColor Yellow
  }
  Write-Host "Restore Ollama's Startup shortcut from $BackupDir if you want it back." -ForegroundColor DarkGray
  return
}

function New-LogonTask {
  param([string]$Name, [string]$Exe, [string]$Args = '', [string]$WorkDir, [string]$Why)
  if (-not (Test-Path $Exe)) { Write-Warning "Skipping '$Name': $Exe not found"; return }
  Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue
  $a = if ($Args) { New-ScheduledTaskAction -Execute $Exe -Argument $Args -WorkingDirectory $WorkDir }
       else       { New-ScheduledTaskAction -Execute $Exe -WorkingDirectory $WorkDir }
  Register-ScheduledTask -TaskName $Name -Action $a `
    -Trigger   (New-ScheduledTaskTrigger -AtLogOn -User $user) `
    -Principal (New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited) `
    -Settings  (New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                  -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew) `
    -Description $Why | Out-Null
  Write-Host "Registered '$Name'." -ForegroundColor Green
}

New-LogonTask -Name 'LM Studio Local Server' -Exe $LmStudioExe -Args '--run-as-service' `
  -WorkDir (Split-Path $LmStudioExe -Parent) `
  -Why "Starts LM Studio's local LLM server headlessly at logon. Used because LM Studio deletes its own Run registry entry while 'Start local LLM service on login' is off."

New-LogonTask -Name 'Ollama Server' -Exe $OllamaExe -WorkDir (Split-Path $OllamaExe -Parent) `
  -Why 'Starts the Ollama server at logon. Replaces the Startup-folder shortcut, which took 12.2 minutes to fire after a reboot on 2026-11-29.'

# --- stop anything else launching these at logon ---
if ((Get-ItemProperty $runKey -ErrorAction SilentlyContinue).PSObject.Properties |
      Where-Object { $_.Value -like '*LM Studio*' }) {
  Remove-ItemProperty -Path $runKey -Name 'electron.app.LM Studio' -ErrorAction SilentlyContinue
  Write-Host 'Removed the LM Studio Run registry entry (the task replaces it).' -ForegroundColor DarkGray
}

if (Test-Path $startupLnk) {
  if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null }
  $dest = Join-Path $BackupDir ("Ollama.lnk.disabled-" + (Get-Date -Format 'yyyyMMdd'))
  Move-Item $startupLnk $dest -Force
  Write-Host "Moved Ollama's Startup shortcut to $dest (the task replaces it)." -ForegroundColor DarkGray
}

Get-ScheduledTask | Where-Object { $_.TaskName -in 'LM Studio Local Server','Ollama Server' } |
  Select-Object TaskName, State | Format-Table -AutoSize
Write-Host "Verify after a reboot with: .\setup\Verify-Stack.ps1" -ForegroundColor DarkGray
