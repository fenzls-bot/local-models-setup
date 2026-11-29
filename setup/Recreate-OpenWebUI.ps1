<#
.SYNOPSIS
  Recreate the Open WebUI container with the correct, working configuration.

.DESCRIPTION
  Captures the three faults the previous container had:
    - port mapped to 8089 when the app listens on 8080
    - no volume, so all data lived in the container layer
    - restart policy 'no', so it died with every Docker Desktop restart

  Data lives in the named volume 'open-webui-data' and survives this script.
  Also repairs the OpenAI base URL, which Open WebUI persists in its database
  and will NOT re-read from the environment once it is stored.
#>
[CmdletBinding()]
param(
  # 3838, not 3000: this machine runs node/dev servers that routinely claim
  # 3000, and the previous working containers here used 3838 for that reason.
  [int]$Port    = 3838,
  [string]$Name = 'open-webui',
  [string]$Volume = 'open-webui-data',
  [string]$LmStudioUrl = 'http://host.docker.internal:1234/v1',
  [string]$OllamaUrl   = 'http://host.docker.internal:11434'
)

$ErrorActionPreference = 'Stop'

Write-Host "Recreating '$Name' on port $Port (data volume: $Volume)" -ForegroundColor Cyan

docker volume create $Volume | Out-Null

if (docker ps -aq --filter "name=^$Name$") {
  Write-Host "  removing existing container..." -ForegroundColor DarkGray
  docker rm -f $Name | Out-Null
}

docker run -d `
  --name $Name `
  --restart unless-stopped `
  -p "${Port}:8080" `
  -v "${Volume}:/app/backend/data" `
  --add-host=host.docker.internal:host-gateway `
  -e 'ENABLE_OLLAMA_API=true' `
  -e "OLLAMA_BASE_URL=$OllamaUrl" `
  -e 'ENABLE_OPENAI_API=true' `
  -e "OPENAI_API_BASE_URL=$LmStudioUrl" `
  -e 'OPENAI_API_KEY=lm-studio' `
  -e 'SCARF_NO_ANALYTICS=true' -e 'DO_NOT_TRACK=true' -e 'ANONYMIZED_TELEMETRY=false' `
  openwebui/open-webui:latest | Out-Null

Write-Host '  waiting for health...' -ForegroundColor DarkGray
$healthy = $false
foreach ($i in 1..60) {
  try {
    $null = Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 5
    $healthy = $true; break
  } catch { Start-Sleep -Seconds 5 }
}
if (-not $healthy) {
  Write-Warning "Container did not become healthy. Check: docker logs $Name"
  return
}

# OPENAI_API_BASE_URL is a PersistentConfig value: once it is in the database,
# the environment variable is ignored. Force it to LM Studio.
Write-Host '  repairing persisted backend URLs in the database...' -ForegroundColor DarkGray
docker stop $Name | Out-Null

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
c.commit()
for k, v in c.execute("select key, value from config where key like 'openai.api_base%' or key like 'ollama.base%'"):
    print('   ', k, '=', v)
"@

$tmp = Join-Path $env:TEMP 'owui-fix-config.py'
Set-Content -Path $tmp -Value $py -Encoding UTF8
docker run --rm -v "${Volume}:/data" -v "${tmp}:/fix.py" python:3.11-slim python /fix.py
Remove-Item $tmp -Force -ErrorAction SilentlyContinue

docker start $Name | Out-Null

Write-Host "`nOpen WebUI ready: http://localhost:$Port" -ForegroundColor Green
Write-Host 'First visit asks you to create an account; the first account is admin.' -ForegroundColor DarkGray
