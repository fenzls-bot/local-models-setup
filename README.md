# Local models on a Windows workstation

Local inference on this box, set up so you can ask easy questions without
spending cloud tokens.

**Hardware:** AMD Ryzen AI MAX+ 395 (Strix Halo), Radeon 8060S iGPU, 64 GB
unified RAM. No CUDA — LM Studio runs the **Vulkan** llama.cpp runtime.

---

## Quick start

```powershell
ask "what does chmod 755 mean"                 # ~1-2s, local, free
ask -t code "bash one-liner to find big files" # code model
Get-Content notes.txt | ask "summarize in 3 bullets"
localmodels-status                             # health of all backends
```

Browser chat UI: **http://localhost:3838**

---

## What's running

| Service | Endpoint | Autostart | Purpose |
|---|---|---|---|
| Ollama | `http://127.0.0.1:11434` | Startup folder (`Ollama.lnk`) | fast small model |
| LM Studio | `http://127.0.0.1:1234/v1` | HKCU Run, `--run-as-service` | bigger models |
| Open WebUI | `http://localhost:3838` | Docker `--restart unless-stopped` | browser chat UI |

All three come back on their own after a reboot.

---

## Tiers

`ask` routes to a tier. Default is `fast`.

| Tier | Model | Backend | Size | Typical | Use for |
|---|---|---|---|---|---|
| `fast` *(default)* | `qwen3.5:4b` | Ollama | 3.4 GB | **~1-2 s** | easy questions, the everyday default |
| `mid` | `qwen2.5-14b-instruct-1m` | LM Studio | 9.0 GB | ~3 s | a bit more nuance |
| `big` | `qwen/qwen3.8-27b` | LM Studio | 17.7 GB | ~10-30 s | hardest local tier, reasons before answering |
| `code` | `qwen/qwen3-coder-30b` | LM Studio | 18.6 GB | ~3-10 s | code questions |

```powershell
ask -ListTiers
```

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

## Two traps this setup already works around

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

### 2. The 1M-context model can't JIT-load

`qwen2.5-14b-instruct-1m` has a 1,048,576-token native context. LM Studio's
`defaultContextLength` is set to `"type": "max"`, so a JIT load asks for a KV
cache that big and dies:

```
failed to allocate buffer for kv cache
```

`ask` works around this by loading LM Studio models explicitly with
`--context-length 16384`.

**This still affects Open WebUI**, which JIT-loads through the API. The 27B and
30B JIT fine; only the 1M model fails. Before picking it in Open WebUI, warm it
up with either:

```powershell
ask -t mid "hi"                                             # easiest
lms load qwen2.5-14b-instruct-1m --context-length 16384     # or directly
```

To fix it permanently: LM Studio → **My Models** → that model → set its default
context length to 16384 so JIT uses that instead of 1M.

---

## Also worth knowing

- **`nvidia/nemotron-3.5-super-vl` (71.84 GB) cannot run on this machine.** It
  exceeds the 64 GB of total RAM. It's 61% of the 117 GB of models on disk —
  worth deleting unless you're keeping it for another box.
- LM Studio models auto-unload after **30 min idle** (`-IdleTtl`), so a 19 GB
  model doesn't squat in RAM. Check with `lms ps`, free with `lms unload --all`.
- Throughput on the iGPU is roughly **17 tok/s** on the 14B via Vulkan.

---

## Open WebUI

Rebuilt on 2026-11-29. The previous container had three faults:

| Fault | Was | Now |
|---|---|---|
| Port mapping | `3000 -> 8089`, but the app listens on **8080** — unreachable | `3838 -> 8080` |
| Storage | no volume; all data in the container layer, lost on recreate | named volume `open-webui-data` |
| Restart policy | `no` — died whenever Docker Desktop restarted | `unless-stopped` |

Also: `OPENAI_API_BASE_URL` is a *PersistentConfig* value in Open WebUI. Once
it's in the database the environment variable is **ignored**, so it was still
pointing at `api.openai.com` and LM Studio never appeared. It's now set in the
database to `http://host.docker.internal:1234/v1`.

### Why port 3838 and not 3000

This machine runs node and dev servers that routinely claim **3000**, so it's a
standing collision risk. The container history on this box shows the same
conclusion was already reached once: the working containers
(`open-webui-prev-v0.12.3`, `open-webui-v0.11.4`) both ran on **3838**, and
there's a stale container literally named `open-webui-old-port3000` marking the
move away from it. Only the broken container was on 3000.

3838 was bind-tested free and is not inside any Windows reserved port range.
Port 3000 is now released.

Recreate it with:

```powershell
.\setup\Recreate-OpenWebUI.ps1              # defaults to 3838
.\setup\Recreate-OpenWebUI.ps1 -Port 8089   # or pick another
```

The old container is kept as `open-webui-broken-portmap-20261129` until you're
happy; delete it and the other stale ones with:

```powershell
docker rm open-webui-broken-portmap-20261129 open-webui-prev-v0.12.3 `
          open-webui-v0.11.4 open-webui-old-port3000 open-webui-broken-0923
```

There were **no user accounts** in the old database, so the first visit to
http://localhost:3838 will ask you to create one. The first account created
becomes the admin.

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
