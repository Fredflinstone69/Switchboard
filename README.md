# Switchboard

**Native macOS control center, unified model vault, and OpenAI/Anthropic smart router for local AI engines on Apple Silicon.**

Built in Swift 6 and SwiftUI for macOS 15+ (Apple Silicon), Switchboard unifies local LLM engines behind a single menu-bar + desktop app and a persistent background XPC helper (`SwitchboardHelper`) so routing, idle unloads, and disk operations keep running even when the main window is closed.

---

## Features

- **Unified Control Center & Menu Bar** — Live Apple Silicon telemetry (unified memory, swap, GPU, thermal state), per-engine daemon vs. API serving status, loaded models, and one-click start/stop/unload controls.
- **Install Engines Tab** — Guided native installation and setup for local AI engines directly from Switchboard via `SwitchboardHelper`.
- **Model Vault & Zero-Copy Reclaim Disk** — Multi-engine and custom-folder scanning with background SHA-256 hashing, duplicate detection, and zero-copy sharing via APFS `clonefile(2)` / hardlinks / symlinks. Every reclaim operation runs as a dry-run preview first and logs to a SQLite **Undo Journal** for atomic rollback.
- **SmartRouter (`http://127.0.0.1:4000`)** — Single local API gateway supporting:
  - OpenAI-compatible endpoints (`/v1/chat/completions`, `/v1/completions`, `/v1/embeddings`, `/v1/models`)
  - Anthropic Messages API (`/v1/messages`) with full SSE streaming translation
  - Engine-namespaced routing (`ollama/...`, `lmstudio/...`, `strata/...`, `llamacpp/...`, `mlx/...`, `apple/...`), model aliases, fallback chains, and on-demand start/load
  - Localhost-only binding by default; enabling LAN or Tailscale exposure automatically enforces `Authorization: Bearer` / `x-api-key` authentication validated against SHA-256 hashed keys
- **Memory Governor (Traffic Cop)** — Unified-memory & KV-cache estimation, eviction policies (ask / LRU / refuse), idle model unloads, and one-click "Free RAM Now".
- **Fit Advisor** — Estimates whether local or Hugging Face models will fit in your Mac's unified memory and predicts token throughput using local benchmark history.

---

## Supported Engines

Switchboard detects engines dynamically at runtime (processes, config files, and home pointer files — no hardcoded paths or ports):

| Tier | Engines | Mode / Notes |
| :--- | :--- | :--- |
| **Tier 1** | **Ollama**, **LM Studio**, **Strata**, **llama.cpp**, **MLX family** (`mlx-lm`, `oMLX`, `vllm-mlx`, `rapid-mlx`, `Swama`) | Full lifecycle & model management. Externally managed **Hermes `llama-server`** (`llamacpp-hermes`) is auto-detected in read-only **observed** mode unless explicitly opted in. |
| **Tier 2** | **Jan**, **Apple Foundation Models** (macOS 26+), **Hugging Face Cache**, **Exo** | Local inference (`apple/...` via `FoundationModels`), model source scanning, and cluster status monitoring. |
| **Tier 3** | **Draw Things**, **ComfyUI**, **whisper.cpp**, **Local TTS** | Feature-flagged (off by default). |

---

## Safety Invariants

1. **Never delete the last copy** — Verified surviving SHA-256 copy check before any reclaim/dedup mutation.
2. **Never mutate files of an active engine** — Blocks file operations while an engine process is running.
3. **Protect bundled & engine-internal storage** — LM Studio bundled models and Ollama multi-blob MLX tensor manifests are excluded from zero-copy cloning and destructive reclaim.
4. **Dry-run + Undo Journal** — Every disk reclaim previews first and records rollback metadata in SQLite.
5. **Observed engines stay read-only** — Externally managed runtimes (e.g., Hermes `llama-server`) are never stopped or altered without explicit user opt-in.
6. **Zero secrets persisted in logs** — Upstream engine bearer tokens are read in memory only and never logged or exported.

---

## Requirements

- **macOS 15.0+** on **Apple Silicon** (`arm64`)
- **Swift 6.0+ Command Line Tools** (`xcode-select --install`) — **no Xcode.app required**

---

## Quick Start

### 1. Build & Bundle `Switchboard.app`

Compiles `SwitchboardApp` and `SwitchboardHelper` (using SwiftPM when available, or falling back seamlessly to direct Swift 6 CLT compilation via `scripts/build-clt.sh`), assembles `build/Switchboard.app`, and ad-hoc signs both binaries:

```bash
./scripts/bundle-app.sh
```

*(Pass `debug` for a debug build: `./scripts/bundle-app.sh debug`.)*

### 2. Install the Background Helper LaunchAgent

Registers and starts `~/Library/LaunchAgents/com.switchboard.helper.plist` (`MachService: com.switchboard.helper`) so `Switchboard.app` communicates with `SwitchboardHelper` over native `NSXPCConnection` and SmartRouter stays online in the background:

```bash
./scripts/install-launchagent.sh
```

### 3. (Optional) Create a Desktop Auto-Launcher

Generates a native double-clickable `~/Desktop/Launch Switchboard.app` with an embedded squircle icon that ensures your local engines, `SwitchboardHelper` (`:4000`), and `Switchboard.app` are all up and ready without opening a Terminal window:

```bash
./scripts/install-desktop-launcher.sh
```

### 4. Run the Test Suite

Compiles and runs all 5 Swift Testing suites (`SwitchboardCoreTests`, `SwitchboardAdaptersTests`, `SwitchboardVaultTests`, `SwitchboardRouterTests`, `SwitchboardUITests`) natively on CLT against sanitized fixtures in `Fixtures/`:

```bash
./scripts/test-clt.sh
```

If you have full Xcode installed, you can also run `swift test` or generate an Xcode project with `xcodegen generate`.

---

## Using SmartRouter

Once `SwitchboardHelper` is running, point any OpenAI or Anthropic SDK/client at `http://127.0.0.1:4000`:

```bash
# OpenAI Chat Completions
curl http://127.0.0.1:4000/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "ollama/qwen3.5:4b",
    "messages": [{"role": "user", "content": "Hello from Switchboard!"}]
  }'

# Anthropic Messages API (translated automatically to any local engine)
curl http://127.0.0.1:4000/v1/messages \
  -H "Content-Type: application/json" \
  -H "anthropic-version: 2023-06-01" \
  -d '{
    "model": "lmstudio/qwen2.5-coder-7b",
    "max_tokens": 256,
    "messages": [{"role": "user", "content": "Write a Swift Fibonacci function."}]
  }'
```

---

## Architecture & Documentation

- **[Architecture Overview](docs/ARCHITECTURE.md)** — App + XPC LaunchAgent topology, SwiftPM module boundaries, SQLite schema, and safety invariants.
- **[Engine Wire Contracts](docs/ENGINE_CONTRACTS.md)** — Verified CLI/HTTP contracts and sanitized fixtures for Ollama, LM Studio, Strata, Hermes `llama-server`, and Apple Foundation Models.
- **`Package.swift` / `project.yml`** — SwiftPM targets (`SwitchboardCore`, `SwitchboardAdapters`, `SwitchboardVault`, `SwitchboardRouter`, `SwitchboardUI`, `SwitchboardApp`, `SwitchboardHelper`) and XcodeGen spec.
