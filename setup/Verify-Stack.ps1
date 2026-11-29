<#
.SYNOPSIS
  Health-check the whole local-models stack. Safe to run any time.

.DESCRIPTION
  Written to be useful after a reboot, when nobody is watching: it waits for
  services rather than assuming they are already up, then writes a report.

.EXAMPLE
  .\Verify-Stack.ps1
.EXAMPLE
  .\Verify-Stack.ps1 -WaitMinutes 6 -ReportPath $env:USERPROFILE\local-models-health.txt
#>
[CmdletBinding()]
param(
  [string]$ReportPath = (Join-Path $env:USERPROFILE 'local-models-health.txt'),
  [int]$WaitMinutes = 6,
  [switch]$NoWait
)

$lines = New-Object System.Collections.Generic.List[string]
function Say($t) { $lines.Add($t); Write-Host $t }
function Probe {
  param([string]$Uri, [int]$TimeoutSec = 5)
  try { return ,(Invoke-RestMethod -Uri $Uri -TimeoutSec $TimeoutSec) } catch { return $null }
}
function WaitFor {
  param([string]$Label, [string]$Uri, [int]$Deadline)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  # do/while, not while: with -NoWait the deadline is 0 and a plain while
  # loop never probes at all, reporting healthy services as DOWN.
  do {
    $r = Probe $Uri
    if ($null -ne $r) { return @{ ok = $true; secs = [math]::Round($sw.Elapsed.TotalSeconds,1); data = $r } }
    if ($NoWait) { break }
    Start-Sleep -Seconds 5
  } while ($sw.Elapsed.TotalSeconds -lt $Deadline)
  return @{ ok = $false; secs = [math]::Round($sw.Elapsed.TotalSeconds,1); data = $null }
}

$budget = if ($NoWait) { 0 } else { $WaitMinutes * 60 }
$pass = 0; $fail = 0
function Score($ok) { if ($ok) { $script:pass++; 'PASS' } else { $script:fail++; 'FAIL' } }

Say "local-models stack health - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Say ("uptime: {0:N1} min since boot" -f ((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalMinutes)
Say ('=' * 64)

# --- 1. autostart tasks ---
# Both services start from scheduled tasks, not the Startup folder: after the
# 2026-11-29 reboot Ollama's Startup shortcut took 12.2 min to fire while the
# LM Studio task managed 2.5 min.
foreach ($tn in 'LM Studio Local Server', 'Ollama Server') {
  $t = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
  $label = ($tn -replace ' Local Server| Server', '')
  if ($t) {
    $i = Get-ScheduledTaskInfo -TaskName $tn
    # 267009 = 0x41301 = SCHED_S_TASK_RUNNING. These tasks launch long-lived
    # apps, so "still running" is the healthy steady state, NOT a failure.
    $taskOk = $i.LastTaskResult -in @(0, 267009)
    $note   = if ($i.LastTaskResult -eq 267009) { ' (running, expected)' } else { '' }
    Say ("[{0}] task {1,-11}: state={2} lastRun={3} result={4}{5}" -f (Score $taskOk), $label, $t.State, $i.LastRunTime, $i.LastTaskResult, $note)
  } else {
    Say ("[{0}] task {1,-11}: NOT REGISTERED" -f (Score $false), $label)
  }
}

# A leftover Startup-folder shortcut would double-launch at logon.
$stale = Get-ChildItem "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Startup" -ErrorAction SilentlyContinue |
         Where-Object { $_.Name -match 'Ollama|LM.?Studio' }
if ($stale) { Say ("[{0}] startup folder   : stale shortcut(s) {1} - will double-launch" -f (Score $false), ($stale.Name -join ', ')) }
else        { Say ("[{0}] startup folder   : clean (tasks own autostart)" -f (Score $true)) }

# An ENABLED task whose target no longer exists throws a Windows Script Host
# error dialog at logon. That is how a leftover OpenClaw task announced itself
# on 2026-11-29, weeks after the app was uninstalled.
#
# Resolving the target properly matters: a naive `Test-Path $_.Actions.Execute`
# reported 75 dead tasks here, all false positives - quoted paths, bare command
# names on PATH (powershell.exe), %SystemRoot% variables, and paths relative to
# the task's WorkingDirectory. The accurate count was zero.
function Resolve-TaskTarget {
  param([string]$Exec, [string]$WorkDir)
  if ([string]::IsNullOrWhiteSpace($Exec)) { return 'OK' }
  $e = [Environment]::ExpandEnvironmentVariables($Exec.Trim().Trim('"'))
  if ($e -notmatch '[\\/]' -and (Get-Command $e -ErrorAction SilentlyContinue)) { return 'OK' }
  if (Test-Path -LiteralPath $e -ErrorAction SilentlyContinue) { return 'OK' }
  if ($WorkDir) {
    $w = [Environment]::ExpandEnvironmentVariables($WorkDir.Trim().Trim('"'))
    if (Test-Path -LiteralPath (Join-Path $w $e) -ErrorAction SilentlyContinue) { return 'OK' }
  }
  return $e   # genuinely missing
}

$ghosts = @()
foreach ($t in (Get-ScheduledTask -ErrorAction SilentlyContinue)) {
  if ($t.TaskPath -like '\Microsoft\*') { continue }   # OS-managed, not ours to judge
  if ($t.State -eq 'Disabled') { continue }            # cannot fire, cannot pop a dialog
  foreach ($a in $t.Actions) {
    if ($a.CimClass.CimClassName -ne 'MSFT_TaskExecAction') { continue }
    $r = Resolve-TaskTarget $a.Execute $a.WorkingDirectory
    if ($r -ne 'OK') { $ghosts += "$($t.TaskPath)$($t.TaskName) -> $r" }
  }
}
if ($ghosts) {
  Say ("[{0}] ghost tasks      : {1} enabled task(s) point at a missing file" -f (Score $false), $ghosts.Count)
  $ghosts | ForEach-Object { Say "                      - $_" }
} else {
  Say ("[{0}] ghost tasks      : none (no enabled task targets a missing file)" -f (Score $true))
}

# --- 2. LM Studio ---
$lm = WaitFor 'LM Studio' 'http://127.0.0.1:1234/v1/models' $budget
if ($lm.ok) {
  $ids = $lm.data.data.id
  Say ("[{0}] LM Studio        : up after {1}s, {2} models" -f (Score $true), $lm.secs, $ids.Count)
  foreach ($id in $ids) { Say "                      - $id" }
} else { Say ("[{0}] LM Studio        : DOWN after {1}s" -f (Score $false), $lm.secs) }

# context setting survived
try {
  $cfg = (Get-Content "$env:USERPROFILE\.lmstudio\settings.json" -Raw | ConvertFrom-Json)
  $ctxOk = ($cfg.defaultContextLength.type -eq 'custom' -and $cfg.defaultContextLength.value -eq 16384)
  Say ("[{0}] context setting  : type={1} value={2} (want custom/16384)" -f (Score $ctxOk), $cfg.defaultContextLength.type, $cfg.defaultContextLength.value)
  Say ("      guardrails       : {0}" -f $cfg.modelLoadingGuardrails.mode)
} catch { Say ("[{0}] context setting  : could not read settings.json" -f (Score $false)) }

# --- 3. Ollama ---
$ol = WaitFor 'Ollama' 'http://127.0.0.1:11434/api/tags' $budget
if ($ol.ok) {
  Say ("[{0}] Ollama           : up after {1}s, {2} models" -f (Score $true), $ol.secs, $ol.data.models.Count)
} else { Say ("[{0}] Ollama           : DOWN after {1}s" -f (Score $false), $ol.secs) }

# --- 4. Open WebUI (Docker needs the longest) ---
$ow = WaitFor 'Open WebUI' 'http://127.0.0.1:3838/health' $budget
if ($ow.ok) {
  Say ("[{0}] Open WebUI       : up after {1}s" -f (Score $true), $ow.secs)
} else { Say ("[{0}] Open WebUI       : DOWN after {1}s" -f (Score $false), $ow.secs) }

try {
  $c = (& docker ps --filter name=open-webui --format '{{.Status}}|{{.Image}}|{{.Ports}}' 2>&1 | Out-String).Trim()
  if ($c) { Say "      container        : $c" }
} catch { }

# --- 5. Data survived ---
try {
  $py = "import sqlite3;c=sqlite3.connect('/app/backend/data/webui.db');print(c.execute('select count(*) from user').fetchone()[0],c.execute('select count(*) from chat').fetchone()[0],c.execute('select count(*) from chat_message').fetchone()[0])"
  $out = (& docker exec open-webui python -c $py 2>&1 | Out-String).Trim()
  if ($out -match '^\s*(\d+)\s+(\d+)\s+(\d+)\s*$') {
    $u,$ch,$ms = [int]$Matches[1], [int]$Matches[2], [int]$Matches[3]
    Say ("[{0}] chat data        : users={1} chats={2} messages={3}" -f (Score ($u -ge 1 -and $ch -ge 15)), $u, $ch, $ms)
  } else { Say ("[{0}] chat data        : unreadable ({1})" -f (Score $false), $out) }
} catch { Say ("[{0}] chat data        : docker exec failed" -f (Score $false)) }

# --- 6. End-to-end: a real local answer ---
try {
  $body  = @{ model='qwen3.5:4b'; messages=@(@{role='user';content='Reply with exactly: OK'}); stream=$false; think=$false } | ConvertTo-Json -Depth 6
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $r = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/chat' -Method Post -Body $bytes -ContentType 'application/json' -TimeoutSec 180
  $sw.Stop()
  $ans = ($r.message.content).Trim()
  Say ("[{0}] end-to-end ask    : {1:N1}s -> '{2}'" -f (Score ($ans.Length -gt 0)), $sw.Elapsed.TotalSeconds, $ans)
} catch { Say ("[{0}] end-to-end ask    : FAILED {1}" -f (Score $false), $_.Exception.Message) }

Say ('=' * 64)
Say ("RESULT: $pass passed, $fail failed")
if ($fail -eq 0) { Say 'Everything came back up.' } else { Say 'Something did not come back - see FAIL lines above.' }

$dir = Split-Path $ReportPath -Parent
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
$lines -join "`r`n" | Set-Content -Path $ReportPath -Encoding UTF8
Write-Host "`nreport written to $ReportPath" -ForegroundColor Cyan
if ($fail -gt 0) { exit 1 }
