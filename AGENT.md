# Scoot Engineering Guide

Concise map and guardrails for contributors and coding agents working on Scoot.

## Core Principles

1. **Pragmatic local-first UX**: Scoot must be immediately pleasant to run in any terminal, SSH box, NAS, or container. Do not add speculative security bureaucracy that blocks ordinary workflows.
2. **Hard binary budget**: Stripped `ReleaseSmall` pure-static Linux binaries (`x86_64-linux-musl`, `aarch64-linux-musl` and `thumb-linux-musleabihf` with `-Dcpu=cortex_a7`) **must stay <= 1 MB (1,000,000 bytes)** with zero external runtime dependencies.
3. **Zig 0.17+ stdlib only**: Prefer Zig standard library primitives (`std.http.Client`, `std.crypto`, `std.posix`, `std.Io`) over heavy external dependencies.
4. **Native OpenAI Chat Completions + Tool Calling**: Speak `/v1/chat/completions` with native `tools`/`tool_calls` and SSE streaming (`reasoning_content` + `content`).
5. **Secrets stay out of plaintext config and logs**: Store credentials in the encrypted Vault (`src/vault.zig`) and reference by name (`vault:<name>` / `value_vault`); redact resolved values before writing audit logs or tool observations.

## Code Map

- `build.zig` / `build.zig.zon` — Zig 0.17 build graph (`scoot` exe, `scoot` public lib, `test` step; auto-strip in `ReleaseSmall`, static linkage for `*-linux-musl`).
- `src/main.zig` — CLI arg parser, one-shot/piped execution, TUI/REPL launcher, `vault`, `mcp`, `skills`, `sessions`, `recover`, `schedule`, `daemon`, `serve`.
- `src/tui.zig` — Pure-Zig raw-mode full-screen TUI (`termios` + ANSI, CJK wrapping, streaming viewport, inline `[y]/[a]/[n]` confirmation, masked `/vault set` editor).
- `src/agent.zig` — Native tool-calling agent loop, built-in + discovered MCP tool dispatch, confirmation hook, context compaction, and `vault:<name>` HTTP interpolation.
- `src/llm.zig` — OpenAI-compatible `/v1/chat/completions` client with SSE streaming (`delta.reasoning_content`, `delta.content`, chunked `delta.tool_calls`) and non-streaming fallback. Retry only the current request within its original deadline. Ignore empty SSE keepalives and reject the whole batch on structured refusal. Match tool fragments by ID or an unambiguous index and reject ambiguous batches before dispatch.
- `src/vault.zig` — Local `XChaCha20-Poly1305` AEAD encrypted secret vault (machine-local `0600` keyfile or PBKDF2-HMAC-SHA256 passphrase via `SCOOT_VAULT_PASSPHRASE`).
- `src/config.zig` / `src/toml.zig` / `src/paths.zig` / `src/secret.zig` — Config loading, env overrides, `~/.scoot` paths, and token resolution.
- `src/policy.zig` — Execution guardrails (`confirm`, `guarded`, `readonly`, `unrestricted`/`yolo`).
- `src/recovery.zig` — Locked per-session `.pending` journals, tool receipts, offline inspection and tool-free recovery summaries. Keep prompts, arguments and output out of the journal.
- `src/api.zig` — Opt-in per-run callbacks for steering, questions and progress. Associate errors with a session before any tool dispatch. Only a matching answer can satisfy a question. Tool approvals use their own input path.
- `src/session.zig` — JSONL session persistence and resume. Scope `-c` to the physical cwd. Preserve the original directory on explicit resume and bind legacy transcripts on save. Keep the stable `.turn.lock` separate from `.pending`. Fail fast on contention, require a reload for stale history and give `/clear` a fresh ID.
- `src/compressor.zig` / `src/output_log.zig` / `src/audit.zig` / `src/obs.zig` — Tool-pair-safe compaction, clipped output recall, audit logging, and token truncation.
- `src/skill.zig` — `SKILL.md` discovery and progressive loading (`~/.agents/skills`, `.agents/skills`, `~/.scoot/skills`). Apply `trusted_project_dirs` under `[skills]` only to automatic project discovery, with exact physical directory matches.
- `src/tools/bash.zig` — Use a dedicated process group and one deadline for both pipes and child exit. On timeout, kill the group, reap the shell and pass bounded output through the usual redaction path. Detached processes and `SIGKILL` of Scoot can bypass cleanup.
- `src/tools/` — Built-in tools: `bash.zig`, `file.zig` (`read`, auto-`mkdir` `write`, `edit`), `search.zig` (recursive directory `grep` + `glob`), `http.zig`, `outline.zig`, `mcp.zig` (persistent stdio/HTTP `McpManager` with bounded pagination and deferred discovery), `proc.zig`.
- `src/schedule.zig` / `src/daemon.zig` — Periodic/cron scheduling and foreground daemon state.
- `src/root.zig` / `src/api.zig` — Narrow stable Zig embedding facade.
- `eval/run.py` / `eval/mcp_fixture.py` — Hermetic end-to-end automated evaluation harness.

## Common Commands

```sh
zig build test                                                # Unit tests
zig build -Doptimize=ReleaseSmall                             # Native stripped build (<1 MB)
zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl  # Pure-static Linux x86_64 (<1 MB)
python3 eval/agent_smoke.py                                   # Offline agent and MCP regressions
python3 eval/recovery_smoke.py                                # Interrupted tools and session recovery
python3 eval/p3_smoke.py                                      # SSE, shell deadlines and session isolation
python3 eval/p4_smoke.py                                      # MCP discovery, retries and large output
python3 eval/p5_smoke.py                                      # Task time and token limits
python3 eval/fork_smoke.py                                    # CLI and TUI session forks
python3 eval/profile_ab_test.py                               # Paired evaluation and usage accounting
python3 eval/p6_protocol_smoke.py                             # Completion checks and choice isolation
python3 eval/p6_history_smoke.py                              # Long sessions and transcript recall
python3 eval/p7_session_smoke.py                              # Validate tool batches on resume and fork
python3 eval/p7_gateway_smoke.py                              # SSE, request fallback, usage and file feedback
python3 eval/p8_project_smoke.py                              # trusted, bounded AGENTS.md snapshot
python3 eval/p8_steer_smoke.py                                # serve steering and cancellation
python3 eval/p8_tui_smoke.py                                  # interactive steering and approvals
python3 eval/p8_review_test.py                                # read-only Git review and metadata replay
python3 eval/p9_gateway_smoke.py                              # Refusals, empty SSE events and overflow codes
python3 eval/p9_context_smoke.py                              # Skill snapshots and hard context limits
python3 eval/p9_tui_smoke.py                                  # Interrupts, paste, tool shutdown and failure tails
python3 eval/p11_interaction_smoke.py                         # Run IDs, questions, progress and stable budget notes
make eval                                                     # Full 11-case E2E + size gate
python3 eval/run.py --skip-static                             # Fast live E2E loop
```
