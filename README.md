# Scoot

[English](README.md) | [中文](docs/README.zh.md)

**A fast, <1 MB pure-static local AI agent CLI & TUI written in Zig.**

No Node, no Python, no runtime dependencies — copy a single static binary to your laptop, VPS, NAS, or container and work directly with any OpenAI-compatible backend (omlx, Ollama, vLLM, OpenAI, DeepSeek, OpenRouter).

## Highlights

- **Static Linux CLI**. CI checks that stripped `ReleaseSmall` binaries for `x86_64-linux-musl` and `aarch64-linux-musl` each fit in 1,000,000 bytes. These builds and stripped macOS releases omit unwind tables. Use `-Dstrip=false` for debugging. Both stripped Linux targets also use full link-time optimization (LTO) in this mode.
- **Built-in Raw-Mode TUI** (`scoot` / `scoot tui`): zero-dependency POSIX `termios` full-screen interface with live SSE streaming (including `reasoning_content`), live header token/speed counters, scrollable CJK-aware viewport, inline `[y]/[a]/[n]` tool confirmation, and `/help`, `/clear`, `/model`, `/mode`, `/mcp`, `/vault`, `/usage`, `/skills`, `/sessions`, `/resume`, `/fork`, `/exit`.
- **Ergonomic Unix CLI**:
  - Direct prompt: `scoot "summarize this repo"`
  - Pipe stdin: `git diff | scoot "write a commit message"`
  - Session resume: `scoot -c "continue from there"` or `scoot --resume <id>`
  - Auto-approve mode: `scoot -y "run zig build test and fix failures"`
- **Native OpenAI Chat Completions + Tool Calling + SSE Streaming** (`/v1/chat/completions`), supporting multi-tool turns and reasoning models.
- **Persistent MCP client**. Readonly runs never start MCP processes or make MCP requests. Other runs reuse stdio processes or HTTP sessions. For larger server sets, the model sees server names first and connects through `mcp_search` on demand.
- **Encrypted Secret Vault**: stores API keys and tokens in `~/.scoot/vault.enc` (`XChaCha20-Poly1305` AEAD; machine-local `0600` keyfile by default, or PBKDF2-HMAC-SHA256 when `SCOOT_VAULT_PASSPHRASE` is set). Create secrets via hidden TTY input (`scoot vault set <name>`), stdin pipe, or TUI masked editor (`/vault set <name>`), and reference them by name (`vault:<name>` / `value_vault`) in `config.toml`, MCP servers, and `http_request` headers/URLs/body.
- **Pragmatic Built-in Tools**: `bash`, `file_read` (1-based lines with `[final newline=yes]` or `[final newline=no]` when the window includes the last line), `file_write` (auto `mkdir -p`), `file_edit`, `grep` (recursive directory & file search), `glob`, `outline`, `http_request`, `skill` (`~/.agents/skills` & `.agents/skills` enabled by default), and `recall`.

## Quick Start

```sh
# Build (Zig 0.17+)
zig build -Doptimize=ReleaseSmall

# Pure-static Linux x86_64 binary (<1 MB)
zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl

# Generate default ~/.scoot/config.toml
./zig-out/bin/scoot setup

# Launch full-screen TUI
./zig-out/bin/scoot

# One-shot, pipe, and resume
./zig-out/bin/scoot "find all TODOs in src/"
git diff | ./zig-out/bin/scoot "review these changes"
./zig-out/bin/scoot -c "turn that into a commit message"
```

## Android ARM64 and scripted sessions

Use `make android-arm64` with Zig 0.17.0 and Android NDK 28.2.13676358 for a bionic PIE executable at `zig-out/android-arm64/bin/scoot`. The Linux musl size and static-linking targets are separate. See [Android builds and the one-shot CLI contract](docs/android.md).

`scoot -c` continues the latest session saved for the current physical directory, or starts a new one if none matches. Symlink aliases share a directory. Use `--resume <id>` across directories. Tools run in the current directory and the session keeps its original directory. For older transcripts without a directory, explicitly resume and save once to bind them to the current directory before using `-c`. Listing, continuing and viewing sessions share a 10 MiB limit per JSONL file, including rows larger than 1 MiB. Listing reports I/O errors so a failed read cannot silently select an older session.

Each turn holds `state/<id>.turn.lock` through the save, even for text-only replies. The lock file stays in place, separate from the `.pending` recovery journal. On `SessionBusy`, wait for the active turn to finish. On `SessionReloadRequired`, reload with `/resume <id>` in the TUI or restart with `--resume <id>`. In the TUI, `/clear` starts a new local session and preserves the previous transcript.

For one-shot prompts, exit status `3` with `SessionSaveFailed` on stderr means the generated answer was printed but the session could not be saved. Preserve the answer and check the previous transcript before continuing. In automation, resume an explicit ID and serialize writes to each session.

Run `scoot session fork <id>` offline to copy a completed conversation. Use the printed ID with `scoot --resume <new-id>`, or enter `/fork` in the TUI to branch and switch immediately. The new session keeps the full transcript and belongs to the current physical directory. The source stays unchanged. Output caches and session approvals stay behind. Resolve pending tool receipts first. Forking does not copy or roll back workspace files or undo external requests.

Each tool batch requires one receipt per call in dispatch order with matching IDs. Missing, duplicate, orphaned or mismatched receipts exclude the transcript from listings and `-c`. Explicit show, resume, recover and fork requests fail with `InvalidSessionLog` without rewriting the original or replaying tools. Later batches may reuse IDs.

## Long tasks and interrupted answers

Two optional limits under `[agent]` reset on each user request, even when continuing a session. Each defaults to `0` (disabled).

- `task_timeout_ms = 120000` gives all model turns, retry delays and tools a shared 120 seconds. Backend, shell, HTTP and MCP timeouts still apply when shorter. The clock starts at the agent loop, after startup discovery. Synchronous file operations and human approvals are checked when they return. Expiry raises `TaskTimeout`.
- `max_total_tokens = 20000` counts reported input and output across turns, including cached input, blank replies and continuations. Missing or incomplete usage raises `TaskUsageUnavailable`. A complete final reply may fit exactly. Overruns or further work at the limit raise `TaskTokenBudgetExceeded`. Scoot caps generation before sending a request, but input usage arrives after the response, so the provider may charge more than this limit.

Scoot continues text cut off by the model's output limit and retries blank replies. A reply gets at most two additional requests within `max_turns`. Continuations have no tools. A truncated tool batch fails before execution. On failure, check any effects of earlier completed batches before retrying.

For `context_length_exceeded`, `context_window_exceeded` or `model_context_window_exceeded` in a provider's error code or type, Scoot retries once if compaction shrinks the serialized request. Under a hard local budget or provider overflow, an older, unpinned first goal may appear as a preview of at most 1 KiB. The archive keeps the original. Current instructions, steering notes, pins and the latest tool batch take priority.

Temporary HTTP 429, 500, 502, 503 and 504 responses can trigger up to two retries with 200 and 400 ms backoff. Integer `Retry-After` seconds can extend the wait. Scoot returns the error if the value exceeds five seconds, is unsupported or cannot fit the remaining time. Compaction, delays and retries share one `backend.timeout_ms` deadline. Authentication failures, exhausted quota, generic HTTP 413 and interrupted streams do not trigger retries. Only the current model request is retried. Tools never replay.

Scoot accepts SSE keepalives with `data: null`, `choices: null` or `choices: [null]` and processes usage trailers. It rejects errors and ambiguous candidates. Tool fragments match by call ID or an unambiguous index. A refusal in JSON or any streaming delta blocks the entire batch, including structured refusals delivered after tool calls.

SSE accepts multiline `data:` events with up to 8 MiB of data per event. If the gateway explicitly rejects `stream_options` with HTTP 400 or 422 on the first turn before any output or tools, Scoot retries once without that parameter under the original deadline. Subsequent turns of this task keep that mode. With `max_total_tokens` enabled, the fallback uses non-streaming JSON and still stops if usage cannot be reconciled.

Use one candidate per request. Omit `n` from `extra_body` or set it to the integer `1`. The choice index may be absent or the integer `0`. A single choice can still call multiple tools. JSON replies require a valid `finish_reason`, including when a streaming request receives JSON. A non-null top-level `error`, extra choices or choice data after a finish reason prevent tool execution. SSE still accepts a final `[DONE]` alone and usage trailers with empty `choices`. Text already streamed before an error stays visible.

The `bash` timeout covers output collection and waiting for the shell to exit, even after both output streams close. On timeout or output overflow, Scoot kills the command's process group. Timeout results include a bounded preview of captured stdout and stderr with known secrets masked. When the CLI handles `SIGINT` or `SIGTERM`, it cleans up the group before exiting. An unconfirmed shutdown leaves a pending tool receipt for inspection. Processes that leave the group can survive, as can commands running when Scoot itself receives `SIGKILL`.

Long command previews show redacted head and tail excerpts, omitted amounts and the actual exit code when the command exits normally. The cache keeps up to 2 MiB of combined stdout and stderr with an explicit gap for missing bytes. Scoot terminates the group above 32 MiB of combined output. The time limit still applies.

Clipped tool output can include a `[recall output_id=…]` marker. The model can use `recall` with that ID plus a query or a 1-based line offset and limit, including after resume. Scoot masks known secrets and stores up to eight plaintext outputs of up to 2 MiB each under `state/sessions/<id>.outputs/`. Entries expire after seven days and are removed on the next cache write for that session. Set `cache_outputs = false` under `[tools]` to disable this cache. This leaves existing files and normal session history in place.

After tools run, Scoot attaches a budget note to the last tool result, even when a steering message follows it. It reuses up to 16 previous notes in the same run to keep request prefixes stable. It drops notes under context pressure or when rebuilding history. Automatic notes never change user text or enter the archive. Set `budget_feedback = false` in `[agent]` to hide this automatic note. The model can still call `context_status`, pin up to four message groups with `context_pin` (4,096 bytes total, sequence 0 clears pins), or summarize older turns with `context_compact` (up to 2,048 bytes). Compaction preserves the original archive for `recall`. A context limit too small for required messages raises `ContextBudgetExceeded`.

For transcript searches, `recall` shows an excerpt around each `query` match. The one-based `offset` is an original message number. The hit `limit` defaults to 8 and tops out at 20. If the page ends with `... offset=N`, resume at `N`. Use `seq` with an optional `query` to inspect one message and `context` for up to three neighbors on each side. Pages fit within 8,192 bytes, one third of any history budget and the space available for this tool result. With `output_id`, pagination still counts lines.

### Recover an interrupted tool run

If Scoot stops after starting a tool, run `scoot recover list`, then `scoot recover show <id>` to inspect one JSON line per call. Both work offline. Check the files or external service before retrying any operation. **`unknown` means the tool may have run without leaving a receipt.** `returned` means the tool returned a result. Check `code` for a shell exit code or HTTP status. `error` indicates a tool error and `denied` means execution was blocked.

After verification, choose one action for that session. A running process holds a lock that prevents both actions.

- `scoot --recover <id> -e "I verified the file was written once. Summarize what remains."` sends your note, a summary of up to 12 recent calls and any saved history to the model. Tools are disabled for this reply. This works even if the first turn was interrupted.
- `scoot recover ack <id>` discards the receipts offline. It leaves the saved conversation and any side effects in place.

Scoot syncs call metadata before dispatch and records results in `state/sessions/<id>.pending` (0600, up to 1 MiB). The journal excludes prompts, arguments and tool output. It remains active when auditing and output caching are disabled. If Scoot cannot record a call, it blocks that call. Normal resume for that ID is blocked until recovery or acknowledgment. Scoot clears the journal after atomically saving a completed `.jsonl` transcript.

### Optional tool profile

Use `--tool-profile minimal` or set `tool_profile = "minimal"` under `[agent]` for a shorter default system prompt and fewer built-in tools. This disables `outline` and `http_request`, plus `grep` and `glob` outside readonly mode. Existing permissions, skills and MCP settings still apply. Use `--readonly` to restrict writes and shell access. The default is `full`, which you can restore per run with `--tool-profile full`.

Use the [paired evaluation](eval/README.md) to compare pass rate, uncached input, time and repeated operations per success. Failed attempts count toward consumption.

Under `[skills]`, set `trusted_project_dirs = ["/absolute/physical/project"]` to restrict project skill discovery to exact physical directory matches. Use `[]` to disable project discovery or omit the setting to keep `include_project_skills` behavior. User skills and explicitly configured extra paths are unaffected.

Skill discovery runs for each task in the current working directory, including after resume or fork. The tool and its list share one snapshot. Old generated lists stay in their original archive and are omitted from model requests.

Set `disable-model-invocation: true` in `SKILL.md` front matter to hide a skill from automatic discovery and the model's `skill` tool. Use `/skills` or `scoot skills` to find manual skills and `/skill NAME [task]` in the TUI to enable one for a single request. This setting does not restrict file access or erase previous tool results.

### Project guidance

To send a project's `AGENTS.md` to the model, set `project_instructions_dirs = ["/absolute/physical/project"]` under `[skills]`. The list is empty by default and independent of skill discovery. Only the exact physical working directory qualifies. Review the file before opting in.

Scoot reads the file once per run. It skips links, non-regular files, empty or invalid UTF-8 text and files over 4,096 bytes. The text counts toward the context budget and goes to the model as user-level guidance. It grants no tool permissions. Scoot omits this input from the session archive and skips it during recovery.

### MCP connections and discovery

Under `[mcp]`, `eager_limit` defaults to 5. Above this server count, `mcp_search` lists names. Search with `{"server":"github","query":"issue"}` to connect just that server and reuse it on later calls. Set `eager_limit = 0` to defer all connections. The explicit `scoot mcp` diagnostic connects to every configured server.

Eager connections expose native schemas up to `inline_limit` allowed tools in total (default 8). Larger catalogs and deferred servers use `mcp_search`, `mcp_describe` and `mcp_call` with the same allowlists and approvals. A description can load one native definition for the next request. Additional or large schemas return bounded previews.

All `tools/list` pages for a server share one `tools.timeout_ms` deadline. Each server is limited to 16 pages, 1,024 tools before filtering, 2 MiB per response and 4 MiB in total. Scoot applies `allowed_tools` on every page. A repeated cursor or exceeded limit discards that server’s entire catalog while leaving other servers available.

### Optional progress events

Send `{"method":"run","params":{"goal":"inspect the project","events":true}}` to `scoot serve` for newline-delimited progress before the usual final response. With all optional flags omitted, each request still returns one line. Progress rows contain metadata only and omit prompts, model text, tool arguments and output.

- `retry` reports a `reason` and the scheduled `wait_ms`. The stream also includes `compacted` and `tool_result` events when applicable.
- On `usage` rows, `prompt`, `completion` and `cached` describe the current turn. Only use `cached` when `cached_known` is true. An explicit `prompt_tokens_details.cached_tokens` takes precedence, including zero. If absent, Scoot recognizes `prompt_cache_hit_tokens`. Missing, invalid or excessive counts are unknown.
- `terminal` reports `status` (`success` or `error`), `total`, `usage_complete` and task-wide `cached_known`. The cumulative `total` on either event counts observed tokens and is complete only when `usage_complete` is true. The usual reply or error follows on the next line.

Set `"session":true` in `params` for an early `{"event":"session","session_id":"…"}` row before the first model request. Runs using `session`, `events`, `steer`, `questions` or `progress` include `session_id` and `recovery_required` on failure once an ID exists. A true value means a pending journal exists. Inspect it with `scoot recover show <id>` before retrying. A null value means the check failed. An unfinished run is absent from `session.list`.

### Terminal input and cancellation

On terminals supporting bracketed paste, a multiline paste stays in the editor until Enter. CRLF, CR and LF become line breaks. The editor rejects invalid UTF-8 and pastes over 1 MiB. Ctrl-U clears the draft. Approvals require a fresh keypress. Without paste markers, a bare carriage return still acts as Enter.

During a task, Ctrl-C cancels model requests, backoff, HTTP and MCP waits, stops the active shell process group and prevents later calls. The TUI stays open. Cancellation cannot undo completed work or guarantee a remote operation stopped. `/clear` starts a new session and leaves pending records intact. Failed shell commands show their status and up to three redacted tail lines with truncation indicated.

### Add instructions during a run

Type `/steer` in the TUI to toggle a pause after each complete tool batch, before the next model turn. Type a note or press Enter to continue. Ctrl-C cancels the run and preserves pending receipts. The task deadline still applies. Approvals remain separate. Retries and text continuations do not prompt again. Notes are saved as user messages and must fit in 4,096 UTF-8 bytes.

For `scoot serve`, send `{"method":"run","params":{"goal":"inspect","steer":true}}`. On each `{"event":"steer","turn":1}` row, send one newline-terminated response. Use `{"method":"steer","params":{"text":"also check tests"}}`, `{"method":"continue"}` or `{"method":"cancel"}`. This works with or without progress events. Zig hosts can pass a `Steering` callback to `runWithSteering`.

### Optional questions and progress

Use `/questions` in the TUI or send `{"method":"run","params":{"goal":"plan a migration","questions":true}}` to `serve`. Only opted-in hosts expose `request_user_input`. The model must ask one question at a time in a separate batch. This replaces the steering pause for that batch.

- On `{"event":"question","id":"q-…","question":"Which region?"}`, reply with `{"method":"answer","params":{"id":"q-…","text":"west"}}` or `{"method":"skip","params":{"id":"q-…"}}` using the exact ID. Terminate each message with a newline.
- In the TUI, Esc or empty Enter skips. Ctrl-C or the host command `{"method":"cancel"}` cancels. EOF, mismatched IDs and timeouts stop the run. Answers never approve a tool. Keep questions and answers within 4,096 UTF-8 bytes each. They enter the conversation, so avoid secrets.
- `/progress` or `"progress":true` enables up to three local notices per run. At a tool batch boundary after five silent batches or 60 seconds, Scoot reports `turn`, `elapsed_ms` and `tool_results` without another model call. Visible model text, a question or an interactive steering pause resets the silence counter.
- Zig hosts can use `runDetailedWithOptions` with `RunInfo`, `Questions` and `ProgressSink`. The result allocator owns the ID, including on errors. On success `RunInfo.session_id` aliases the returned ID.

### Review a task in a Git worktree

From a source checkout, choose a new directory outside the worktree. The Python helper runs the command once and records the net file changes.

```sh
python3 scripts/scoot_review.py record /tmp/scoot-review-01 -- scoot -e 'Update the changelog'
python3 scripts/scoot_review.py diff /tmp/scoot-review-01 > /tmp/task.diff
python3 scripts/scoot_review.py replay /tmp/scoot-review-01
```

Replay lists existing edits, changed paths and exit status. To include selected progress metadata, use `record --serve-events DIR -- scoot serve` and request `events`. The helper never re-executes tools or undoes changes.

The diff compares raw files before and after the run. It includes concurrent edits and non-ignored untracked files, skips submodules and only flags binary changes. Snapshot limits default to 10 MiB per file and 100 MiB across both snapshots. The helper checks for 64 MiB of free space after planned writes. Override these with `--max-file-bytes`, `--max-total-bytes` and `--min-free-bytes` before the directory argument. If either side is omitted, both sides are excluded from the diff. Check `omitted` events and `finish.complete` in the replay. The task's exit code is preserved even when coverage is partial. Keep the private directory and exports secure since diffs may contain sensitive text.

## Multi-Model Profiles

Define multiple backends/models in `~/.scoot/config.toml` and switch live with `/model` (TUI/REPL) or `-m <name>` (CLI):

```toml
[backend]
default = "local"
base_url = "http://127.0.0.1:8900/v1"
model = "Qwen4-35B-A3B-4bit"

[[models]]
name = "local"
base_url = "http://127.0.0.1:8900/v1"
model = "Qwen4-35B-A3B-4bit"
context_window = 65536
max_output_tokens = 8192
temperature = 0.6
top_p = 0.95
top_k = 20
min_p = 0.05

[[models]]
name = "deepseek"
base_url = "https://api.deepseek.com/v1"
model = "deepseek-chat"
api_key = "vault:deepseek"
context_window = 131072
max_output_tokens = 8192
temperature = 1.0
```

Supported per-model parameters: `context_window` (alias `context_length`), `max_output_tokens` (alias `max_tokens`), `max_completion_tokens`, `temperature`, `top_p`, `top_k`, `min_p`, `presence_penalty`, `frequency_penalty`, `repetition_penalty`, `seed`, `reasoning_effort`, `enable_thinking`, `stop`, and arbitrary `extra_body`. Setting `context_window` enables token-aware auto-compaction and displays live `ctx:XX%` utilization in the TUI header and `/usage`.

```sh
scoot models                                     # list configured profiles & params
scoot -m deepseek --temperature 0.2 "explain"    # override profile & params on CLI
scoot --context-window 65536 --max-output-tokens 2048 --no-thinking "summarize"
# Inside TUI: /model [name|#], /param [key val | reset]
```

## Vault Usage

```sh
# Create secrets (hidden TTY input or pipe)
scoot vault set openai_key
printf '%s' "$GITHUB_TOKEN" | scoot vault set github_token

# Manage secrets
scoot vault list
scoot vault get openai_key
scoot vault rm github_token
```

Reference secrets by name in `~/.scoot/config.toml` (see [config.example.toml](config.example.toml)):

```toml
[backend]
api_key = "vault:openai_key"       # or api_key_vault = "openai_key"

[[mcp.servers]]
name = "github"
transport = "stdio"
command = "npx"
args = ["-y", "@modelcontextprotocol/server-github"]
env = [{ name = "GITHUB_PERSONAL_ACCESS_TOKEN", value_vault = "github_token" }]
```

## Testing & Automated Evaluation

```sh
# Zig unit tests
zig build test

# Offline agent, MCP and recovery regression tests
zig build -Doptimize=ReleaseSmall
python3 eval/agent_smoke.py
python3 eval/recovery_smoke.py
python3 eval/p3_smoke.py
python3 eval/p4_smoke.py
python3 eval/p9_gateway_smoke.py
python3 eval/p9_context_smoke.py
python3 eval/p9_tui_smoke.py
python3 eval/p11_interaction_smoke.py

# Full hermetic E2E evaluation (size gate + live LLM + MCP + Vault + PTY TUI)
make eval
```

See [eval/README.md](eval/README.md) for eval options and [AGENT.md](AGENT.md) for codebase architecture.

## License

MIT. See [LICENSE](LICENSE).
