# Switchboard Engine & System Contracts

Verified against this Mac (`macOS 27.2.1` build `26B131`, Apple M1 Pro 16-core GPU, 32 GiB unified memory, Swift `6.4.2`) via read-only inspection of installed engines, SDK `.swiftinterface` files, and live loopback endpoints.

All captured fixtures live under `Fixtures/` and have been sanitized (`<REDACTED>` for secrets/keys, `/Users/example` for home paths).

---

## Fixture Index

| Engine / Subsystem | Captured Fixtures |
|---|---|
| **Ollama 0.40.21** | `Fixtures/ollama/api-version.json`, `api-tags.json`, `api-ps.json`, `api-show-gguf.json`, `api-show-mlx.json`, `manifest-gguf.json`, `manifest-gguf-vision.json`, `manifest-mlx.json` |
| **LM Studio 0.4.30+2** | `Fixtures/lmstudio/lms-help.txt`, `lms-status.txt`, `lms-daemon-status.txt`, `lms-server-status.json`, `lms-ls.json`, `lms-ps.json`, `lms-server-help.txt`, `lms-load-help.txt`, `lms-unload-help.txt`, `http-server-config.json`, `http-server.json`, `lmstudio-home-pointer.txt` |
| **Strata 0.2.29** | `Fixtures/strata/app-settings.json`, `shell-prefs.json`, `native-host.json`, `native-benchmark.json` |
| **Hermes `llama-server` / `llama.cpp`** | `Fixtures/hermes-llamacpp/server.json`, `health.json`, `v1-models.json`, `props.json`, `slots-router-400.json`, `llama-server-help-excerpt.txt` |
| **macOS System & FoundationModels** | `Fixtures/system/telemetry-sample.json` |

---

## 1. Ollama (`0.40.21`)

- **Binary**: `/opt/homebrew/bin/ollama`
- **Default Endpoint**: `http://127.0.0.1:11434` (overridable via `OLLAMA_HOST`)
- **Authentication**: None on loopback.

### 1.1 HTTP API Contracts

| Method & Path | Purpose | Fixture / Notes |
|---|---|---|
| `GET /api/version` | Health & version probe | `Fixtures/ollama/api-version.json` → `{"version":"0.40.21"}` |
| `GET /api/tags` | List installed local models | `Fixtures/ollama/api-tags.json` → `{"models":[...]}` |
| `GET /api/ps` | List currently loaded (resident) models | `Fixtures/ollama/api-ps.json` → `{"models":[]}` when idle |
| `POST /api/show` | Detailed model metadata, Modelfile, parameters, `model_info` | Body: `{"model":"<name>"}` (or `verbose: true` for tensors). See `api-show-gguf.json` & `api-show-mlx.json` |
| `POST /api/generate` | Load/preload or unload a model (`keep_alive`) | See §1.3 |
| `POST /api/chat` | OpenAI/Ollama chat inference (also honors `keep_alive`) | Streaming NDJSON by default (`"stream": false` for single JSON) |
| `POST /api/create` | Create a model from a Modelfile or existing blob | Or CLI `ollama create <name> -f Modelfile` (see §1.4) |

#### Schema Highlights & Subtle Edge Cases (Ollama 0.40.21 Dual-Runner Architecture)

Ollama 0.40.21 runs **two distinct inference runners** on Apple Silicon:
1. **`runner: "llamacpp"` / `format: "gguf"`** (traditional GGUF weights, optionally with an mmproj vision projector).
2. **`runner: "mlx"` / `format: "safetensors"`** (native Apple Silicon MLX safetensors, e.g. `qwen3.5:4b` with `quantization_level: "nvfp4"`, `inkling-2-mini:latest`).

**Critical parsing edge cases observed in `/api/tags` vs `/api/show`:**
- In `/api/tags`, **MLX models omit or leave blank** `details.family` (`""`), `details.families` (`null`), `details.parameter_size` (`""`), `details.context_length` (absent), and `details.embedding_length` (absent). Those fields **are populated** in `POST /api/show` (`details.family: "qwen3_5"`, `details.parameter_size: "4.5B"`, `model_info["qwen3_5.context_length"]: 262144`).
  - **Contract rule**: Treat `details.families` as `[String]?` (nullable), `details.context_length` as `Int?`, and fall back to `/api/show` (lazy-cached per digest) when displaying parameter count or context length for MLX models.
- Top-level `capabilities` is an array of strings (e.g. `["completion", "vision", "tools", "thinking"]`) present on both `/api/tags` and `/api/show`.
- `/api/show` may include `serving_context_length` (e.g., `131072`) separately from `model_info["<arch>.context_length"]` (e.g., `262144`), as well as `renderer`, `parser`, `template_source`, and `thinking: { "values": [...], "default": "medium" }`.
- When a model is loaded in `/api/ps`, each entry includes `name`, `model`, `size`, `digest`, `details`, `expires_at` (ISO-8601), `size_vram` (bytes resident on GPU/unified memory), and `context_length`.

### 1.2 Manifest & Blob Disk Layout

- **Manifest root**: `~/.ollama/models/manifests/<registry>/<namespace>/<model>/<tag>`
  - Default library models live under `registry.ollama.ai/library/<model>/<tag>` (e.g., `registry.ollama.ai/library/qwen3.5/4b`).
  - Namespaced community models live under `registry.ollama.ai/<owner>/<model>/<tag>` (e.g., `registry.ollama.ai/robit/qwen4-35b-a3b-obliterated/56b`).
- **Blob root**: `~/.ollama/models/blobs/sha256-<64-hex-chars>`
  - **Edge case**: Manifest `digest` values use a **colon** (`"sha256:4ab6bdf..."`), while on-disk blob filenames replace `:` with a **hyphen** (`sha256-4ab6bdf...`).

#### Layer Media Types
- **GGUF model** (`Fixtures/ollama/manifest-gguf.json`, `manifest-gguf-vision.json`):
  - Top-level `"runner": "llamacpp"`, `"format": "gguf"`.
  - Primary weight blob: `mediaType: "application/vnd.ollama.image.model"` (single GGUF file on disk; safe to share/reference by path from `llama-server` or other GGUF engines!).
  - Optional vision projector: `mediaType: "application/vnd.ollama.image.projector"` (mmproj GGUF).
  - Metadata layers: `application/vnd.ollama.image.params`, `application/vnd.ollama.image.system`, `application/vnd.ollama.image.license`, `application/vnd.ollama.image.template`, plus self-referencing `application/vnd.docker.distribution.manifest.v2+json`.
- **MLX Safetensors model** (`Fixtures/ollama/manifest-mlx.json`):
  - Top-level `"runner": "mlx"`, `"format": "safetensors"`.
  - Weights are split into **hundreds of per-tensor blobs** (e.g., `qwen3.5:4b` has **723** `application/vnd.ollama.image.tensor` layers, each with a `"name"` field such as `"language_model.model.embed_tokens.weight"`).
  - Config/tokenizer files are stored as `application/vnd.ollama.image.json` layers (`config.json`, `preprocessor_config.json`, `tokenizer.json`, `tokenizer_config.json`, `video_preprocessor_config.json`, `vocab.json`).
  - **Cross-engine sharing rule**: Only manifests containing `application/vnd.ollama.image.model` yield a standalone GGUF blob usable by `llama-server`/LM Studio/Strata. Per-tensor MLX manifests (`application/vnd.ollama.image.tensor`) are Ollama-internal and cannot be symlinked directly as a single `.gguf`.

### 1.3 Load & Unload Contracts

- **Unload a model immediately** (zero-generation call):
  ```http
  POST http://127.0.0.1:11434/api/generate
  Content-Type: application/json

  {"model": "qwen3.5:4b", "keep_alive": 0}
  ```
  Returns `200 OK` with `{"model":"...","done":true,"done_reason":"unload"}`. CLI equivalent: `ollama stop <model>`.
- **Preload / keep resident**:
  ```http
  POST http://127.0.0.1:11434/api/generate
  Content-Type: application/json

  {"model": "qwen3.5:4b", "keep_alive": "10m"}
  ```
  (Pass `keep_alive: -1` to pin indefinitely; omit `"prompt"` or pass `""` to load weights into memory without generating tokens. Returns `done_reason: "load"`.)

### 1.4 `ollama create` & Reusing Existing GGUF Blobs

- CLI: `ollama create <model-name> -f <Modelfile>` (flags observed: `-f/--file`, `-q/--quantize`, `--draft-quantize`, `--combine`, `--force`).
- A Modelfile can reference an existing GGUF file on disk (from LM Studio, Strata, Hugging Face cache, or even another Ollama blob) directly:
  ```dockerfile
  FROM /path/to/Model-Q4_K_M.gguf
  PARAMETER num_ctx 32768
  ```
- **Caveat**: `ollama create` hashes and **copies** the referenced GGUF into `~/.ollama/models/blobs/sha256-<digest>` (unless that exact SHA-256 blob already exists in `~/.ollama/models/blobs/`, in which case Ollama deduplicates automatically without copying!). Before triggering `ollama create` on a multi-GB GGUF outside `~/.ollama/models/blobs`, Switchboard should check free disk space or warn about blob duplication.

---

## 2. LM Studio (`0.4.30+2`, `lms` CLI)

- **CLI Binary**: `~/.lmstudio/bin/lms` (CLI commit `f2451dc`)
- **App Bundle**: `/Applications/LM Studio.app/Contents/MacOS/LM Studio` (recorded in `~/.lmstudio/.internal/app-install-location.json`)
- **Home Pointer**: `~/.lmstudio-home-pointer` (plain-text single line pointing to LM Studio home directory, e.g. `/Users/<user>/.lmstudio`). Always read `~/.lmstudio-home-pointer` first if present, falling back to `~/.lmstudio`.

### 2.1 Daemon State vs. HTTP Server State (Critical Edge Case)

LM Studio 0.4.x separates the **background daemon (`llmster` / LM Studio service)** from the **user-facing OpenAI/LM Studio HTTP server**:

1. **Daemon state**:
   - Check with `lms daemon status` → `LM Studio v0.4.30+2 is running (PID: 53233)` (fixture: `Fixtures/lmstudio/lms-daemon-status.txt`).
   - Control with `lms daemon up` / `lms daemon down`.
   - Internal IPC metadata is stored in `<LMS_HOME>/.internal/http-server.json` (`Fixtures/lmstudio/http-server.json`):
     ```json
     {"host": "127.0.0.1", "pid": 53233, "port": 41343}
     ```
     **DO NOT confuse port `41343` with the inference API port!** `http-server.json` is LM Studio's internal daemon/CLI RPC listener; the user-facing API port is configured in `http-server-config.json`.

2. **User-facing HTTP Server state**:
   - **Preferred machine-readable check**: `lms server status --json` (`Fixtures/lmstudio/lms-server-status.json`):
     ```json
     {"running": false, "port": 1234}
     ```
   - Human-readable `lms status` (`Fixtures/lmstudio/lms-status.txt`) prints `Server:  OFF` (or `ON`) and hints `lms server start` — avoid scraping `lms status` when `lms server status --json` gives structured JSON.
   - Configured defaults live in `<LMS_HOME>/.internal/http-server-config.json` (`Fixtures/lmstudio/http-server-config.json`):
     - `port`: `1234`
     - `networkInterface`: `"127.0.0.1"`
     - `cors`: `false`
     - `autoStartOnLaunch`: `false`
     - `justInTimeModelLoading`: `false`
   - Start/stop commands:
     - `lms server start [--port <port>] [--bind <address>] [--cors]`
     - `lms server stop`

### 2.2 Model Listing, Loading, & Unloading CLI Contracts

| Operation | Exact Command | Output / Behavior |
|---|---|---|
| List downloaded models | `lms ls --json` (optional: `--llm`, `--embedding`, `--variants`) | JSON array (`Fixtures/lmstudio/lms-ls.json`) |
| List loaded models | `lms ps --json` | JSON array (`[]` when none loaded; `Fixtures/lmstudio/lms-ps.json`) |
| Load a model | `lms load <model-key> -y [--gpu <off\|max\|0..1>] [-c <ctx>] [--ttl <sec>] [--parallel <n>] [--identifier <id>] [--auto]` | **Always pass `-y` / `--yes`** in non-interactive calls so `lms` never hangs waiting for TTY confirmation! |
| Estimate memory only | `lms load <model-key> --estimate-only -y` | Computes memory requirement without loading weights |
| Unload specific model | `lms unload <identifier>` | Unloads by loaded `identifier` |
| Unload all models | `lms unload --all` (or `-a`) | Safe non-interactive unload-all (note: bare `lms unload` prompts interactively if >1 model is loaded) |

#### `lms ls --json` Item Schema (Verified)
```json
{
  "type": "embedding",
  "modelKey": "text-embedding-nomic-embed-text-v1.5",
  "format": "gguf",
  "displayName": "Nomic Embed Text v1.5",
  "publisher": "nomic-ai",
  "path": "nomic-ai/nomic-embed-text-v1.5-GGUF/nomic-embed-text-v1.5.Q4_K_M.gguf",
  "sizeBytes": 84106624,
  "indexedModelIdentifier": "nomic-ai/nomic-embed-text-v1.5-GGUF/nomic-embed-text-v1.5.Q4_K_M.gguf",
  "deviceIdentifier": null,
  "architecture": "nomic-bert",
  "quantization": { "name": "Q4_K_M", "bits": 4 },
  "maxContextLength": 2048
}
```
- `type`: `"llm"` | `"embedding"` | `"decision"` (handle unknown strings gracefully).
- `format`: `"gguf"` | `"mlx"` (safetensors folder).
- `quantization`: optional object `{ "name": String, "bits": Int? }` (may be absent/null for unquantized/MLX models).
- `lms ps --json`: when loaded, entries contain `identifier`, `modelKey`, `path`, `sizeBytes`, `contextLength`, `type`, `format`, `status` (e.g. `"idle"` / `"loaded"`), `ttl` (optional), and `deviceIdentifier` (optional); decode extra fields defensively.

### 2.3 Model Folder Layout
1. **User models**: `<LMS_HOME>/models/<publisher>/<repo>/<file.gguf | mlx-dir>`
2. **Bundled models**: `<LMS_HOME>/.internal/bundled-models/<publisher>/<repo>/<file>` (e.g., `nomic-ai/nomic-embed-text-v1.5-GGUF/nomic-embed-text-v1.5.Q4_K_M.gguf`).
- Note that `path` in `lms ls --json` is **relative** (`<publisher>/<repo>/<file>`), so resolving an absolute file path on disk requires checking `<LMS_HOME>/models/<path>` first, then `<LMS_HOME>/.internal/bundled-models/<path>`.

---

## 3. Strata (`0.2.29`)

Strata is a hybrid Tauri + Node.js host + bundled Python Control + native Metal engine (`0.1.73-macos-arm64-metal`) stack.

### 3.1 Filesystem Layout & `data_dir` Resolution

Strata uses **four distinct roots** on macOS:

| Root | Default Path | Contents |
|---|---|---|
| **App Bundle** | `/Applications/Strata.app/Contents/Resources/` | `host/server/*.mjs` (Node API host), `control/` (bundled Python 3.12, `bin/strata`, `serve/server.py`, `tools/strata_mcp.py`), `engine-bundle/`, `node/`, `harness/` |
| **Components & App Settings** | `~/.local/share/strata/` (or `STRATA_COMPONENTS_DIR`'s parent) | `app-settings.json`, `shell-prefs.json`, `components/engine/<ver>-macos-arm64-metal/`, `components/shapes/`, `install/` (run configs `strata-<model>.json`), `logs/desktop-*.log` |
| **Host State (`STRATA_HOME`)** | `~/.strata/` (`STRATA_HOME` env override) | `data/state.json`, `data/native-host.json`, `data/native-benchmark.json`, `data/native-jobs.json`, `data/native-instances/<uuid>.json`, `models/` (legacy fallback) |
| **User Data / Models (`data_dir`)** | `~/Documents/Strata/` | `Models/` (and symlink `models -> Models` on case-sensitive FS), `packs/`, `dflash2/` (draft weights + `draft_vocab.bin`), `Workspace/`, `conversation-spill/` |

#### Exact `data_dir` Resolution Chain (`model-folder.mjs` + `store.mjs` + `native-control.mjs`)
1. Packaged app reads `~/.local/share/strata/app-settings.json` (`Fixtures/strata/app-settings.json`):
   ```json
   {
     "data_dir": "/Users/example/Documents/Strata",
     "data_dir_at": 1796358967.869,
     "installs": ["/Users/example/.local/share/strata/install"]
   }
   ```
2. It syncs `data_dir` (newest `data_dir_at` timestamp wins) with the Terminal CLI settings file at `~/.config/strata/settings.json` (or `$XDG_CONFIG_HOME/strata/settings.json`).
3. Host `store.mjs` resolves `MODELS_DIR`: `state.json.modelsDir` → retained legacy `~/.strata/models` (if it contains `.gguf`/`.strata` weights) → `~/Documents/Strata/Models`.
4. `nativeDataDirectory()` maps `~/Documents/Strata/Models` up one level to `~/Documents/Strata` so Control stores `<data_dir>/Models` (or `<data_dir>/models`), `<data_dir>/packs/<tag>`, and `<data_dir>/dflash2/`.
5. **Model/pack file extensions**: `.gguf` (including multi-part `.gguf` and `mmproj-*.gguf`), `.strata` (Strata native quantized format), `.pack` (in `packs/` or `dflash2/`), plus `.part`/`.partial` in-progress downloads (ignore `.part`/`.part.src`/`.part.chunks` when scanning ready models!).

### 3.2 Ports & Process Architecture

Strata runs **two HTTP tiers**:

1. **Desktop Host Server (`host/server/index.mjs`)**:
   - **Default desktop port**: **`47831`** (`DEFAULT_PORT = 47831` in `shell-prefs.mjs`).
   - `~/.local/share/strata/shell-prefs.json` (`Fixtures/strata/shell-prefs.json`) stores `{"port": 0, "tray": false, "language": "en"}`.
     - `port: 0` means **auto**: the Tauri shell binds **`47831`** first, and falls back to a dynamic free port if `47831` is busy (passing `STRATA_PORT=<actual>` and `STRATA_PORT_NOTICE=busy:47831:<used>` to the Node host).
     - `port: 1024..65535` pins a fixed port.
     - Note: running `node host/server/index.mjs` standalone without `STRATA_PORT` defaults to `8791`.
   - Bind address: `127.0.0.1` (`STRATA_BIND` override).

2. **Per-Model Engine Server (`control/serve/server.py`)**:
   - Each loaded native model runs a dedicated Python HTTP server (`serve/server.py --engine strata`) wrapping a resident `strata --serve` binary over stdin/stdout.
   - **Port allocation (`native-control.mjs` `freePort()`)**: reads `native-host.json` `modelPort` if set, otherwise scans **`18500`–`18520`** on `127.0.0.1`, explicitly skipping port `8080` unless `8080` was requested.
   - Standalone CLI `python -m serve.server` defaults to `--port 8095`.

### 3.3 Model Start / Stop / Load / Unload Flow

- **Packaged Desktop App (`native-control.mjs` + `control-runtime.mjs`)**:
  - **Load**: `POST http://127.0.0.1:47831/api/native/operations` with `{"kind": "load", "args": {"model": "<id>", ...}}` (returns `202 Accepted` with a job record).
    - Internally, `loadEngine()` builds a launch config, generates a random 256-bit hex `api_key`, picks a free port (`18500+`), writes `~/.strata/data/native-instances/<uuid>.json`, saves a named Control profile (`app-1`, `app-2`, ...), and runs bundled Python CLI:
      `strata runtime start --profile app-1 --wait <sec> --output json`
    - Polls `GET http://127.0.0.1:<instancePort>/health` with `Authorization: Bearer <instanceKey>` until `200 OK`.
  - **Unload**: `native-control.mjs` `unload(id)` calls `strata runtime stop --profile app-N --wait 120 --output json` (or `SIGTERM`→`SIGKILL` on source checkouts) and deletes `~/.strata/data/native-instances/<uuid>.json`.
  - **Inspect state**: `GET http://127.0.0.1:47831/api/native` returns `{ available, checking, catalog, installed, hardware, instances, defaultId, jobs, capabilities }`; `GET /api/native/benchmark` returns the last benchmark (`Fixtures/strata/native-benchmark.json`); `GET /api/serving` returns serving URL, `port`, `access`, `requests`, and `stats`.
- **Direct `serve/server.py` (Terminal / standalone `strata serve`)**:
  - Supports in-process GPU release/reload without killing the HTTP server:
    - `POST /unload` or `POST /v1/unload` — unloads resident model weights and returns VRAM.
    - `POST /load` or `POST /v1/load` — reloads model weights ahead of a request.
    - `POST /v1/vram` — adjusts VRAM allocation.
  - Also supports `--lazy` (start API unloaded, load on first request) and `--idle-unload <seconds>`.

### 3.4 Auth Headers & Request Guards

- **Host Management API (`/api/*`)** (`request-guard.mjs`):
  - Requires loopback `Host` header (`127.0.0.1`, `localhost`, `[::1]`).
  - Browser requests (those carrying `Origin` or `Sec-Fetch-Site`) must match the host's own origin and send `x-strata-token` on non-GET/HEAD/OPTIONS calls.
  - **Native non-browser clients (Swift `URLSession`, `curl`)**: Do **not** send `Origin` or `Sec-Fetch-Site` headers; they can call `GET /api/native`, `GET /api/serving`, etc. directly on `127.0.0.1:<port>` without needing `x-strata-token`.
- **Inference API (`/v1/*`)** (`serving.mjs` & `serve/server.py`):
  - API key is **optional** (default unset in `state.json` `serving.apiKey`).
  - When set (`sk-strata-<24-hex>` or custom), accepted via **either**:
    - `Authorization: Bearer <key>`
    - `x-api-key: <key>`
    (Both are compared in constant time.)
  - When unset, requests with a foreign `Origin` header are refused with `403`.

### 3.5 OpenAI, Anthropic, & Telemetry Endpoints

Both the Desktop Host (`:47831`, via `native-gateway.mjs`) and direct `serve/server.py` (`:18500+`) expose:
- **OpenAI**: `GET /v1/models`, `GET /v1/models/{id}`, `POST /v1/chat/completions`, `POST /v1/responses`, `POST /v1/images/generations` (when image config enabled)
- **Anthropic**: `POST /v1/messages`, `POST /v1/messages/count_tokens`
  - **Double-prefix alias** (`api-paths.mjs`): `/v1/v1/messages` and `/v1/v1/messages/count_tokens` are automatically aliased to `/v1/messages` and `/v1/messages/count_tokens` so OpenAI-style base URLs ending in `/v1` still work with Anthropic SDKs.
- **Direct `serve/server.py` telemetry/health endpoints**:
  - `GET /health` & `GET /api/health` (unauthenticated): `{"status":"ok","max_context":...,"model":...,"family":...,"images":bool,"api_key":bool,"image_generation":bool,"loaded":bool,"service":"strata"}`
  - `GET /status`, `GET /v1/status`, `GET /props`, `GET /slots` (llama.cpp-compatible array `[{"id":0,"n_ctx":...,"is_processing":bool,"n_prompt_tokens":int}]`), `GET /metrics`, `GET /metrics/prometheus`, `GET /v1/telemetry`.

---

## 4. Hermes `llama-server` & Standard `llama.cpp`

### 4.1 Hermes Runtime Discovery & Live State

Hermes manages a bundled Metal build of `llama-server` (`1.1.0-dev`, build `b12969-74e7f4465`) under `~/.hermes/runtimes/llamacpp/`:
- **Runtime descriptor**: `~/.hermes/runtimes/llamacpp/server.json` (`Fixtures/hermes-llamacpp/server.json`):
  ```json
  {
    "base_url": "http://127.0.0.1:18434/v1",
    "api_key": "<REDACTED>",
    "pid": 48475,
    "create_time": 1796874292.24608,
    "start_time": 179687429225,
    "executable": "/Users/example/.hermes/tools/llamacpp-metal-12969-darwin-arm64/llama-server",
    "owner_pid": 11272,
    "owner_create_time": 1796839617.621259,
    "owner_start_time": 179683961762
  }
  ```
- **Additional files in `~/.hermes/runtimes/llamacpp/`**:
  - `.api_key`: plain-text key passed via `--api-key-file` (same key as `server.json.api_key`).
  - `presets.ini`: router-mode preset definitions (currently empty on this Mac).
  - `boot.lock`: startup lock file.
- **Live observed command line** (PID `48475`, parent Hermes agent PID `11272`):
  ```bash
  llama-server --host 127.0.0.1 --port 18434 \
    --api-key-file ~/.hermes/runtimes/llamacpp/.api_key \
    --models-max 4 --models-autoload --metrics --slots --no-ui --jinja \
    --load-mode dio --models-preset ~/.hermes/runtimes/llamacpp/presets.ini
  ```
- **Security rule for Switchboard**: Read `api_key` from `server.json` (or `.api_key`) into memory **only** for `Authorization: Bearer <key>` headers; NEVER log, display, persist to preferences, or include it in diagnostics exports.

### 4.2 HTTP Endpoint Contracts & Router-Mode Edge Cases

| Endpoint | Auth Required? | Observed Response (Hermes Router Mode) | Fixture |
|---|---|---|---|
| `GET /health` | **No** (returns `200` with or without Bearer token) | `{"status":"ok"}` | `Fixtures/hermes-llamacpp/health.json` |
| `GET /v1/models` | Yes (`Authorization: Bearer <key>`) | `{"data":[],"object":"list"}` | `Fixtures/hermes-llamacpp/v1-models.json` |
| `GET /props` | Yes | `{"role":"router","max_instances":4,"models_autoload":true,"model_alias":"llama-server","model_path":"none","default_generation_settings":{"params":null,"n_ctx":0},"ui_settings":{},"build_info":"b12969-74e7f4465","cors_proxy_enabled":false,"ui_agent":false}` | `Fixtures/hermes-llamacpp/props.json` |
| `GET /slots` | Yes | **HTTP 400** in router mode without `?model=<id>`: `{"error":{"code":400,"message":"model name is missing from the request","type":"invalid_request_error"}}` | `Fixtures/hermes-llamacpp/slots-router-400.json` |
| `GET /metrics` | Yes | **HTTP 400** in router mode without `?model=<id>` (same error body) | — |

**Critical Edge Case — Router Mode vs. Single-Model Mode:**
- Inspect `GET /props` → check `"role"`:
  - **`"role": "router"`** (Hermes `llama-server` and any `llama-server` launched with `--models-dir` / `--models-preset`):
    - `/v1/models` lists available/loaded router models (with `status.value`: `"loaded"` | `"loading"` | `"unloaded"` when presets/models-dir are configured).
    - `/slots` and `/metrics` **require `?model=<id>`**; calling bare `/slots` returns HTTP `400`. Do NOT treat `400` on bare `/slots` as a broken server!
    - Router servers also support `POST /models/load` (`{"model": "<id>"}`) and `POST /models/unload` (`{"model": "<id>"}`).
  - **Single-model `llama-server`** (launched with `-m <file.gguf>`):
    - `/props` returns `default_generation_settings.n_ctx`, `model_path`, `total_slots`, `modalities`.
    - Bare `GET /slots` returns a JSON array of slot objects (`id`, `n_ctx`, `is_processing`, `next_token`, etc.) and bare `GET /metrics` returns Prometheus text exposition format.

### 4.3 Standard `llama-server` CLI Flags (`b12969`, `Fixtures/hermes-llamacpp/llama-server-help-excerpt.txt`)

| Flag | Env Var | Notes |
|---|---|---|
| `--host HOST` | `LLAMA_ARG_HOST` | Bind IP(s) or `.sock` Unix socket (use `127.0.0.1` for local-only) |
| `--port PORT` | `LLAMA_ARG_PORT` | Listen port (**default `9931` in b12969**, historically `8080` in older builds — always pass `--port` explicitly!) |
| `-m, --model FNAME` | `LLAMA_ARG_MODEL` | Path to GGUF model file (single-model mode) |
| `-c, --ctx-size N` | `LLAMA_ARG_CTX_SIZE` | Context size (`0` = loaded from model metadata) |
| `-ngl, --gpu-layers N` | — | Layers offloaded to Metal (`auto`, `all`, or integer) |
| `--metrics` | `LLAMA_ARG_ENDPOINT_METRICS` | Enables `/metrics` Prometheus endpoint (disabled by default) |
| `--slots` / `--no-slots` | `LLAMA_ARG_ENDPOINT_SLOTS` | Enables `/slots` endpoint (enabled by default) |
| `--api-key KEY` / `--api-key-file FNAME` | — | Bearer auth key(s); prefer `--api-key-file` to avoid exposing key in `ps` |
| `--jinja` / `--no-jinja` | `LLAMA_ARG_JINJA` | Jinja chat template engine (enabled by default in b12969) |
| `--no-ui` / `--no-webui` | `LLAMA_ARG_UI` | Disables built-in web UI |
| `-lm, --load-mode MODE` | — | `auto` (mmap) or `dio` (direct I/O, used by Hermes) |
| `--models-dir PATH` / `--models-preset PATH` | `LLAMA_ARG_MODELS_DIR` / `LLAMA_ARG_MODELS_PRESET` | Enables multi-model router mode |
| `--models-max N` | — | Max concurrent models in router mode (default `4`, `0` = unlimited) |
| `--models-autoload` / `--no-models-autoload` | — | Auto-load router models on demand |
| `--models-memory-margin N` | — | MiB to keep free per device; evicts LRU models automatically |

---

## 5. macOS System APIs & Apple Foundation Models

### 5.1 Apple Foundation Models (`FoundationModels.framework`)

Verified directly from `/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/System/Library/Frameworks/FoundationModels.framework/Versions/A/Modules/FoundationModels.swiftmodule/arm64e-apple-macos.swiftinterface` and live runtime probe on macOS `27.2.1` (Swift `6.4.2`).

#### Compilation & Availability Guard Pattern (Swift 6)
Always wrap imports and usages with both `#if canImport(FoundationModels)` and `@available(macOS 26.0, *)` so Switchboard compiles cleanly even if built against an older SDK or launched on macOS 15:

```swift
#if canImport(FoundationModels)
import FoundationModels
#endif

public enum AppleFoundationModelStatus: Sendable, Equatable {
    case available(contextSize: Int, variantName: String?)
    case unavailable(reason: String)
    case unsupportedOS
}

public func probeAppleFoundationModel() -> AppleFoundationModelStatus {
    #if canImport(FoundationModels)
    guard #available(macOS 26.0, *) else {
        return .unsupportedOS
    }
    let model = SystemLanguageModel.default
    switch model.availability {
    case .available:
        let variantName: String?
        if #available(macOS 27.0, *) {
            variantName = model.variant.displayName // e.g. "AFM 3 Core"
        } else {
            variantName = nil
        }
        return .available(contextSize: model.contextSize, variantName: variantName)
    case .unavailable(let reason):
        switch reason {
        case .deviceNotEligible:
            return .unavailable(reason: "Device not eligible for Apple Intelligence")
        case .appleIntelligenceNotEnabled:
            return .unavailable(reason: "Apple Intelligence is turned off in System Settings")
        case .modelNotReady:
            return .unavailable(reason: "On-device model assets are downloading or not ready")
        @unknown default:
            return .unavailable(reason: "Unavailable (\(reason))")
        }
    }
    #else
    return .unsupportedOS
    #endif
}
```

#### Exact Verified Swift 6 Signatures

1. **`SystemLanguageModel`** (`@available(macOS 26.0, *)`, `final public class : Sendable, Observable`):
   - `public static var `default`: SystemLanguageModel { get }`
   - `convenience public init(useCase: UseCase = .general, guardrails: Guardrails = .default)` (`UseCase`: `.general`, `.contentTagging`; `Guardrails`: `.default`, `.permissiveContentTransformations`)
   - `public var availability: Availability { get }` (`@frozen public enum`: `.available`, `.unavailable(UnavailableReason)`)
   - `public var isAvailable: Bool { get }`
   - `public var contextSize: Int { get }` (`@available(macOS 26.0, *)`, `@backDeployed(before: macOS 26.4)` — returns `4096` on macOS 26 and `_contextSize` on macOS 27; observed `4096` on this Mac)
   - `public var supportedLanguages: Set<Locale.Language> { get }`
   - `public func supportsLocale(_ locale: Locale = Locale.current) -> Bool`
   - **macOS 26.4+**: `func tokenCount(for prompt: some PromptRepresentable) async throws -> Int` (also overloads for `Instructions`, `[any Tool]`, `GenerationSchema`, `Collection<Transcript.Entry>`).
   - **macOS 27.0+**: `public var variant: SystemLanguageModel.Variant { get }` (`variant.displayName`, observed `"AFM 3 Core"`; static presets `.core3`, `.coreAdvanced3`).

2. **`LanguageModelSession`** (`@available(macOS 26.0, *)`, `final public class : Observable, @unchecked Sendable`):
   - **macOS 26.0+ initializers**:
     - `convenience public init(model: SystemLanguageModel = .default, tools: [any Tool] = [], instructions: String? = nil)`
     - `convenience public init(model: SystemLanguageModel = .default, tools: [any Tool] = [], instructions: Instructions? = nil)`
     - `convenience public init(model: SystemLanguageModel = .default, tools: [any Tool] = [], transcript: Transcript)`
   - **macOS 27.0+ generic initializers**: `init(model: some LanguageModel, tools: ..., instructions: ...)`
   - **State & prewarming**:
     - `public var isResponding: Bool { get }`
     - `public var transcript: Transcript { get }` (mutable on macOS 27.0+)
     - `public func prewarm(promptPrefix: Prompt? = nil)`
     - **macOS 27.0+**: `public var usage: LanguageModelSession.Usage { get }` (`input.totalTokenCount`, `input.cachedTokenCount`, `output.totalTokenCount`, `output.reasoningTokenCount`, `totalTokenCount`).

3. **Non-streaming `respond(to:)`** (`@available(macOS 26.0, *)`):
   ```swift
   let session = LanguageModelSession(instructions: "You are concise.")
   let options = GenerationOptions(
       samplingMode: .random(probabilityThreshold: 0.9),
       temperature: 0.7,
       maximumResponseTokens: 512
   )
   let response: LanguageModelSession.Response<String> = try await session.respond(
       to: prompt,
       options: options
   )
   let text: String = response.content
   ```
   - Note on `GenerationOptions`: **`samplingMode:`** is `@backDeployed(before: macOS 27.0)` and works on macOS 26.0+; the older `sampling:` parameter/property is deprecated in the macOS 27 SDK. Prefer `samplingMode:` to avoid deprecation warnings.

4. **Streaming `streamResponse(to:)`** (`@available(macOS 26.0, *)`):
   ```swift
   let stream = session.streamResponse(to: prompt, options: options)
   var emittedLength = 0
   for try await snapshot in stream {
       // IMPORTANT: snapshot.content is CUMULATIVE (full text so far), NOT a delta!
       let fullText = snapshot.content
       if fullText.count > emittedLength {
           let delta = String(fullText.dropFirst(emittedLength))
           emittedLength = fullText.count
           onDelta(delta)
       }
   }
   ```
   - `ResponseStream<String>` conforms to `AsyncSequence` with `Element == ResponseStream<String>.Snapshot` (`.content: String`, `.rawContent: GeneratedContent`, and on macOS 27+ `.usage` & `.transcriptEntries`), plus `func collect() async throws -> Response<String>`.
   - **Concurrency constraint**: A `LanguageModelSession` handles **one request at a time**; concurrent calls throw `LanguageModelSession.Error.concurrentRequests` (macOS 27+) / `LanguageModelSession.GenerationError.concurrentRequests` (macOS 26). Guard with `session.isResponding` or serialize behind an actor.
   - **Error API migration (macOS 26 → 27)**: `LanguageModelSession.GenerationError` is deprecated in macOS 27.0 in favor of `LanguageModelError` (`.contextSizeExceeded`, `.rateLimited`, `.guardrailViolation`, `.refusal`, `.timeout`, etc.), `SystemLanguageModel.Error`, and `LanguageModelSession.Error`. Catch `any Error` and format `error.localizedDescription` (all conform to `LocalizedError`), branching on `#available(macOS 27.0, *)` only when specific structured recovery is needed.

---

### 5.2 No-Sudo Apple Silicon Telemetry APIs (Swift 6)

All APIs below were executed and verified live without `sudo` on macOS `27.2.1` / Apple M1 Pro (`Fixtures/system/telemetry-sample.json`).

#### A. Unified Memory & Swap (`Darwin.Mach` + `Foundation` + `Metal`)
- **Total physical RAM**:
  ```swift
  let totalBytes = ProcessInfo.processInfo.physicalMemory // UInt64 (34_359_738_368 = 32 GiB)
  ```
- **Mach VM statistics (`host_statistics64` + `vm_statistics64`)**:
  ```swift
  var vmStats = vm_statistics64()
  var count = mach_msg_type_number_t(
      MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
  )
  let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
          host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
      }
  }
  let pageSize = UInt64(vm_kernel_page_size) // 16_384 on Apple Silicon
  // Activity Monitor-aligned breakdown:
  let wiredBytes = UInt64(vmStats.wire_count) * pageSize
  let compressedBytes = UInt64(vmStats.compressor_page_count) * pageSize
  let internalBytes = UInt64(vmStats.internal_page_count) * pageSize
  let purgeableBytes = UInt64(vmStats.purgeable_count) * pageSize
  let appMemoryBytes = internalBytes > purgeableBytes ? (internalBytes - purgeableBytes) : 0
  let cachedFilesBytes = UInt64(vmStats.external_page_count) * pageSize
  let memoryUsedBytes = appMemoryBytes + wiredBytes + compressedBytes
  ```
  - **Edge case**: Always use `vm_kernel_page_size` (16 KiB on Apple Silicon, 4 KiB on Intel) rather than hardcoding 4096. Also check `internalBytes > purgeableBytes` before subtracting to avoid `UInt64` underflow.
- **Swap usage (`sysctlbyname("vm.swapusage")`)**:
  ```swift
  var swap = xsw_usage()
  var size = MemoryLayout<xsw_usage>.size
  if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
      // swap.xsu_total, swap.xsu_used, swap.xsu_avail (UInt64 bytes)
  }
  ```
- **GPU / Metal working-set budget**:
  - `MTLCreateSystemDefaultDevice()`:
    - `device.name` (e.g. `"Apple M1 Pro"`), `device.hasUnifiedMemory` (`true`), `device.recommendedMaxWorkingSetSize` (`UInt64` bytes — reflects `iogpu.wired_limit_mb` if customized, otherwise ~66–75% of RAM on stock macOS).
  - Optional sysctl check: `sysctlbyname("iogpu.wired_limit_mb", ...)` (`UInt32`/`Int64`, observed `32768` MiB on this Mac; `0` means default OS limit).

#### B. GPU Utilization & GPU Memory (`IOKit` `IOAccelerator`, No Sudo)
```swift
var iterator: io_iterator_t = 0
if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS {
    defer { IOObjectRelease(iterator) }
    var service = IOIteratorNext(iterator)
    while service != 0 {
        defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
        var unmanagedProps: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(service, &unmanagedProps, kCFAllocatorDefault, 0) == KERN_SUCCESS,
           let dict = unmanagedProps?.takeRetainedValue() as? [String: Any],
           let perf = dict["PerformanceStatistics"] as? [String: Any] {
            let deviceUtilPct = perf["Device Utilization %"] as? Int
            let rendererUtilPct = perf["Renderer Utilization %"] as? Int
            let tilerUtilPct = perf["Tiler Utilization %"] as? Int
            let inUseGpuBytes = perf["In use system memory"] as? UInt64
            let allocGpuBytes = perf["Alloc system memory"] as? UInt64
            let modelName = dict["model"] as? String          // "Apple M1 Pro"
            let coreCount = dict["gpu-core-count"] as? Int     // 16
        }
    }
}
```
- **Swift 6 / macOS note**: Use `kIOMainPortDefault` (replaces deprecated `kIOMasterPortDefault`). Always release both `iterator` and each `service` with `IOObjectRelease` to avoid Mach port leaks on periodic polling!

#### C. Thermal State (No Sudo)
1. **Official Public API (Primary — App Store & Sandbox safe)**:
   - `ProcessInfo.processInfo.thermalState` → `.nominal` (`0`), `.fair` (`1`), `.serious` (`2`), `.critical` (`3`).
   - Observe changes reactively via `NotificationCenter.default.notifications(named: ProcessInfo.thermalStateDidChangeNotification)`.
2. **Optional Non-Sandboxed Apple Silicon Die Temperatures (`IOKit` HID Private SPI)**:
   - Confirmed working **without sudo** on macOS 27.2.1 via `dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)`:
     - Symbols: `IOHIDEventSystemClientCreate`, `IOHIDEventSystemClientSetMatching` (`["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5]`), `IOHIDEventSystemClientCopyServices`, `IOHIDServiceClientCopyProperty(..., "Product")`, `IOHIDServiceClientCopyEvent(..., 15, 0, 0)`, `IOHIDEventGetFloatValue(..., 15 << 16)`.
     - Returns 64 Apple Silicon thermal sensors on this M1 Pro (e.g., `PMU tdie2`, `PMU tdie6`, `PMU tdie7`, `PMU tdie8`, `PMU tdie10`).
   - **Contract recommendation**: Use `ProcessInfo.processInfo.thermalState` as the primary contract; treat `IOHIDEventSystemClient` die temperatures strictly as an optional best-effort enhancement that degrades gracefully to `nil` if unavailable or restricted.
