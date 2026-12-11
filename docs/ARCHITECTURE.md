# Switchboard Architecture

> Native macOS 15+ Apple Silicon (Swift 6 + SwiftUI) control center for local AI engines, deduplicated model storage, unified OpenAI/Anthropic routing, and unified-memory governance.

## 1. System Topology (Option #2: App + Bundled Helper over XPC)

Switchboard separates UI presentation from long-lived routing, engine watching, and disk operations so **SmartRouter (`127.0.0.1:4000`), idle unloads, and background hashing survive closing the main SwiftUI window**:

```
┌──────────────────────────────────────────────────────────────────────┐
│  Switchboard.app (MenuBarExtra + Main Window, non-sandboxed)         │
│  Target: SwitchboardApp -> SwitchboardUI (SwiftUI + @Observable)     │
│  Talks exclusively through `SwitchboardIPCTransport`                 │
└───────────────────────────────┬──────────────────────────────────────┘
                                │ NSXPCConnection (`com.switchboard.helper`)
                                │ JSON-encoded Codable envelopes (ISO-8601)
                                │ (Fallback: `InProcessIPCTransport` for swift test)
┌───────────────────────────────▼──────────────────────────────────────┐
│  SwitchboardHelper (Native LaunchAgent + XPC MachService)            │
│  CLT/Standalone: ~/Library/LaunchAgents/com.switchboard.helper.plist │
│  Xcode/SMAppService: Contents/Library/LaunchAgents/com.switchboard…  │
│  Program: Switchboard.app/Contents/MacOS/SwitchboardHelper           │
│  ┌──────────────────┬──────────────────┬───────────────────────────┐ │
│  │ SwitchboardAdapters│ SwitchboardVault│ SwitchboardRouter        │ │
│  │ - EngineRegistry  │ - Scanners       │ - Hummingbird HTTP :4000 │ │
│  │ - Tier 1/2/3      │ - SHA-256 Hasher │ - OpenAI & Anthropic SSE │ │
│  │ - SystemMonitor   │ - APFS clonefile │ - MemoryGovernor         │ │
│  │                   │ - Undo Journal   │ - FitAdvisor             │ │
│  └────────┬──────────┴────────┬─────────┴─────────────┬────────────┘ │
│           └───────────────────┼───────────────────────┘              │
│                               ▼                                      │
│  SwitchboardCore: GRDB SQLite (WAL mode)                             │
│  ~/Library/Application Support/Switchboard/switchboard.sqlite        │
└──────────────────────────────────────────────────────────────────────┘
```

### Non-Sandboxed Runtime Requirement
Both `Switchboard.app` and `SwitchboardHelper` intentionally set `com.apple.security.app-sandbox = false` (with Hardened Runtime enabled) because Switchboard must:
- Inspect user-owned engine storage (`~/.ollama`, `~/.lmstudio`, `~/Documents/Strata`, `~/.cache/huggingface`, `~/.hermes`, external drives).
- Invoke installed engine CLIs (`lms`, `ollama`, `llama-server`, etc.) via `Process` (never via `/bin/sh -c`).
- Perform APFS `clonefile(2)` / hardlinks / symlinks across model folders.
- Bind local HTTP ports (`127.0.0.1:4000`, optionally LAN/Tailscale).

---

## 2. Module Boundaries & Parallel Worker Ownership Map

Each SwiftPM target has a single owning worker so 4 workers can implement in parallel without file collisions:

| Target / Path | Owner | Responsibility | Allowed Dependencies |
| :--- | :--- | :--- | :--- |
| `Sources/SwitchboardCore/`<br>`Tests/SwitchboardCoreTests/`<br>`Package.swift`, `project.yml`, `docs/ARCHITECTURE.md` | `architect` | Shared domain models, protocols, GRDB schema/migrations, XPC/IPC transport, `CommandRunnerProtocol`, typed errors. | `GRDB` |
| `Fixtures/`<br>`docs/ENGINE_CONTRACTS.md` | `fixture-scout` | Real-Mac sanitized CLI/API fixtures and exact wire contracts. | Read-only host inspection |
| `Sources/SwitchboardAdapters/`<br>`Tests/SwitchboardAdaptersTests/` | `adapters` | `EngineRegistry`, `SystemMonitor` (`host_statistics64`, IOKit GPU, `ProcessInfo`), Tier 1/2/3 `EngineAdapter` implementations. | `SwitchboardCore` |
| `Sources/SwitchboardVault/`<br>`Tests/SwitchboardVaultTests/` | `vault` | Engine/folder scanners, background SHA-256 hasher + cache, APFS `clonefile`/hardlink/symlink service, Ollama Modelfile/manifest import, Reclaim Disk dry-run + SQLite undo rollback. | `SwitchboardCore` |
| `Sources/SwitchboardRouter/`<br>`Tests/SwitchboardRouterTests/` | `router` | Hummingbird HTTP server (`/v1/chat/completions`, `/v1/completions`, `/v1/embeddings`, `/v1/models`, `/v1/messages`), SSE translation (OpenAI <-> Anthropic), alias & fallback chains, on-demand start/load, API key auth, `MemoryGovernorService`, `FitAdvisorService`. | `SwitchboardCore`, `Hummingbird` |
| `Sources/SwitchboardUI/`<br>`Sources/SwitchboardApp/`<br>`Tests/SwitchboardUITests/` | `ui` | Native macOS SwiftUI MenuBarExtra, Main Window (Dashboard, Engines, Model Vault, Reclaim Disk, SmartRouter, Aliases, Logs, Fit Advisor, Settings), `SwitchboardAppState`, `SMAppService` registration UI. | `SwitchboardCore` (`SwitchboardApp` also wires fallback) |
| `Sources/SwitchboardHelper/` | Shared integration (coordinator / architect) | Thin composition root wiring `DatabaseManager`, `EngineRegistry`, `ModelVaultService`, `SmartRouterServer`, `MemoryGovernorService`, `FitAdvisorService`, and `NSXPCListener`. | Core + Adapters + Vault + Router |

### Cross-Module Rules
1. Workers NEVER import sibling implementation modules directly (e.g., `SwitchboardRouter` depends on `EngineRegistryProtocol` in `SwitchboardCore`, NOT concrete adapters in `SwitchboardAdapters`).
2. `SwitchboardUI` talks ONLY to `SwitchboardIPCTransport` — never accesses SQLite or engine files directly.
3. All subprocess calls go through injectable `CommandRunnerProtocol` so every adapter and vault test runs deterministically against `Fixtures/` without touching live host engines.

---

## 3. Real-Mac Host Findings & Engine Contract Constraints

Measured on Apple M1 Pro (32 GB unified memory, APFS, macOS 27.2.1, Swift 6.4.2; `FoundationModels.framework` present in SDK). See `docs/ENGINE_CONTRACTS.md` for full captured schemas.

1. **Runtime Detection Only**: Never hardcode engine ports, binary paths, or model directories. Resolve from process inspection, engine config files, and pointer files at runtime.
2. **Ollama 0.40.21 (Dual Storage Model)**:
   - Supports **single-blob GGUF** manifests (`application/vnd.ollama.image.model`) AND **multi-blob MLX/safetensors** manifests (`application/vnd.ollama.image.tensor`, 700–1250 layers per model).
   - In `/api/tags`, MLX models emit `families: null` and omit `context_length` (populated in `/api/show`); manifest digests use `sha256:` while on-disk blobs use `sha256-`.
   - **Rule**: Only single-blob GGUF layers receive `Cloneability.cloneable`. Multi-blob `application/vnd.ollama.image.tensor` models MUST be tagged `Cloneability.nonCloneableEngineInternal(...)` and excluded from zero-copy sharing & blob dedup.
3. **LM Studio 0.4.30+2 (Daemon vs API Serving + Home Pointer + Bundled Models)**:
   - Respect `~/.lmstudio-home-pointer` when resolving LM Studio's home directory.
   - Its background daemon (`--run-as-service`) can be alive while its HTTP API (`:1234`) is OFF (`lms server status --json` -> `{"running":false,"port":1234}`). `EngineStatus` therefore separates `daemonRunning: Bool` from `apiServing: Bool` (`state == .daemonOnly`).
   - Do NOT read `.internal/http-server.json` (internal daemon IPC, e.g. `:41343`) as the user API port — read `.internal/http-server-config.json`. Always pass `-y` to `lms load` and `--all` or `<identifier>` to `lms unload` to prevent TTY prompts.
   - Bundled models in `~/.lmstudio/.internal/bundled-models/` MUST be marked `ModelLocation.isProtected = true` so Reclaim Disk never modifies or deletes them.
4. **Strata 0.2.29 (4-Root Layout & Two-Tier Serving)**:
   - Config lives in `~/.local/share/strata/` (`app-settings.json`, `shell-prefs.json`), host state in `~/.strata/data/` (`native-host.json`, `native-instances/`), and real models in `app-settings.json` `data_dir` (`~/Documents/Strata/Models`, `packs`, `dflash2`), **NOT** `~/.strata/models`.
   - Desktop host defaults to `:47831`; per-model Python `control/serve/server.py` instances bind `:18500–18520` with per-instance random Bearer keys (`/v1/*` accepts `Authorization: Bearer` or `x-api-key`).
5. **Hermes-Managed `llama-server` (Observed Mode, Router Role)**:
   - Detected via `~/.hermes/runtimes/llamacpp/server.json` + `.api_key` (e.g. `127.0.0.1:18434`). Runs in router mode (`/props` -> `"role":"router"`), so `/slots` and `/metrics` require `?model=<id>`.
   - Registered as `EngineID.llamaCppHermes` with `EngineManagementMode.observed`.
   - **Rule**: Switchboard reads health/models and may route to it, but MUST NEVER stop, restart, unload, or modify Hermes files unless the user explicitly enables `allowControlOfObserved` in `engine_configs`.
6. **Apple Foundation Models (macOS 26+/27+)**:
   - Guarded by `#if canImport(FoundationModels)` and `@available(macOS 26.0, *)`. Note that `ResponseStream.Snapshot.content` is **cumulative** (emit deltas when translating to OpenAI/Anthropic SSE), and `GenerationOptions.samplingMode` replaces deprecated `sampling`. Exposed in `SmartRouter` under namespace `apple/...`.
7. **Tier 2 & Tier 3 Scope**:
   - Tier 2: Jan, Apple Foundation Models, Hugging Face cache (`.modelSource`), Exo (`.statusOnly` in v1).
   - Tier 3: Draw Things, ComfyUI, whisper.cpp, local TTS — strictly gated behind `Tier3FeatureFlags` (all `false` by default).

---

## 4. XPC & IPC Protocol Contract

Defined in `Sources/SwitchboardCore/Protocols/SwitchboardXPC.swift`:

- **Mach service name**: `com.switchboard.helper` (`NSXPCListener(machServiceName: "com.switchboard.helper")`)
- **LaunchAgent plist**:
  - CLT-native install (`scripts/install-launchagent.sh`): `~/Library/LaunchAgents/com.switchboard.helper.plist` declaring `MachServices = { "com.switchboard.helper": true }` and `ProgramArguments` pointing to `Switchboard.app/Contents/MacOS/SwitchboardHelper` (works 100% without Xcode.app or Developer ID signing).
  - Xcode / `SMAppService` bundle: `Contents/Library/LaunchAgents/com.switchboard.helper.plist` (`SMAppService.agent(plistName: "com.switchboard.helper.plist")`).
- **Wire interface** (`@objc SwitchboardXPCProtocol`):
  - `ping(reply:)` -> `HelperPingResponse`
  - `getSnapshot(reply:)` -> `DashboardSnapshot`
  - `performEngineAction(_:reply:)` -> `EngineIPCRequest` / `EngineIPCResponse`
  - `performVaultAction(_:reply:)` -> `VaultIPCRequest` / `VaultIPCResponse`
  - `performRouterAction(_:reply:)` -> `RouterIPCRequest` / `RouterIPCResponse`
  - `performMemoryAction(_:reply:)` -> `MemoryIPCRequest` / `MemoryIPCResponse`
  - `performFitQuery(_:reply:)` -> `FitQuery` / `FitAssessment`
- **Error fidelity**: `SwitchboardError` is JSON-serialized inside `NSError.userInfo["switchboardErrorJSON"]` and reconstructed cleanly on the client via `SwitchboardIPCCodec.fromNSError(_:)`.
- **Testing & CLI fallback**: `InProcessIPCTransport` binds directly to `SwitchboardServiceHandler` so `swift test` and dev launches work without registering a LaunchAgent.

---

## 5. SQLite Schema (`switchboard.sqlite`, GRDB WAL Mode)

Managed by `DatabaseManager` in `Sources/SwitchboardCore/Database/DatabaseManager.swift` (`v1_initial_schema`):

| Table | Purpose | Key Columns & Constraints |
| :--- | :--- | :--- |
| `engine_configs` | Per-engine user overrides & opt-in flags | `engine_id` PK, `is_enabled`, `allow_control_observed`, `custom_endpoint_url`, `custom_data_dir` |
| `model_assets` | Deduplicated logical models | `id` PK, `sha256` UNIQUE, `format`, `quantization`, `parameter_count_b`, `size_bytes`, `cloneability`, `cloneability_reason` |
| `model_locations` | Physical file/manifest occurrences | `id` PK, `asset_id` FK (`CASCADE`), `engine_id`, `source_kind`, `path` UNIQUE, `inode`, `volume_uuid`, `is_clone_or_link`, `is_protected` |
| `vault_folders` | Discovered & user scan roots | `id` PK, `path` UNIQUE, `source_kind`, `engine_id`, `is_enabled`, `is_read_only` |
| `hash_cache` | Fast path+size+mtime -> SHA-256 memo | `path` PK, `size_bytes`, `file_mtime`, `inode`, `sha256` |
| `undo_journal` | Atomic rollback log for all disk ops | `id` PK, `batch_id` INDEX, `operation`, `source_path`, `destination_path`, `backup_path`, `sha256`, `status` |
| `model_aliases` | SmartRouter aliases & fallback chains | `alias` PK, `targets_json`, `description` |
| `api_keys` | SHA-256 hashed router API keys | `id` PK, `key_hash` UNIQUE, `key_prefix`, `is_revoked` (plaintext NEVER stored) |
| `request_logs` | SmartRouter request telemetry | `id` PK, `timestamp` INDEX, `endpoint`, `requested_model`, `resolved_engine_id`, `protocol_format`, `streamed`, `status_code`, `latency_ms`, `tokens_per_second` |
| `benchmarks` | Local tok/s history for FitAdvisor | `id` PK, `engine_id`+`format` INDEX, `parameter_count_b`, `context_length`, `generation_tps`, `chip_name` |
| `app_settings` | Key-value JSON settings (`router_config`, `memory_policy`, `app_settings`) | `key` PK, `value_json`, `updated_at` |

---

## 6. Non-Negotiable Safety Invariants

1. **Never delete the last copy**: Before any dedup/reclaim deletion or replacement, verify at least one verified surviving location exists for that `sha256`. Violating this throws `SwitchboardError.lastCopyProtectionTriggered`.
2. **Never mutate files of a running engine**: Before cloning into, deduplicating, or modifying files inside an engine's data directory, check `adapter.canMutateFilesSafely()` (`!status.isAnyProcessActive`). Violating this throws `SwitchboardError.engineBusyCannotMutateFiles`.
3. **Never touch protected/bundled paths or non-cloneable formats**: Locations with `isProtected == true` (e.g. `~/.lmstudio/.internal/bundled-models/`) and assets with `!cloneability.isCloneable` (e.g. Ollama `application/vnd.ollama.image.tensor`) are strictly excluded from destructive or zero-copy mutations.
4. **Dry-run + Undo Journal required**: Every Reclaim Disk or share mutation creates a `ReclaimPlan` preview first and writes `pending` -> `committed` `UndoJournalEntry` rows with safe staging backups so `rollback(batchID:)` restores exact pre-operation state.
5. **Observed engines are read-only by default**: Hermes `llama-server` (`EngineManagementMode.observed`) cannot be stopped, unloaded, or modified unless `EngineConfigRecord.allowControlOfObserved == true`.
6. **Localhost-only by default; mandatory auth on network exposure**: SmartRouter binds `127.0.0.1:4000` with LAN & Tailscale OFF. Whenever `exposeOnLAN || exposeOnTailscale` is true, `RouterConfig.effectiveRequireAPIKey` forces bearer/API-key validation against SHA-256 hashes in `api_keys`.
7. **Zero secrets on disk in logs/fixtures**: Engine bearer tokens (Strata, Hermes `.api_key`) are read in memory at request time and never written into logs, SQLite, or diagnostics.

---

## 7. Milestone 1–5 Delivery Map

| Milestone | Scope | Primary Owner(s) |
| :--- | :--- | :--- |
| **M1 — Foundation & Contracts** | Repo, `Package.swift`, `project.yml`, `SwitchboardCore` (models, protocols, GRDB migrations, XPC/IPC), real-Mac `Fixtures/` & `docs/ENGINE_CONTRACTS.md`. | `architect`, `fixture-scout` |
| **M2 — Engines & Telemetry** | `SystemMonitor` (no-sudo unified memory, swap, IOKit GPU, thermal), Tier 1 adapters (Ollama, LM Studio, Strata, llama.cpp + Hermes observer, MLX family), Tier 2 adapters (Jan, Apple Foundation Models, HF cache, Exo status), Tier 3 feature-flagged stubs. | `adapters` |
| **M3 — Model Vault & Zero-Copy Sharing** | Multi-engine & user-folder scanner, background SHA-256 hasher + SQLite cache, APFS `clonefile` / hardlink / symlink sharing, Ollama manifest+Modelfile creation, Reclaim Disk dry-run + undo journal rollback. | `vault` |
| **M4 — SmartRouter, Traffic Cop & FitAdvisor** | Hummingbird HTTP server on `:4000`, OpenAI + Anthropic `/v1/messages` + SSE translation, namespaced routing, aliases & fallback chains, on-demand start/load, API key auth, `MemoryGovernor` (RAM/KV estimation, ask/LRU/refuse, idle unload, Free RAM now), `FitAdvisor` (local + HF URLs + benchmark history). | `router` |
| **M5 — Native macOS App & Integration** | SwiftUI MenuBarExtra + Main Window (Dashboard, Engines, Vault/Reclaim, Router/Aliases/Logs, Fit Advisor, Settings), `SMAppService` helper registration, end-to-end XPC wiring in `SwitchboardHelper` & `SwitchboardApp`, full integration tests. | `ui` + integration pass |

---

## 8. Build & Toolchain Verification Notes

- **100% CLT-Native Build & Bundle (No Xcode.app Required)**:
  - `swift build` / `swift test` builds all targets directly using Swift 6.4.2 Command Line Tools.
  - `./scripts/bundle-app.sh [release|debug]` compiles `SwitchboardApp` + `SwitchboardHelper`, assembles `dist/Switchboard.app` (with embedded `SwitchboardHelper`, `Info.plist`, and LaunchAgent plist), and ad-hoc signs both binaries with non-sandboxed entitlements.
  - `./scripts/install-launchagent.sh` writes and bootstraps `~/Library/LaunchAgents/com.switchboard.helper.plist` declaring `MachServices: { "com.switchboard.helper": true }` for real native `NSXPCConnection` IPC.
- **CLT-Only SwiftUI Rule (Important for `ui` Worker)**:
  - On macOS 27.2.1 SDK with CLT-only (without Xcode.app), the macOS 27 `@State` macro (`SwiftUIMacros.StateMacro`) is not bundled in CLT, whereas `@Observable` (`ObservationMacros`) and `@Bindable` ARE bundled and compile cleanly. Keep view state in `@Observable @MainActor` state/model classes held as `let` / `@Bindable` properties (do not rely on `@State` macro in CLT-only builds).
- **XcodeGen Support**: Run `xcodegen generate` to generate `Switchboard.xcodeproj` (`Switchboard`, `SwitchboardHelper`, `SwitchboardTests`) whenever full Xcode is available.
- **Host CLT Blocker Note**: If `/Library/Developer/CommandLineTools/usr/lib/swift/pm/ManifestAPI/PackageDescription.swiftmodule/` contains leftover Swift 5.10 `.private.swiftinterface` files alongside Swift 6.4.2's `libPackageDescription.dylib`, `swift package` manifest linking fails until the user removes those stale `.private.swiftinterface` files (`sudo rm -f /Library/Developer/CommandLineTools/usr/lib/swift/pm/ManifestAPI/PackageDescription.swiftmodule/*.private.swiftinterface`) or cleanly reinstalls CommandLineTools (`sudo rm -rf /Library/Developer/CommandLineTools && xcode-select --install`).

