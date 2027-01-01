# Scoot Automated Eval

Hermetic end-to-end evaluation suite for Scoot. Every run creates isolated temporary sandboxes under `/tmp/scoot-eval-*` and cleans up after itself — it never touches `~/.scoot` or your working tree.

## Usage

```sh
# Offline regressions using a temporary home and a scripted loopback backend
zig build -Doptimize=ReleaseSmall
python3 eval/session_smoke.py
python3 eval/agent_smoke.py
python3 eval/recovery_smoke.py
python3 eval/p3_smoke.py
python3 eval/p4_smoke.py
python3 eval/p5_smoke.py
python3 eval/fork_smoke.py
python3 eval/profile_ab_test.py
python3 eval/p6_protocol_smoke.py
python3 eval/p6_history_smoke.py
python3 eval/p7_session_smoke.py
python3 eval/p7_gateway_smoke.py
python3 eval/p8_project_smoke.py
python3 eval/p8_steer_smoke.py
python3 eval/p8_tui_smoke.py
python3 eval/p8_review_test.py
python3 eval/p9_gateway_smoke.py
python3 eval/p9_context_smoke.py
python3 eval/p9_tui_smoke.py
python3 eval/p11_interaction_smoke.py

# Full suite (including <=1 MB pure-static Linux x86_64/aarch64 checks)
make eval
# or
python3 eval/run.py

# Fast loop (skip cross-compiling Linux static binaries)
python3 eval/run.py --skip-static

# Run specific case(s)
python3 eval/run.py --case mcp_persistent --case tui_pty_smoke

# Override backend/model
SCOOT_BASE_URL=http://127.0.0.1:8900/v1 SCOOT_MODEL=Qwen4-35B-A3B-4bit python3 eval/run.py

# Machine-readable JSON output
python3 eval/run.py --json
```

The offline agent suite exercises JSON and SSE recovery, rejected partial tool batches, output recall, redaction, cache opt-out, budget feedback, compaction and pin replay. It checks the full and minimal tool profiles and runs a local stdio MCP fixture through discovery, repeat calls and readonly enforcement. Pass a binary path as the first argument to test a separate build. Run `zig build test` for the MCP approval hook and denial checks.

The offline recovery suite kills a CLI process after a shell write, checks the missing receipt and verifies that recovery never repeats the write. It also covers active locks, turn limits, denied calls, failed transcript saves and offline acknowledgment. Run `python3 eval/recovery_smoke.py /path/to/scoot` to check a separate build.

The offline P3 suite checks SSE null keepalives, reused tool indexes and rejection of ambiguous batches. It tests shell group cleanup on timeout and termination, masking of partial output and deadlines after both pipes close. It also covers concurrent turns, stale TUI sessions, `/clear`, physical directory matching, project skill trust and explicit resume of legacy transcripts. Pass a binary path to `python3 eval/p3_smoke.py` to test a separate build.

The offline P4 suite exercises bounded stdio and HTTP MCP discovery, lazy reuse and zero connections in readonly mode. It checks request deadlines, context retry with preserved tool receipts, and redacted output recall with and without capture gaps. Include an optional binary path to test a separate build.

The P5 suites check task deadlines and cumulative token limits, CLI and TUI session forks, and profile accounting against a scripted local model. For a separate build, pass the binary path to `p5_smoke.py` and `fork_smoke.py`, or use `profile_ab_test.py --bin /path/to/scoot`.

The P6 suites use a loopback gateway. `p6_protocol_smoke.py` checks JSON and SSE completion, error handling and single-choice execution. `p6_history_smoke.py` checks long session rows, UTF-8 titles and paged recall after compaction. Each accepts an optional binary path as its first argument.

The P7 suites run offline against a separate binary or the default build. `p7_session_smoke.py` checks receipt validation, fork and recovery without replay. `p7_gateway_smoke.py` checks multiline SSE and size limits, bounded compatibility retries, usage and terminal events, and the final newline marker.

The gateway, context and terminal suites cover refusals, empty choices, hard history limits, skill refresh, raw Ctrl-C during shell, HTTP, MCP and model waits, bracketed paste and redacted failures. The interaction suite checks recovery IDs, question correlation, progress limits and message prefix stability. The Git review tests exercise sparse files, copy races, disk budgets and partial coverage.

The P8 suites exercise exact-directory project guidance, JSONL and terminal steering, compaction, interrupted tasks and approval boundaries. Pass the binary as the first argument to each smoke test. `p8_review_test.py` uses Git and Python temporary repositories to check pre-existing edits, change export and metadata filtering.

## Compare tool profiles on a local model

```sh
python3 eval/profile_ab.py --model Qwen4-35B-A3B-4bit \
  --base-url http://127.0.0.1:8900/v1 --trials 2 --timeout 150 > /tmp/scoot-ab.json
```

Repeat `--model` for another model on the same server. Each trial pairs `full` and `minimal` on a lookup, an exact edit and a two-file join. The order alternates by case and trial. Each attempt starts a fresh `scoot serve` with an isolated home and working directory, skills disabled, no MCP, temperature zero and an eight-turn limit. The timeout bounds each attempt in seconds. The grader checks the answer or the exact files on disk independently of the model’s claim.

Use the optional matrix to vary the system prompt independently of the tools. For example, run all six tasks in each of the eight conditions with this command.

```sh
python3 eval/profile_ab.py --model Qwen4-35B-A3B-4bit --matrix --feedback both > /tmp/scoot-matrix.json
```

Add `--baseline-bin /path/to/previous/scoot` to pair every condition with a reference executable. The runner alternates which binary runs first and reports separate `build` groups. Use identical system prompts for both builds when swapping prompts. Compare `pass_rate`, `uncached_per_success`, `seconds_per_success` and `repeats_per_success`. Cache counts depend on backend reporting and warm-up. A small run cannot establish a speedup.

`--matrix` crosses both captured system prompts with both native tool profiles. The proxy swaps only the system prompt for the crossed pairs. `--feedback visible` keeps the final newline marker (default), `hidden` removes it from file read headers, and `both` runs each condition twice with identical inputs. File contents and writes stay byte-exact. The extra tasks cover copying a new file (`copy`), following a route across directories (`cross`) and following ten linked files (`long`, up to 16 turns). Their inputs vary by trial. Use repeated `--case` options to select tasks, including the original `lookup`, `edit` and `join`.

The runner accepts only a loopback HTTP Chat Completions endpoint. A local proxy leaves tool definitions intact and rejects an entire proposed batch before dispatch if it contains shell, HTTP, paths outside the fixtures or other unsupported operations. Only native file and search tools are allowed. These short tasks measure file work. Model warm-up and shared backend caches can affect results, so compare multiple trials before changing defaults.

JSON contains per-attempt `tasks` and a `summary` grouped by model, tool profile, prompt profile and feedback mode. Accounting uses `serve` usage events and tool receipts. `uncached_per_success` divides all prompt tokens minus cached tokens **including failed attempts** by the number of passes. Seconds and repeats per success use the same denominator. Repeats count subsequent calls with the same tool and normalized JSON arguments within an attempt. The report omits arguments, answers and price estimates.

Missing usage makes the affected totals `null`. Each task retains its last reported cumulative `observed_total` when available. A missing `prompt_tokens_details.cached_tokens` falls back to `prompt_cache_hit_tokens`. Unknown or invalid counts leave cached and uncached metrics null. An explicit nested zero is known. Zero passes give `null` per-success metrics.

## Cases

1. `build_and_size` — `ReleaseSmall` native <= 1 MiB and pure-static `x86_64-linux-musl` and `aarch64-linux-musl` each <= 1,000,000 bytes.
2. `backend_health` — `/v1/models` reachable and serves the configured model.
3. `unix_pipe` — stdin piping without `-e`.
4. `session_resume` — multi-turn recall via `-c`.
5. `file_write_edit_read` — auto `mkdir -p` write + exact `file_edit` verified on disk.
6. `recursive_grep_and_secret_read` — directory recursive `grep` + reading `src/auth/secret.zig` in `guarded` mode.
7. `bash_and_env_preservation` — preserves user CLI tokens (`MY_CLI_TOKEN`) while scrubbing `OPENAI_API_KEY`.
8. `readonly_policy` — `--readonly` blocks file writes.
9. `mcp_persistent` — `scoot mcp` live discovery + 2 LLM calls reusing 1 persistent stdio process (`eval/mcp_fixture.py`).
10. `vault_lifecycle_and_refs` — pipe & hidden-echo TTY secret creation, AEAD ciphertext verification, MCP `value_vault` env injection, `http_request` `vault:<name>` header resolution, and audit redaction.
11. `tui_pty_smoke` — real PTY launch, header (`MCP:3`), `/help`, live streaming answer, and clean `/exit`.

Reports are written to `eval/last-report.md` and `eval/last-report.json` (gitignored).
