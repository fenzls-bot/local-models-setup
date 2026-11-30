# Local models on a Windows workstation

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![platform: Windows](https://img.shields.io/badge/platform-Windows-0078D6?logo=windows&logoColor=white)](#)
[![LM Studio](https://img.shields.io/badge/LM_Studio-local-6E56CF)](https://lmstudio.ai)
[![Ollama](https://img.shields.io/badge/Ollama-local-000000?logo=ollama&logoColor=white)](https://ollama.com)
[![Open WebUI](https://img.shields.io/badge/Open_WebUI-ghcr.io-1A7F64)](https://github.com/open-webui/open-webui)
[![models](https://img.shields.io/badge/models-Qwen_2.5_%C2%B7_3.5_%C2%B7_3.8_%C2%B7_Coder-FF6A00)](#tiers)

Local inference on this box, set up so you can ask easy questions without
spending cloud tokens.

**Hardware:** AMD Ryzen AI MAX+ 395 (Strix Halo), Radeon 8060S iGPU, 64 GB
unified RAM. No CUDA — LM Studio runs the **Vulkan** llama.cpp runtime.

---

## Quick start

```powershell
ask "what does chmod 755 mean"                 # ~0.8s, local, free
ask -t code "bash one-liner to find big files" # code model
Get-Content notes.txt | ask "summarize in 3 bullets"
localmodels-status                             # health of all backends
```

Browser chat UI: **http://localhost:3838**

---

## What's running

| Service | Endpoint | Autostart | Purpose |
|---|---|---|---|
| Ollama | `http://127.0.0.1:11434` | scheduled task (see Autostart) | fast small model |
| LM Studio | `http://127.0.0.1:1234/v1` | scheduled task (see Autostart) | bigger models |
| Open WebUI | `http://localhost:3838` | Docker `--restart unless-stopped` | browser chat UI |

All three come back on their own after a reboot.

---

## Tiers

`ask` routes to a tier. Default is `fast`.

| Tier | Model | Backend | Size | Warm | Use for |
|---|---|---|---|---|---|
| `fast` *(default)* | `qwen/qwen3-30b-a3b` | LM Studio | 18.6 GB | **~0.8 s** | everything, unless you need otherwise |
| `code` | `qwen/qwen3-coder-30b` | LM Studio | 18.6 GB | ~0.9 s | code questions |
| `tiny` | `qwen3.5:4b` | Ollama | 3.4 GB | ~1 s | when LM Studio is down, or RAM is tight |
| `mid` | `qwen2.5-14b-instruct-1m` | LM Studio | 9.0 GB | ~9 s | rarely — slower *and* weaker than `fast` |
| `big` | `qwen/qwen3.8-27b` | LM Studio | 17.7 GB | ~10 s | rarely — see below |

```powershell
ask -ListTiers
```

### Why a 30B model is the *fast* tier

Counter-intuitive, but measured on this machine (warm generation, same prompt):

| Model | Architecture | tok/s | |
|---|---|---|---|
| `qwen3-30b-a3b` | **MoE 30B-A3B** | **60.4** | |
| `qwen3-coder-30b` | **MoE 30B-A3B** | 59.2 | |
| `qwen3.5:4b` | dense 4B | 49.7 | |
| `qwen3.8-27b` | dense 27B | 23.2 | |
| `qwen2.5-14b` | dense 14B | 23.1 | |
| `qwen3.8:latest` | dense ~17 GB | 14.2 | *(deleted — slowest, unused)* |

The unified memory is roomy but **bandwidth-bound** (~8000 MT/s). A dense model
streams every parameter for every token and hits that wall. A sparse MoE with
3B *active* parameters doesn't — so the 30B MoE beats the dense 27B by **3.5x**
while being larger and smarter, and beats a 4B model five times its size.

On this hardware, what costs you is **active** parameters, not total ones.
Prefer MoE. The dense `mid` and `big` tiers are kept only for comparison.

> Public Strix Halo guides recommend `gpt-oss-120b` — those assume **128 GB**.
> This machine has **64 GB**, so a ~60 GB model would leave nothing for the OS.

### Reasoning: off by default

`qwen3-30b-a3b` and `qwen3.8-27b` emit hidden reasoning before answering, which
on a one-line question means a long wait for the same result:

| | one-sentence question |
|---|---|
| baseline | 30.3 s, 2,121 chars of reasoning |
| `/no_think` appended | **0.8 s**, none |

`ask` appends `/no_think` to those models automatically. Pass **`-Think`** to
get it back for hard problems — it shows the reasoning, then the answer:

```powershell
ask -Think "is 1457 prime?"
# ... reasoning ...
# No, 1457 is not prime. It factors into 31 x 47.
```

(`chat_template_kwargs` and `reasoning_effort` were also tried;
`reasoning_effort: none` works, `chat_template_kwargs` is ignored.)

### Options

| Flag | Effect |
|---|---|
| `-t <tier>` | pick a tier (`fast`/`mid`/`big`/`code`) |
| `-Stats` | print model + elapsed time after the answer |
| `-Long` | allow a long answer (default is deliberately terse) |
| `-Think` | let the model reason out loud (slower, better on hard problems) |
| `-System "..."` | replace the system prompt |
| `-MaxTokens <n>` | token budget (default 1024) |
| `-IdleTtl <sec>` | how long an LM Studio model stays in RAM (default 1800) |

---

## Two traps worth knowing about

These both cost real time to find. They're handled in `ask.ps1` — this is
recorded so nobody rediscovers them.

### 1. The fast model returns an empty answer unless thinking is off

`qwen3.5:4b` is a reasoning model. Via the OpenAI-compatible endpoint it spends
its whole token budget thinking and returns **empty content**:

| Call | Time | Content |
|---|---|---|
| OpenAI-compat, `max_tokens=400` | 13.4 s | **empty** (2593 chars of hidden reasoning) |
| Native `/api/chat`, `think: false` | **1.0 s** | correct answer |

So `ask` uses Ollama's **native** `/api/chat` with `think: false`, not the
OpenAI-compatible route. Same answer, 13x faster. `-Think` turns it back on.

### 2. The 1M-context model couldn't JIT-load — fixed 2026-11-29

`qwen2.5-14b-instruct-1m` has a 1,048,576-token native context. LM Studio's
global `defaultContextLength` was `{"type": "max"}`, so a JIT load asked for a
KV cache that big and died:

```
failed to allocate buffer for kv cache
```

Now set to `{"type": "custom", "value": 16384}`. The app's own logic is
`type === "max" ? model.contextLength : Math.min(...)`, so **any** non-`max`
type bounds the request. Verified by unloading everything and JIT-loading cold:

| Model | Cold JIT | Context |
|---|---|---|
| qwen2.5-14b-instruct-1m | 8.5 s | **16384** |
| qwen/qwen3-coder-30b | 16.2 s | manifest default |
| qwen/qwen3.8-27b | 21.6 s | 65536 |

Hub models (`qwen/…`) carry their own context in their manifest and are
unaffected; the plain HuggingFace GGUF uses this global default.

#### The per-model Load panel is a different setting — ignore it

LM Studio's **My Models → <model> → Load** tab has its own *Context Length*
field. It can read 8192 while the global default is 16384, which looks like the
change didn't apply. It did. That panel configures **manual loads from LM
Studio's own chat UI**; it does not drive API or JIT loads.

Proven directly: with the panel showing 8192 and the global at 16384, a JIT
load through `/v1/chat/completions` came up at **16384**. Change it there only
if you also want LM Studio's built-in chat to use 16384.

#### Gotchas if you change the global again

- Set it in the app: **Ctrl + ,**. Editing `settings.json` only makes `type`
  stick — `value` lives in the Electron store
  (`%APPDATA%\LM Studio\Local Storage`) and is rewritten on launch.
- LM Studio normalises unknown values: writing `"fixed"` becomes `"custom"`.
  Valid types are `"max"` and `"custom"`.
- **Never force-kill LM Studio after changing a setting.** Electron hadn't
  flushed the value to disk, and `Stop-Process -Force` silently discarded it.
- Open the window from the **system tray**, not by launching the app fresh. A
  fresh launch rewrites its startup config — see the autostart note below.

`ask` doesn't depend on any of this — it passes `--context-length 16384` on
every LM Studio load, so the CLI is fixed regardless of the global value.

#### Loading guardrails

Set to `high`. Measured: all three models still JIT-load, and the 30B at 131k
context (24.47 GiB) is allowed, so `high` costs nothing here. It also prices
the KV cache, which is the thing that broke this model:

```
14b @ 1,048,576 ctx → 136.22 GiB → "will fail to load based on your guardrails"
14b @    16,384 ctx →  10.63 GiB → "may be loaded"
```

Price any combination without loading it:

```powershell
lms load <model> --context-length <n> --estimate-only
```

---

## Also worth knowing

- **`nvidia/nemotron-3.5-super-vl` was deleted on 2026-11-29** (66.9 GiB). At
  71.84 GB it exceeded the 64 GB of total RAM and could never load here. Models
  on disk went from 117 GB to 45.5 GB. Re-downloadable from the LM Studio hub
  (`lmstudio-community/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-GGUF`) if it's
  ever wanted on different hardware.
- LM Studio models auto-unload after **30 min idle** (`-IdleTtl`), so a 19 GB
  model doesn't squat in RAM. Check with `lms ps`, free with `lms unload --all`.
- Throughput on the iGPU is roughly **17 tok/s** on the 14B via Vulkan.

---

## Open WebUI

Rebuilt on 2026-11-29. The previous container had **four** faults:

| Fault | Was | Now |
|---|---|---|
| **Image lineage** | `openwebui/open-webui` (Docker Hub) | `ghcr.io/open-webui/open-webui` (official) |
| Port mapping | `3000 -> 8089`, but the app listens on **8080** — unreachable | `3838 -> 8080` |
| Data volume | no volume; empty DB in the container layer | named volume `open-webui` (the real data) |
| Restart policy | `no` — died whenever Docker Desktop restarted | `unless-stopped` |

### The image trap — the one that caused everything else

`openwebui/open-webui` on **Docker Hub** is a *different lineage* from
`ghcr.io/open-webui/open-webui` on **ghcr.io**, with a different Alembic
migration history. Point the Docker Hub image at a database written by the
official one and it crash-loops on startup:

```
alembic.util.exc.CommandError: Can't locate revision identified by '9f6c2a8d1b43'
```

The container history on this box split perfectly along that line:

| Container | Image | Outcome |
|---|---|---|
| `open-webui-prev-v0.12.3` | **ghcr.io** | worked, held the real data |
| `open-webui-v0.11.4` | **ghcr.io** | worked, held the real data |
| `open-webui-old-port3000` | Docker Hub | broken |
| `open-webui-broken-0923` | Docker Hub | broken |
| `open-webui-broken-portmap-*` | Docker Hub | broken |

**Always use the `ghcr.io` image.** The recreate script defaults to it and warns
if you override it with anything else. The Docker Hub image has been removed
from this machine so it can't be grabbed by accident.

### Where the real data lives

The account and chat history are in the named volume **`open-webui`**. The
broken containers had *no volume at all* and held empty databases (0 users,
0 chats) — they look like data but are not. Never seed a new container from
them.

Moving to the official image runs a one-way schema migration
(`9f6c2a8d1b43` -> `5e7a2c9d4b13`) that normalizes chat content out of the
`chat.chat` JSON blob into a `chat_message` table. Verified across it:

| | Before | After |
|---|---|---|
| users | 1 | 1 |
| chats | 15 | 15 |
| messages | 52 | 52 |

The `chat.chat` JSON column shrinks from ~201 KB to ~2.6 KB in the process.
That is expected — the content moved to `chat_message`, it was not lost.

### Why port 3838 and not 3000

This machine runs node and dev servers that routinely claim **3000**, so it's a
standing collision risk. The container history shows the same conclusion was
already reached once: the working containers both ran on **3838**, and the
stale `open-webui-old-port3000` marked the move away from it. 3838 was
bind-tested free and is not inside any Windows reserved port range.

### Recreating it

```powershell
.\setup\Recreate-OpenWebUI.ps1                 # ghcr.io image, volume open-webui, port 3838
.\setup\Recreate-OpenWebUI.ps1 -Port 8089      # different port
.\setup\Recreate-OpenWebUI.ps1 -NoBackup       # skip the pre-flight backup
```

It backs up the volume, pulls the image, recreates the container, waits for the
schema migration, repairs the persisted backend URLs, and prints the surviving
user and chat counts so you can see nothing was lost.

Log in with your existing account (`your-admin@example.com`) — it came across with
the data.

### Backups

The recreate script takes a pre-flight tarball of the volume before every run,
because the migration is one-way. They land in `%USERPROFILE%\Backups\` as
`open-webui-<timestamp>.tar.gz`.

Restore one with:

```powershell
docker run --rm -v open-webui:/data -v $env:USERPROFILE\Backups:/b alpine `
  sh -c "rm -rf /data/* && tar xzf /b/<file>.tar.gz -C /data"
```

---

## Model picker in Open WebUI

Open WebUI had **no default model** (`ui.default_models` was `null`), so it fell
back to whichever model LM Studio returned first — `nvidia/nemotron-3.5-super-vl`,
a model that could not load at all. Both clients showed it, and the first message
would have hung.

Two config values fix it, both in the database (not environment — see the
PersistentConfig note above):

| Key | Value |
|---|---|
| `ui.default_models` | `qwen3.5:4b` |
| `openai.api_configs` `model_ids` | `["qwen/qwen3.8-27b", "qwen/qwen3-coder-30b", "qwen2.5-14b-instruct-1m"]` |

`model_ids` is an allowlist — when non-empty, only those LM Studio models are
exposed (`routers/openai.py`). Everything in the picker now actually works:

| Model | Backend | Note |
|---|---|---|
| **qwen/qwen3-30b-a3b** (default) | LM Studio | MoE, fastest and most capable |
| qwen/qwen3-coder-30b | LM Studio | MoE, code |
| qwen/qwen3.8-27b | LM Studio | dense, slow - kept for comparison |
| qwen2.5-14b-instruct-1m | LM Studio | JIT works since the context fix |
| qwen3.5:4b | Ollama | Ollama models are always exposed |

Not exposed: `text-embedding-nomic-embed-text-v1.5` (not a chat model).
`nvidia/nemotron-3.5-super-vl` and `qwen3.8:latest` were deleted outright.

Change either value from Admin Settings in the UI, or re-run the recreate
script, which preserves them.

---

## Writing config files on Windows: the BOM trap

PowerShell 5.1's `Set-Content -Encoding UTF8` and `Out-File` write a UTF-8
**BOM** (`EF BB BF`). Node's `JSON.parse` **throws** on a BOM, so any JSON
config written that way is silently unreadable — the app reports itself as
unconfigured rather than as corrupt.

This bit twice on 2026-11-29:

| File | Symptom |
|---|---|
| this `README.md` | em-dashes rendered as `â€"` after a `-replace` pass |
| `~/.honcho/config.json` | Honcho reported "isn't configured" — the rotated API key was present and valid the whole time |

Spot it:

```powershell
# EF BB BF at the front = BOM
Format-Hex -Path <file> -Count 8
```

Fix it without touching the content:

```powershell
$t = [IO.File]::ReadAllText($p)              # strips a BOM on read
[IO.File]::WriteAllText($p, $t, (New-Object Text.UTF8Encoding $false))
```

Write JSON with `[IO.File]::WriteAllText`, Python, or Git Bash. Never
`Set-Content -Encoding UTF8`. Note `Get-Content` without `-Encoding utf8` also
reads UTF-8 as ANSI, which is what mangled the em-dashes.

---

## Autostart

Both services start from **logon scheduled tasks**, not the Startup folder or
the registry. Install or reverse with:

```powershell
.\setup\Install-Autostart.ps1
.\setup\Install-Autostart.ps1 -Uninstall
```

| Service | Mechanism |
|---|---|
| LM Studio | Task **"LM Studio Local Server"** → `LM Studio.exe --run-as-service` |
| Ollama | Task **"Ollama Server"** → `ollama app.exe` |
| Open WebUI | Docker `--restart unless-stopped` |

Measured on the 2026-11-29 reboot (boot 13:23:14):

| | Up at | After boot |
|---|---|---|
| LM Studio (scheduled task) | 13:25:50 | **2.5 min** |
| Ollama (Startup folder, since replaced) | 13:35:27 | **12.2 min** |

Ollama is now on a task too: killed and restarted via the task it came back in
**5.1 s**. That 12-minute window mattered because `ask` defaults to the Ollama
tier, so the main command failed after every login until it caught up.

### Why not the Run key (LM Studio)

LM Studio has a setting, **Settings (Ctrl + ,) → "Start local LLM service on
login"** — in App Settings, *not* the Server Settings popover on the Model
Server page, which is a different dialog. While that setting is **off**,
LM Studio doesn't merely ignore autostart, it **actively deletes** its own
login entry:

```js
'LoginItemSync': !enableLocalService ? <remove startup item> : <sync it>
```

So a hand-written `HKCU\...\Run` entry gets stripped on the next launch and the
server quietly stops starting. A scheduled task is outside that sync loop.

The Run entry and Ollama's `Ollama.lnk` were both removed deliberately — with
either still in place the service launches twice at logon, and LM Studio's
second launch pops a window instead of staying headless. `Ollama.lnk` was moved
to `%USERPROFILE%\Backups\`, not deleted.

**If you ever tick that LM Studio setting**, drop its task or the double launch
returns:

```powershell
Unregister-ScheduledTask -TaskName "LM Studio Local Server" -Confirm:$false
```

### Reading task results

`LastTaskResult` of **267009** (`0x41301`, `SCHED_S_TASK_RUNNING`) is **not an
error** — it means the task is still running, which is the correct steady state
for a task that launches a long-lived app. Only `0` and `267009` are healthy.

### Don't launch LM Studio from the Start menu

A fresh launch makes LM Studio rewrite its startup config. Open the window from
the **system tray** instead, which reveals the running service's window and
leaves its config alone.

---

## Verifying the stack

```powershell
.\setup\Verify-Stack.ps1 -NoWait    # check right now
.\setup\Verify-Stack.ps1            # wait up to 6 min for services (post-reboot)
```

Checks the autostart tasks, all three services, that the 16384 context setting
survived, that the chat data is intact, that no **ghost task** is left pointing
at a deleted file, and finishes with a real end-to-end question to a local
model. Writes a report to
`%USERPROFILE%\local-models-health.txt` and exits non-zero on any failure.

Run it by hand after a reboot, or any time something feels off.

It was briefly wired to a logon task that ran it automatically; that task did
its job on the 2026-11-29 reboot (9/9) and has been removed. To arm it again
temporarily:

```powershell
$t = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$t.Delay = 'PT90S'
Register-ScheduledTask -TaskName "LM Studio Stack Verify (post-reboot)" -Trigger $t `
  -Action (New-ScheduledTaskAction -Execute powershell.exe -Argument `
    "-NoProfile -ExecutionPolicy Bypass -File `"$PWD\setup\Verify-Stack.ps1`" -WaitMinutes 8")
```

---


### Ghost tasks

An *enabled* scheduled task whose target no longer exists throws a Windows
Script Host dialog at logon. That is how a leftover OpenClaw task announced
itself here weeks after the app was uninstalled.

Resolving the target properly is the whole trick. A naive
`Test-Path $_.Actions.Execute` reported **75** dead tasks on this machine, every
one a false positive:

| Cause | Example |
|---|---|
| quotes not stripped | `"C:\Program Files\AMD\...\cncmd.exe"` |
| bare name on PATH | `powershell.exe` |
| unexpanded variables | `%SystemRoot%\...` |
| relative to `WorkingDirectory` | — |

The accurate count was **0**. The check strips quotes, expands environment
variables, resolves bare names through `PATH`, and falls back to the task's
working directory. It skips `\Microsoft\*` (OS-managed) and disabled tasks,
which cannot fire.

Validated by planting a task pointing at a missing file, confirming it is
caught and named, disabling it to confirm it is then ignored, and removing it.

---

## Install / uninstall the commands

```powershell
.\Install.ps1              # adds `ask` + `localmodels-status` to your profile
.\Install.ps1 -Uninstall   # removes them
```

Open a new terminal afterwards.

---

## Files

| File | What |
|---|---|
| `ask.ps1` | the `ask` command |
| `status.ps1` | the `localmodels-status` command |
| `Install.ps1` | wires both into your PowerShell profile (idempotent) |
| `setup/Recreate-OpenWebUI.ps1` | rebuilds the Open WebUI container correctly |
| `setup/Install-Autostart.ps1` | the LM Studio + Ollama logon tasks (`-Uninstall` to remove) |
| `setup/Verify-Stack.ps1` | health check; also runs itself after a reboot |

---

## License

MIT — see [LICENSE](LICENSE).
