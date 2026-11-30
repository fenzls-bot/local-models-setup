<#
.SYNOPSIS
  Recreate the Open WebUI container with the correct, working configuration.

.DESCRIPTION
  Captures every fault found on this machine on 2026-11-29:

   1. WRONG IMAGE. 'openwebui/open-webui' on Docker Hub is a DIFFERENT lineage
      from the official 'ghcr.io/open-webui/open-webui', with a different
      Alembic migration history. Pointed at the real database it dies with
      "Can't locate revision identified by ...". Every container on this box
      that used the Docker Hub image was broken; every ghcr.io one worked.

   2. WRONG VOLUME. The real account and chat history live in the named volume
      'open-webui'. The broken containers had NO volume and held empty
      databases - they are not the source of truth.

   3. WRONG PORT. The broken container mapped host 3000 to container 8089, but
      the app listens on 8080, so it was unreachable even when running. 3838
      also avoids the node/dev servers that claim 3000 on this box.

   4. NO RESTART POLICY, so it died with every Docker Desktop restart.

   5. PERSISTED BACKEND URL. OPENAI_API_BASE_URL is a PersistentConfig value:
      once it is in the database the environment variable is ignored. It has
      to be repaired in the database, which this script does.

.EXAMPLE
  .\Recreate-OpenWebUI.ps1
.EXAMPLE
  .\Recreate-OpenWebUI.ps1 -Port 8089 -Image ghcr.io/open-webui/open-webui:v0.12.3
#>
[CmdletBinding()]
param(
  # 3838, not 3000: node/dev servers on this box routinely claim 3000, and the
  # previously working containers here already used 3838.
  [int]$Port = 3838,

  [string]$Name = 'open-webui',

  # The volume holding the real account and chat history.
  [string]$Volume = 'open-webui',

  # MUST be ghcr.io - see note 1 above.
  [string]$Image = 'ghcr.io/open-webui/open-webui:latest',

  [string]$LmStudioUrl = 'http://host.docker.internal:1234/v1',
  [string]$OllamaUrl   = 'http://host.docker.internal:11434',

  # Without a default, Open WebUI picks whichever model the backend returns
  # first - which is how a 71 GB model that cannot load became the default.
  [string]$DefaultModel = 'qwen/qwen3-30b-a3b',

  # Allowlist of LM Studio models exposed in the picker. Empty = expose all.
  # Excludes nvidia/nemotron (deleted) and the nomic embedding model.
  # qwen2.5-14b-instruct-1m is included again now that LM Studio's
  # defaultContextLength.type is 'custom' rather than 'max', which is what
  # made its 1M-context JIT load fail.
  [string[]]$LmStudioModels = @('qwen/qwen3-30b-a3b', 'qwen/qwen3-coder-30b',
                                'qwen/qwen3.8-27b', 'qwen2.5-14b-instruct-1m'),

  # Skip the pre-flight backup of $Volume (not recommended).
  [switch]$NoBackup,

  [string]$BackupDir = "$env:USERPROFILE\Backups"
)

$ErrorActionPreference = 'Stop'

# docker writes progress to stderr. Under $ErrorActionPreference='Stop',
# PowerShell 5.1 turns that stderr into a terminating error even on success.
# Args are passed as one array so PowerShell cannot mistake '-e' for a
# common parameter such as -ErrorAction.
function Invoke-Docker {
  param([Parameter(Mandatory)][string[]]$DockerArgs, [switch]$Quiet)
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $out = & docker @DockerArgs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
      throw "docker $($DockerArgs -join ' ') failed (exit $LASTEXITCODE):`n$out"
    }
    if (-not $Quiet) { return $out }
  }
  finally { $ErrorActionPreference = $prev }
}

Write-Host "Recreating '$Name' on port $Port" -ForegroundColor Cyan
Write-Host "  image:  $Image"  -ForegroundColor DarkGray
Write-Host "  volume: $Volume" -ForegroundColor DarkGray

if ($Image -notlike 'ghcr.io/*') {
  Write-Warning ("Image is not from ghcr.io. The Docker Hub 'openwebui/open-webui' image " +
                 'has an incompatible migration history and will fail against this database.')
}

$null = Invoke-Docker @('volume', 'create', $Volume)

# --- pre-flight backup: the migration below is a one-way schema upgrade ---
if (-not $NoBackup) {
  if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null }
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $tar   = "$Volume-$stamp.tar.gz"
  Write-Host "  backing up volume to $BackupDir\$tar ..." -ForegroundColor DarkGray
  $null = Invoke-Docker @('run', '--rm', '-v', "${Volume}:/data:ro", '-v', "${BackupDir}:/backup",
                          'alpine', 'tar', 'czf', "/backup/$tar", '-C', '/data', '.')
}

Write-Host '  pulling image...' -ForegroundColor DarkGray
$null = Invoke-Docker @('pull', $Image)

if ((Invoke-Docker @('ps', '-aq', '--filter', "name=^$Name$")).Trim()) {
  Write-Host '  removing existing container...' -ForegroundColor DarkGray
  $null = Invoke-Docker @('rm', '-f', $Name)
}

$runArgs = @(
  'run', '-d',
  '--name', $Name,
  '--restart', 'unless-stopped',
  '-p', "${Port}:8080",
  '-v', "${Volume}:/app/backend/data",
  '--add-host=host.docker.internal:host-gateway',
  '-e', 'ENABLE_OLLAMA_API=true',
  '-e', "OLLAMA_BASE_URL=$OllamaUrl",
  '-e', 'ENABLE_OPENAI_API=true',
  '-e', "OPENAI_API_BASE_URL=$LmStudioUrl",
  '-e', 'OPENAI_API_KEY=lm-studio',
  '-e', 'SCARF_NO_ANALYTICS=true',
  '-e', 'DO_NOT_TRACK=true',
  '-e', 'ANONYMIZED_TELEMETRY=false',
  $Image
)
$null = Invoke-Docker $runArgs

Write-Host '  waiting for health (first start runs schema migrations)...' -ForegroundColor DarkGray
$healthy = $false
foreach ($i in 1..72) {
  try { $null = Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 5; $healthy = $true; break }
  catch { Start-Sleep -Seconds 5 }
}
if (-not $healthy) {
  Write-Warning "Container did not become healthy. Check:  docker logs $Name"
  return
}

# OPENAI_API_BASE_URL is a PersistentConfig value: once it is in the database,
# the environment variable is ignored. Force it to LM Studio.
Write-Host '  repairing persisted backend URLs in the database...' -ForegroundColor DarkGray
$null = Invoke-Docker @('stop', $Name)

$modelIdsJson = ($LmStudioModels | ConvertTo-Json -Compress)
if ($LmStudioModels.Count -eq 1) { $modelIdsJson = "[$modelIdsJson]" }   # PS unwraps single-element arrays
if ($LmStudioModels.Count -eq 0) { $modelIdsJson = '[]' }

$py = @"
import sqlite3, json
c = sqlite3.connect('/data/webui.db')
def setk(k, v):
    c.execute("update config set value=?, updated_at=strftime('%s','now') where key=?",
              (json.dumps(v), k))
setk('openai.enable', True)
setk('openai.api_base_urls', ['$LmStudioUrl'])
setk('openai.api_keys', ['lm-studio'])
setk('ollama.enable', True)
setk('ollama.base_urls', ['$OllamaUrl'])
setk('ui.default_models', '$DefaultModel')
setk('openai.api_configs', {'0': {'enable': True, 'prefix_id': '', 'tags': [],
                                  'model_ids': $modelIdsJson}})
c.commit()
for k, v in c.execute("select key, value from config where key like 'openai.api_base%' or key like 'ollama.base%'"):
    print('   ', k, '=', v)
print('    users =', c.execute('select count(*) from user').fetchone()[0],
      '| chats =', c.execute('select count(*) from chat').fetchone()[0])
"@

$tmp = Join-Path $env:TEMP 'owui-fix-config.py'
Set-Content -Path $tmp -Value $py -Encoding UTF8
Invoke-Docker @('run', '--rm', '-v', "${Volume}:/data", '-v', "${tmp}:/fix.py",
                'python:3.11-slim', 'python', '/fix.py')
Remove-Item $tmp -Force -ErrorAction SilentlyContinue

$null = Invoke-Docker @('start', $Name)

Write-Host "`nOpen WebUI ready: http://localhost:$Port" -ForegroundColor Green
