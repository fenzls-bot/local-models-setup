<#
.SYNOPSIS
  Ask a local model a quick question. No cloud, no tokens, no cost.

.DESCRIPTION
  Routes a question to a local model on this machine.
  Tiers:
    fast  (default) qwen3.5:4b          via Ollama     ~1-2s  - easy questions
    mid             qwen2.5-14b         via LM Studio  ~3s    - more nuance
    big             qwen3.8-27b         via LM Studio  ~10s+  - hardest local tier
    code            qwen3-coder-30b     via LM Studio  ~10s+  - code questions

.EXAMPLE
  ask "what does chmod 755 mean"
.EXAMPLE
  ask -t code "bash one-liner to find files over 100MB"
.EXAMPLE
  Get-Content notes.txt | ask "summarize this in 3 bullets"
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
  [string[]]$Question,

  # Text piped in. Appended to the question as context.
  [Parameter(ValueFromPipeline = $true)]
  [object]$InputObject,

  [Alias('t')]
  [ValidateSet('fast', 'tiny', 'mid', 'big', 'code')]
  [string]$Tier = 'fast',

  # Let reasoning models think out loud. Slower, better on hard problems.
  [switch]$Think,

  # Show timing and model after the answer.
  [switch]$Stats,

  [int]$MaxTokens = 1024,

  # Allow a long, detailed answer. Default is terse - these are quick questions.
  [switch]$Long,

  # System prompt override. Replaces the brevity default.
  [string]$System,

  # Seconds an LM Studio model stays in RAM after its last use.
  [int]$IdleTtl = 1800,

  [switch]$ListTiers
)

begin {
  $ErrorActionPreference = 'Stop'
  $LMS = Join-Path $env:USERPROFILE '.lmstudio\bin\lms.exe'

  # Measured on this machine (warm generation, same prompt):
  #   qwen3-30b-a3b   MoE 30B-A3B   ~60 tok/s      <- default
  #   qwen3-coder-30b MoE 30B-A3B   ~59 tok/s
  #   qwen3.5:4b      dense 4B      ~50 tok/s
  #   qwen3.8-27b     dense 27B     ~23 tok/s
  #   qwen2.5-14b     dense 14B     ~23 tok/s
  # Sparse MoE wins on this hardware: unified memory is roomy but bandwidth-
  # bound, so what costs you is ACTIVE parameters, not total ones. The 30B MoE
  # (3B active) beats the dense 27B by 3.5x while being larger and smarter.
  #
  # Reasons = the model emits hidden reasoning before answering. For those,
  # ask appends /no_think unless -Think is passed: on a one-line question that
  # is 0.8s instead of 30.3s, same answer.
  $Tiers = @{
    fast = @{ Backend = 'lmstudio'; Model = 'qwen/qwen3-30b-a3b';      Context = 16384; Reasons = $true  }
    tiny = @{ Backend = 'ollama';   Model = 'qwen3.5:4b';              Context = 0;     Reasons = $true  }
    mid  = @{ Backend = 'lmstudio'; Model = 'qwen2.5-14b-instruct-1m'; Context = 16384; Reasons = $false }
    big  = @{ Backend = 'lmstudio'; Model = 'qwen/qwen3.8-27b';        Context = 16384; Reasons = $true  }
    code = @{ Backend = 'lmstudio'; Model = 'qwen/qwen3-coder-30b';    Context = 16384; Reasons = $false }
  }

  $piped = New-Object System.Collections.Generic.List[string]
}

process {
  if ($null -ne $InputObject) {
    $piped.Add((($InputObject | Out-String) -replace '\s+$', ''))
  }
}

end {
  if ($ListTiers) {
    $Tiers.GetEnumerator() | Sort-Object Name | ForEach-Object {
      [pscustomobject]@{ Tier = $_.Key; Backend = $_.Value.Backend; Model = $_.Value.Model }
    } | Format-Table -AutoSize
    return
  }

  # --- assemble the prompt: args, plus anything piped in ---
  $prompt = ''
  if ($Question) { $prompt = ($Question -join ' ').Trim() }

  if ($piped.Count -gt 0) {
    $stdin = ($piped -join "`n").Trim()
    if ($stdin) {
      if ($prompt) { $prompt = "$prompt`n`n--- input ---`n$stdin" } else { $prompt = $stdin }
    }
  }

  if (-not $prompt) {
    Write-Error 'No question given. Try:  ask "what does chmod 755 mean"'
    return
  }

  $cfg = $Tiers[$Tier]

  # Terse by default. Without this these models write an essay for a one-line
  # question, which is both slow and useless in a terminal.
  $brevity = 'You are a terminal assistant. Answer directly and concisely - ' +
             'a few sentences at most. No preamble, no restating the question, ' +
             'no headings, no LaTeX. Use a short code block only when code is the answer.'

  # Qwen3 reasoning models burn their whole budget thinking before answering.
  # /no_think switches that off at the template level. Ollama has its own
  # 'think' flag, handled in the request below, so this is LM Studio only.
  $userText = $prompt
  if ($cfg.Backend -eq 'lmstudio' -and $cfg.Reasons -and -not $Think) {
    $userText = "$prompt /no_think"
  }

  $messages = @()
  if ($System)       { $messages += @{ role = 'system'; content = $System } }
  elseif (-not $Long) { $messages += @{ role = 'system'; content = $brevity } }
  $messages += @{ role = 'user'; content = $userText }

  function Invoke-Json {
    param([string]$Uri, [hashtable]$Body, [int]$TimeoutSec = 900)
    $json  = $Body | ConvertTo-Json -Depth 10 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    Invoke-RestMethod -Uri $Uri -Method Post -Body $bytes `
      -ContentType 'application/json; charset=utf-8' -TimeoutSec $TimeoutSec
  }

  # lms.exe writes progress to stderr. Under $ErrorActionPreference='Stop' that
  # stderr gets wrapped in ErrorRecords and kills the call even on success, so
  # run native lms calls with the preference relaxed.
  function Invoke-Lms {
    param([string[]]$LmsArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { return (& $LMS @LmsArgs 2>&1 | Out-String) }
    finally { $ErrorActionPreference = $prev }
  }

  $sw = [Diagnostics.Stopwatch]::StartNew()
  $answer = $null

  try {
    if ($cfg.Backend -eq 'ollama') {
      # Ollama native API: 'think' is the only reliable way to silence reasoning.
      # With thinking on, this model burns the whole budget and returns empty content.
      $r = Invoke-Json -Uri 'http://127.0.0.1:11434/api/chat' -Body @{
        model    = $cfg.Model
        messages = $messages
        stream   = $false
        think    = [bool]$Think
        options  = @{ num_predict = $MaxTokens }
      }
      $answer = $r.message.content
      if ($Think -and $r.message.thinking) {
        Write-Host '--- thinking ---' -ForegroundColor DarkGray
        Write-Host $r.message.thinking -ForegroundColor DarkGray
        Write-Host '--- answer ---'   -ForegroundColor DarkGray
      }
    }
    else {
      # LM Studio. JIT loading uses each model's saved context length, and the
      # 1M-context models fail to allocate a KV cache that big - so load
      # explicitly with a sane context when the model isn't up yet.
      $loaded = Invoke-Lms @('ps')
      if ($loaded -notmatch [regex]::Escape($cfg.Model)) {
        Write-Host "loading $($cfg.Model) (first use, this takes a while)..." -ForegroundColor DarkGray
        # TTL unloads the model after idle so a 19GB model doesn't sit in RAM all day.
        $null = Invoke-Lms @('load', $cfg.Model,
                             '--context-length', "$($cfg.Context)",
                             '--ttl', "$IdleTtl", '--yes')
      }
      $r = Invoke-Json -Uri 'http://127.0.0.1:1234/v1/chat/completions' -Body @{
        model      = $cfg.Model
        messages   = $messages
        stream     = $false
        max_tokens = $MaxTokens
      }
      $answer = $r.choices[0].message.content
      # NOT $think: PowerShell variables are case-insensitive, so $think would
      # overwrite the -Think switch parameter and blow up on the next call.
      $reasonText = $r.choices[0].message.reasoning_content
      if ($Think -and $reasonText) {
        Write-Host '--- thinking ---' -ForegroundColor DarkGray
        Write-Host $reasonText -ForegroundColor DarkGray
        Write-Host '--- answer ---'   -ForegroundColor DarkGray
      }
    }
  }
  catch {
    $sw.Stop()
    Write-Error ("Local model call failed ($($cfg.Backend) / $($cfg.Model)): " +
                 "$($_.Exception.Message)`nCheck backends with: localmodels-status")
    return
  }

  $sw.Stop()

  if (-not $answer -or -not $answer.Trim()) {
    Write-Warning 'Model returned an empty answer. Try a higher -MaxTokens, or -Tier mid.'
    return
  }

  Write-Output $answer.Trim()

  if ($Stats) {
    Write-Host ('[{0} / {1} / {2:N1}s]' -f $Tier, $cfg.Model, $sw.Elapsed.TotalSeconds) -ForegroundColor DarkGray
  }
}
