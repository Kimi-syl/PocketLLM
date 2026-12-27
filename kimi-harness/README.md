# Kimi Harness

**A state-capsule-first coding agent harness in Rust, with a native NSH + GPUI desktop console.**

Kimi Harness does not resend the whole transcript every model call. The model gets a compact **state capsule** — goal, progress, current step, decisions, constraints, blockers, next step — plus a small working set, a few bounded recent turns, and an append-only trail of new events. The full transcript and every tool output stay in local SQLite and are retrieved only as bounded excerpts when relevant.

**The name Kimi is the harness owner's name — yours — not a model vendor.** Kimi Harness is not a Moonshot AI product and has no provider-specific default. It speaks the OpenAI Chat Completions API (including streaming and tool calls) against whatever compatible endpoint you configure, supports stdio MCP tools, and adds quota-aware routing, pre-run verification, persisted events, session resume, poisoned-session detection/salvage, and measurement-honest reporting.

> **Status:** the Rust workspace and UI tests pass locally. The CLI was smoke-tested end to end against a local fake OpenAI-compatible server, in streaming and non-streaming modes. **No real model endpoint was called in this build session** (no key was supplied); real-account model availability, cache-hit rates and provider quota behaviour remain to be observed with your credentials.

## Features

- **State capsule:** goal, progress, current step, decisions, constraints, blockers, next step. Deterministic rendering and revision history. The model updates it at milestones with `update_state`.
- **Local searchable history:** SQLite + FTS5 with a `LIKE` fallback; `history_search` / `history_read` return bounded excerpts. Full tool outputs remain searchable after live context pruning.
- **Cache-aware, input-optimised context:** one immutable system prompt, deterministic tool schema order, append-only messages inside an epoch, compact state deltas, bounded reads/searches, unified diffs returned from writes/edits, tool-result pruning, and deliberate epoch rollover. Assistant `reasoning_content` is preserved and round-tripped across tool turns for models that use it.
- **OpenAI-compatible client:** non-streaming and SSE Chat Completions, fragmented tool-call assembly, reasoning content, usage normalisation, failover only before output is emitted, sanitised error messages. Common cache usage spellings such as `cached_tokens`, nested `prompt_tokens_details.cached_tokens`, and `prompt_tokens_details.cache_write_tokens` are normalised across compatible endpoints.
- **Quota-aware routing:** priority routes with context-fit checks, local per-route RPM / TPM / 24h token / per-run caps, persistent cooldowns from `Retry-After` and transient errors, automatic failover. These are **local safety budgets**, not claims about provider limits.
- **Verification before long runs:** cheap local preflight always; long runs also require configured verification commands to pass, can probe `GET /models`, and must have local headroom for multiple calls. Failure aborts before any model call.
- **Event-driven progress:** all transitions are durable events and can stream live from the CLI (`--events`); the UI polls persisted events (see [docs/UI.md](docs/UI.md)).
- **Session resume:** durable loop state and a tool-execution journal. A crash while a side-effecting tool is running produces an explicit “UNKNOWN, verify before retrying” notice rather than silently repeating the side effect.
- **Poison detection and salvage:** structural/protocol checks, three identical no-progress tool outcomes in a row, repeated session-specific provider errors. `salvage` quarantines the old session and forks a healthy child from the last valid capsule with copied searchable history.
- **Honest reporting:** provider usage and local character-based estimates are kept separate; missing fields stay `null`/missing, never zero. Cache hit rate only uses responses that reported both cached and prompt tokens. No invented monetary savings.
- **Built-in tools + MCP:** `read_file`, `write_file`, `edit_file`, `list_dir`, `search_files`, `run_shell` (opt-in), `history_search`, `history_read`, `update_state`; stdio MCP servers are discovered and called as `mcp__<server>__<tool>`.
- **Native UI:** NSH (Native Shell) 0.10.1 TSX console targeting the GPUI host on Windows, with headless tests and a demo snapshot.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), [docs/OPERATIONS.md](docs/OPERATIONS.md), [docs/DESIGN_DECISIONS.md](docs/DESIGN_DECISIONS.md), and [docs/UI.md](docs/UI.md).

## Quick start

Requirements: Rust stable + Cargo (tested on Rust 1.100, Windows GNU); Python 3 is optional for the keyless demo. The harness binary has no Python runtime dependency and no default model provider.

This checkout already has a provider-neutral [kimi.toml](kimi.toml) in the project root: its `[[routes]]` block is the starter's generic OpenAI Chat Completions route (`base_url = "https://your-provider.example/v1"`, `model = "your-model-id"`, `api_key_env = "LLM_API_KEY"`) and it contains no key.

```powershell
cd D:\kimi-harness
cargo build --release -p kimi-cli
# Replace the placeholder base_url and model in kimi.toml (or use the GUI's Configure endpoint screen).
$env:LLM_API_KEY = "your-key-for-that-endpoint"
.\target\release\kimi-harness.exe verify
.\target\release\kimi-harness.exe run "Inspect this workspace and write a short status report."
```

No `kimi.toml` yet? `kimi-harness init` writes the same deliberately generic placeholder route; it is valid TOML but cannot make a real call until you replace those values with your endpoint and model. For example, use your own provider's base URL ending in `/v1`, the exact model ID your account can call, and the environment variable holding its key. The annotated reference is [crates/kimi-core/kimi.example.toml](crates/kimi-core/kimi.example.toml).

`kimi-harness config` (add `--json`) reports each route's endpoint, model and whether a key resolves, without printing the key. `kimi-harness configure --base-url URL --model ID [--route NAME]` updates the route in place (comments preserved); add `--api-key-stdin` or `--api-key-file PATH` to store a key as `api_key` — the staged file is read and removed, and the key never appears in process arguments or status output.

### Keyless smoke test

```powershell
# terminal 1
python scripts\fake_provider.py --port 18099

# terminal 2: create .tmp\fake\kimi.toml as shown below, then run:
.\target\debug\kimi-harness.exe --config .tmp\fake\kimi.toml run "Set the smoke-test state and greet me."
```

```toml
[harness]
workspace = "."
data_dir = ".kimi"
max_turns = 4
stream = true
[verification]
long_run_threshold = 10
[[routes]]
name = "fake"
base_url = "http://127.0.0.1:18099/v1"
model = "fake-model"
api_key = "test-key"
context_window = 64000
```

The fake calls `update_state` once, then returns a greeting. Restart it for each scripted session.

### CLI

| Command | Purpose |
|---|---|
| `init [--force]` | Write starter `kimi.toml` |
| `config [--json]` | Report routes and readiness (never prints keys) |
| `configure --base-url URL --model ID [--route NAME] [--api-key-stdin] [--api-key-file PATH] [--json]` | Create/update the primary route; a staged key file is removed after reading |
| `run <TASK>...` | Create and run a session |
| `resume <ID> [--prompt ...] [--auto-salvage]` | Continue pending work or send a follow-up |
| `verify [--session ID]` | Preflight checks without model calls; long-run checks may run configured commands |
| `sessions`, `show <ID>` | List / inspect sessions (capsules, working set, status) |
| `events <ID> [--follow]` | Read or follow durable lifecycle events |
| `search <ID> <QUERY>...` | Bounded full-text history search |
| `report <ID>` | Provider-reported usage, cache coverage, tool/context totals |
| `doctor <ID>` | Diagnose corruption and poison signals |
| `salvage <ID> [--resume]` | Quarantine and fork a healthy child session |

Global `--config PATH`; run flags `--max-turns N`, `--route NAME`, `--stream`/`--no-stream`, `--json`, `--events`. `--json` reserves stdout for one JSON result and sends `--events` as JSONL on stderr. Exit codes: `0` completed, `2` paused, `1` failed/poisoned/error. `run --help` lists every option.

## Native desktop UI (NSH + GPUI)

**To open the GUI, double-click [Start-Kimi-Harness-GUI.cmd](Start-Kimi-Harness-GUI.cmd) in the project root** and keep its console window open. The console `kimi-harness.exe` is not the GUI.

The launcher uses `kimi.toml` next to it (or `KIMI_HARNESS_CONFIG` when that is already set). On startup the bridge asks the built CLI for `config --json`:

- **Usable route** — a non-placeholder base URL/model whose key resolves from the environment or the config, or a deliberately keyless local route (both `api_key_env` and `api_key` omitted) — connects **live** automatically.
- **Not ready** — invalid or missing `kimi.toml`, a missing key, no enabled route, or the template's placeholder endpoint — opens the **Configure endpoint** screen instead of demo mode. With this checkout's keyless root config you see it immediately: base URL, model and masked API key fields, **Save & connect**, and an explicit **Explore demo instead** button. See the [setup screen](docs/images/configure-endpoint.png).

**Save & connect** asks the CLI's `configure` command to update the primary route in `kimi.toml`; a pasted key is handed over in a one-shot file under the app data directory that the CLI deletes after reading. The app never puts the key in process arguments or displays it again. The CLI keeps `api_key_env = "LLM_API_KEY"` and stores the pasted key as the route's inline `api_key` fallback: it is plaintext in `kimi.toml`, which is gitignored for that reason — keep it private. `LLM_API_KEY` and a few common provider variable names (listed in `ui/nsh.json`) are forwarded from the host environment; a route using another env-var name needs that name added to `capabilities.process.env`, or paste its key in the setup screen. Demo runs are simulated locally and are now only reachable through **Explore demo instead**, or as a fallback when no CLI can be reached at all.

```powershell
# Live via an explicit config and environment key (omit KIMI_HARNESS_CONFIG to use the root kimi.toml):
$env:KIMI_HARNESS_CONFIG = "D:\kimi-harness\kimi.toml"
$env:LLM_API_KEY = "your-key-for-that-endpoint"
cd D:\kimi-harness\ui
& "$env:LOCALAPPDATA\nsh\bin\nsh.exe" run . --target gpui
```

The native console has a session sidebar, timeline, composer, and inspectors for the state capsule, runtime/cache metrics, quota/routes and local history search. The live bridge runs `kimi-harness ... --json --events`, adopts the real session id from the first event, and refreshes persisted events while running.

NSH is installed here at `%LOCALAPPDATA%\nsh\bin\nsh.exe` (v0.10.1). `ui/nsh.json` grants the local CLI paths, the config and provider-key env vars, and write access to `${dataDir}` plus the gitignored `.kimi` folder (used to stage a pasted key for the CLI); `ui/src/bridge.ts` contains this checkout's Windows path constants — update both if you move the project or use another OS. `nsh check` passes with no type errors; `nsh test` passes 6/6 hermetic tests and reports 2 real-GPUI smoke tests as skipped unless `KIMI_HARNESS_CONFIG` is exported for them. The real GPUI host was exercised headlessly: the keyless root config rendered the setup screen ([screenshot](docs/images/configure-endpoint.png)), and an interactive save against a disposable config updated that file and switched the app to live mode. No real provider endpoint was called. See [docs/UI.md](docs/UI.md) and [ui/README.md](ui/README.md).

## Configuration

Core harness fields: `workspace`, `data_dir`, `max_turns`, `max_context_tokens`, `reserve_output_tokens`, `max_output_tokens`, `max_tool_result_chars`, `max_history_excerpt_chars`, `recent_turns`, `allow_shell` (default `false`), `stream`, `auto_salvage`, `poison_loop_threshold`.

`[verification]`: `long_run_threshold`, `commands`, `probe_provider`, `command_timeout_secs`, `initial_context_threshold`. Runs with a turn budget above the threshold are long runs; configure commands such as `["cargo test"]`.

`[[routes]]`: `name`, `base_url`, `model`, `api_key_env` or `api_key`, `priority` (lower tried first), `context_window`, `max_output_tokens`, `enabled`, `headers`, `extra_body`, and `[routes.quota]` (`requests_per_minute`, `tokens_per_minute`, `tokens_per_day`, `max_requests_per_run`).

`[mcp_servers.<name>]`: `command`, `args`, `env`, `cwd`, `enabled` (default true). See [docs/OPERATIONS.md](docs/OPERATIONS.md#mcp).

## Validation

Tests run in this workspace on 2026-12-19/20 local time. These are counts, not performance benchmarks.

| Suite | Result |
|---|---|
| `cargo test -p kimi-core --lib` | 11 passed |
| `cargo test -p kimi-provider` | 28 passed |
| `cargo test -p kimi-tools` | 24 passed (4 unit, 15 built-ins, 5 MCP) |
| `cargo test -p kimi-engine --lib --test e2e` | 16 passed (10 unit, 6 end-to-end) |
| `cargo test -p kimi-cli` | 15 passed |
| `nsh check` (`ui/`) | exit 0, no type errors |
| `nsh test` (`ui/`) | 6 passed, 0 failed; 2 GPUI smoke tests skipped by default |
| `nsh test GpuiDesktop.test.tsx --target gpui --headless` | 2 passed on the real GPUI host: keyless setup screen + screenshot; interactive save into a disposable `kimi.toml` switched to live mode (CLI then reported `needs_setup: false`, `key_source: "config"`) |

The engine end-to-end tests use a scripted local OpenAI-compatible server. They cover: a `write_file` + `update_state` tool loop with stable system prefix/tool order, append-only prefixes, reasoning-content round-trip, diff-only edit output, state-delta injection, and reported cache accounting; large-output pruning and epoch rollover before overflow with full history still searchable; resuming an interrupted side-effecting call without re-executing it; detecting a 3-call identical loop, quarantining, forking a searchable healthy child and resuming it; a failing long-run verification command blocking every model call; and provider failure leaving a resumable failed session with no fabricated usage.

Manual CLI smoke with the local fake server: streaming run completed in 2 model calls / 1 tool call; JSON-mode run recorded 2 responses, 160 cached of 260 prompt tokens (rate 0.6153846), 1 successful tool, 16 persisted events, a matching history search, and a healthy doctor result.

Not validated here: real model-provider billing/cache/quota behaviour, live MCP servers beyond the crate's mock server, packaged installers, non-Windows hosts. Known limits are documented in [docs/OPERATIONS.md](docs/OPERATIONS.md#limits-and-security).

## Layout

```text
crates/kimi-core      capsule, deterministic prompt rendering, SQLite/FTS, usage/events types
crates/kimi-provider  OpenAI-compatible HTTP/SSE client, usage normalisation, quota router
crates/kimi-tools     built-in tools, path confinement, stdio MCP client
crates/kimi-engine    run loop, verification, poison diagnosis, salvage, reporting
crates/kimi-cli       `kimi-harness` binary
ui/                   NSH TSX native console (GPUI host target), demo snapshot, UI tests
kimi.toml             provider-neutral starter route for this checkout (placeholder endpoint/model, no key)
scripts/fake_provider.py  local scripted OpenAI-compatible server for keyless smoke tests
docs/                 architecture, operations, design decisions, UI notes
```
