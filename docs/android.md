# Android ARM64 and scripted sessions

## Build on macOS or Linux x86-64

Install Zig 0.17.0, Android NDK 28.2.13676358, Bash, Make and `patch`. The build finds the NDK under `$ANDROID_HOME/ndk` or the usual Android Studio SDK directory. To select another installation path, set `ANDROID_NDK_HOME` to the NDK root.

```sh
make android-arm64
file zig-out/android-arm64/bin/scoot
```

The binary targets `aarch64-linux-android.28`. It is a position-independent executable for Android's `/system/bin/linker64` with a runtime dependency on bionic libc. Linux ARM64 musl builds remain separate. Copy the Android file to a private executable directory in Termux. Test it under a distinct name before replacing an existing CLI. API 28 is the compilation target, not a claim that every device, Termux distribution or tool is supported.

Zig 0.17.0 uses the generic Linux libc layout of `sigaction` and `sigset_t` on this target. Bionic on ARM64 places the flags before the handler and uses an 8-byte signal mask. With the generic layout, waking a blocked worker during timeout cancellation can terminate the CLI with SIGIO (status 157). The build patches a temporary copy of the Zig library, checks the C and Zig layouts, and verifies the ELF architecture, PIE flag and interpreter. It leaves the system Zig installation unchanged. Recheck the ABI when upgrading Zig and drop the patch when upstream supplies the correct layout. Keep the request timeout enabled.

## One-shot CLI contract

Use a trusted, separately configured directory for each conversation. Supply an explicit working directory, avoid inheriting unrelated model overrides and never mix stdout and stderr. For a clean final answer, disable streaming.

```sh
printf '%s\n' 'Remember marker alpine-73.' | scoot --scoot-home "$THREAD_HOME" --readonly --no-stream
scoot --scoot-home "$THREAD_HOME" sessions
printf '%s\n' 'Which marker?' | scoot --scoot-home "$THREAD_HOME" --readonly --no-stream --resume "$ID"
```

- Send one nonblank prompt, up to 512 KiB over stdin, then close the pipe. Use a single writer. For a new thread start with an empty `state/sessions` directory, then bind its single new JSONL file. For later requests pass the exact ID, never the most recent session.
- `--readonly` limits tool actions. Scoot still writes its own state, and allowed reads can send project text to the model. Disable skills, MCP and file audit logging where unnecessary. In TOML use `[skills]` with `enabled = false`, omit MCP server definitions and set `to_file = false` under `[audit]`.
- For a completed one-shot prompt, exit status `0` indicates that Scoot saved the transcript. Check the bound file, the previous history and the appended user message and final assistant reply before reporting a successful resume.
- Exit status `3` and `SessionSaveFailed` on stderr mean generation completed but persistence failed. Stdout still contains the answer. Preserve it separately. An existing read-only file is respected. Other failures, including a missing or invalid `--resume` target, also return nonzero. An interrupted process can leave the final outcome unknown. Never infer non-execution from a failed exit or replay automatically.
- Completed histories are UTF-8 JSONL files under `state/sessions/<id>.jsonl`. Scoot writes a private temporary file in the same directory, flushes and syncs it, then atomically replaces the destination. A transcript larger than 10 MiB is rejected before replacement. Empty files, malformed JSON, missing final line terminators and unfinished turns are rejected on resume. Removing an entire completed turn can leave valid JSONL, so clients should check a previously recorded digest. Atomic replacement alone does not coordinate concurrent writers or guarantee directory metadata persistence after power loss.

## Verify

Run `zig build test`, `zig build -Doptimize=ReleaseSmall` and `python3 eval/session_smoke.py` on the host. The smoke test starts a local model fixture and uses temporary homes. On Android, additionally test a real HTTPS endpoint, two interleaved conversation IDs across restarts, a read-only transcript and a deliberately slow fixture that exceeds the configured timeout. Cross-compilation alone cannot verify these paths.
