<#
.SYNOPSIS
  Install (or remove) the scheduled task that starts LM Studio's local server at logon.

.DESCRIPTION
  LM Studio has a setting, Settings (Ctrl + ,) -> "Start local LLM service on
  login". While that setting is OFF, LM Studio does not just ignore autostart --
  it actively DELETES its own HKCU\...\Run entry on launch:

      'LoginItemSync': !enableLocalService ? <remove startup item> : <sync it>

  So a hand-written Run entry gets stripped and the server silently stops
  starting at login. A scheduled task sits outside that sync loop.

  This script deliberately removes the Run entry: with both in place LM Studio
  launches twice at logon, and the second launch pops a window instead of
  staying headless.

.EXAMPLE
  .\Install-LMStudioAutostart.ps1
.EXAMPLE
  .\Install-LMStudioAutostart.ps1 -Uninstall
#>
[CmdletBinding()]
param(
  [string]$TaskName = 'LM Studio Local Server',
  [string]$ExePath  = 'C:\Program Files\LM Studio\LM Studio.exe',
  [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$runKey = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'

if ($Uninstall) {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Write-Host "Removed scheduled task '$TaskName'." -ForegroundColor Yellow
  Write-Host "LM Studio will only autostart if you tick Settings -> 'Start local LLM service on login'." -ForegroundColor DarkGray
  return
}

if (-not (Test-Path $ExePath)) { throw "LM Studio not found at $ExePath" }

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue

$user = "$env:USERDOMAIN\$env:USERNAME"
Register-ScheduledTask -TaskName $TaskName `
  -Action    (New-ScheduledTaskAction -Execute $ExePath -Argument '--run-as-service') `
  -Trigger   (New-ScheduledTaskTrigger -AtLogOn -User $user) `
  -Principal (New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited) `
  -Settings  (New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew) `
  -Description "Starts LM Studio's local LLM server headlessly at logon. Used because LM Studio deletes its own Run registry entry while 'Start local LLM service on login' is off." | Out-Null

Write-Host "Registered scheduled task '$TaskName'." -ForegroundColor Green

# Avoid a double launch at logon.
if ((Get-ItemProperty $runKey -ErrorAction SilentlyContinue).PSObject.Properties |
      Where-Object { $_.Value -like '*LM Studio*' }) {
  Remove-ItemProperty -Path $runKey -Name 'electron.app.LM Studio' -ErrorAction SilentlyContinue
  Write-Host "Removed the LM Studio Run registry entry (the task replaces it)." -ForegroundColor DarkGray
}

Get-ScheduledTask -TaskName $TaskName | Select-Object TaskName, State | Format-Table -AutoSize
Write-Host "Check it later with: Get-ScheduledTaskInfo -TaskName '$TaskName'  (LastTaskResult 0 = ok)" -ForegroundColor DarkGray
