<#
.SYNOPSIS
  Show the health of every local-model backend on this machine.
#>
$LMS = Join-Path $env:USERPROFILE '.lmstudio\bin\lms.exe'

function Test-Endpoint {
  param([string]$Name, [string]$Uri)
  try {
    $null = Invoke-RestMethod -Uri $Uri -TimeoutSec 5
    [pscustomobject]@{ Service = $Name; Status = 'UP'; Endpoint = $Uri }
  } catch {
    [pscustomobject]@{ Service = $Name; Status = 'DOWN'; Endpoint = $Uri }
  }
}

Write-Host "`n=== Backends ===" -ForegroundColor Cyan
@(
  Test-Endpoint 'Ollama'      'http://127.0.0.1:11434/api/tags'
  Test-Endpoint 'LM Studio'   'http://127.0.0.1:1234/v1/models'
  Test-Endpoint 'Open WebUI'  'http://127.0.0.1:3838/health'
) | Format-Table -AutoSize

Write-Host "=== Ollama models ===" -ForegroundColor Cyan
try { ollama list } catch { Write-Host '  (ollama unavailable)' -ForegroundColor DarkGray }

Write-Host "`n=== LM Studio: loaded in RAM ===" -ForegroundColor Cyan
if (Test-Path $LMS) { & $LMS ps } else { Write-Host '  (lms not found)' -ForegroundColor DarkGray }

Write-Host "`n=== Open WebUI container ===" -ForegroundColor Cyan
try {
  docker ps --filter name=open-webui --format '{{.Names}}  {{.Status}}  {{.Ports}}'
} catch { Write-Host '  (docker unavailable)' -ForegroundColor DarkGray }

Write-Host "`nChat UI: http://localhost:3838" -ForegroundColor Green
Write-Host "CLI:     ask `"your question`"   |   ask -t code `"...`"   |   ask -ListTiers`n" -ForegroundColor Green
