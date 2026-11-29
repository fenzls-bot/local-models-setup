<#
.SYNOPSIS
  Health-check the whole local-models stack. Safe to run any time.

.DESCRIPTION
  Written to be useful after a reboot, when nobody is watching: it waits for
  services rather than assuming they are already up, then writes a report.

.EXAMPLE
  .\Verify-Stack.ps1
.EXAMPLE
  .\Verify-Stack.ps1 -WaitMinutes 6 -ReportPath %USERPROFILE%\local-models-health.txt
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

# --- 1. LM Studio autostart task ---
$t = Get-ScheduledTask -TaskName 'LM Studio Local Server' -ErrorAction SilentlyContinue
if ($t) {
  $i = Get-ScheduledTaskInfo -TaskName 'LM Studio Local Server'
  Say ("[{0}] autostart task   : state={1} lastRun={2} result={3}" -f (Score ($i.LastTaskResult -eq 0)), $t.State, $i.LastRunTime, $i.LastTaskResult)
} else {
  Say ("[{0}] autostart task   : NOT REGISTERED" -f (Score $false))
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
