# Scoot

[English](../README.md) | [中文](README.zh.md)

**用纯 Zig 编写的轻量级本地 AI Agent CLI & TUI——单文件纯静态、小于 1 MB、零外部运行时依赖。**

无需 Node、无需 Python，拷贝单个二进制文件到本机、VPS、NAS 或容器中即可直接对接任意 OpenAI 兼容后端（omlx、Ollama、vLLM、OpenAI、DeepSeek、OpenRouter）。

## 核心特性

- **Linux 静态单文件**。CI 检查 `x86_64-linux-musl` 和 `aarch64-linux-musl` 的精简版 `ReleaseSmall` 产物，每个上限 1,000,000 字节。这两种构建与 macOS 精简版默认省略栈展开表。调试时可加 `-Dstrip=false` 保留。这两种 Linux 构建还会启用完整链接时优化（LTO）。
- **内置纯 Zig 全屏 TUI**（`scoot` / `scoot tui`）：基于 POSIX `termios` 与 ANSI 转义零依赖实现，支持 SSE 实时流式输出（含 `reasoning_content` 思考流）、顶栏实时 token/吞吐速度显示、CJK 宽字符换行与滚动、内联单键工具确认（`[y]/[a]/[n]`）及 `/help`、`/clear`、`/model`、`/mode`、`/mcp`、`/vault`、`/usage`、`/skills`、`/sessions`、`/resume`、`/fork`、`/exit`。
- **顺手的 Unix CLI**：
  - 直接提问：`scoot "总结当前目录结构"`（免打 `-e`）
  - 管道输入：`git diff | scoot "写一条简洁的 commit message"`
  - 会话续聊：`scoot -c "改成英文"` 或 `scoot --resume <id>`
  - 自动放行：`scoot -y "运行 zig build test 并修复报错"`
- **现代化 LLM 接入**：原生 OpenAI Chat Completions（`/v1/chat/completions`）+ 原生 `tools` / `tool_calls` + SSE 流式传输，单轮支持多工具调用。
- **持久化 MCP 客户端**。只读任务不启动 MCP 进程，也不向 MCP 服务发请求。普通任务会复用 stdio 进程或 HTTP 会话。服务较多时，模型先看到服务名，再通过 `mcp_search` 按需连接。
- **本地加密保险库（Vault）**：使用 `XChaCha20-Poly1305` AEAD 加密存储机密于 `~/.scoot/vault.enc`（默认自动生成本机 `0600` 密钥文件，设置 `SCOOT_VAULT_PASSPHRASE` 时自动切换 PBKDF2-HMAC-SHA256 口令派生）。支持 CLI 隐藏回显输入（`scoot vault set <name>`）、管道写入以及 TUI 掩码输入（`/vault set <name>`），在 `config.toml`、MCP 环境变量/请求头及 `http_request` 工具中均可通过 `vault:<name>` 或 `value_vault` 按名引用，并自动脱敏审计日志。
- **实用内置工具集**：`bash`（保留业务 CLI 环境变量，仅剥离 Scoot 自身 `api_key_env`）、`file_read`（行号从 1 开始，读到末行时用 `[final newline=yes]` 或 `[final newline=no]` 标记是否以换行结束）、`file_write`（自动创建父目录）、`file_edit`、`grep`（支持目录递归与单文件）、`glob`、`outline`、`http_request`、`skill`（默认自动加载 `~/.agents/skills` 与 `.agents/skills`）、`recall`。

## 快速开始

```sh
# 编译（需要 Zig 0.17+）
zig build -Doptimize=ReleaseSmall

# 编译 Linux x86_64 纯静态单文件（<1 MB）
zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl

# 生成默认配置 ~/.scoot/config.toml
./zig-out/bin/scoot setup

# 启动全屏 TUI
./zig-out/bin/scoot

# 单次提问、管道输入与续聊
./zig-out/bin/scoot "查找 src/ 下的所有 TODO"
git diff | ./zig-out/bin/scoot "审查这些改动"
./zig-out/bin/scoot -c "总结成三条要点"
```

## Android ARM64 和脚本续聊

使用 Zig 0.17.0、Android NDK 28.2.13676358 执行 `make android-arm64`，产物为 `zig-out/android-arm64/bin/scoot`，通过系统的 `/system/bin/linker64` 动态链接 bionic。Linux musl 的静态产物和体积预算单独验证。详见 [Android 构建及单轮 CLI 约定](android.md)。

`scoot -c` 只续聊当前物理目录最近保存的会话，找不到时新建。指向同一目录的符号链接共享会话范围。跨目录请用 `--resume <id>`，工具在当前目录执行，会话仍归属原目录。缺少目录信息的旧记录需先显式续聊并保存，绑定当前目录后才能用 `-c` 选中。列表、续聊和查看会话共用 10 MiB 的 JSONL 文件上限，单行可以超过 1 MiB。读取列表遇到 I/O 错误时会报错，避免误续旧会话。

每轮对话（含纯文本回复）持有 `state/<id>.turn.lock` 直到保存完毕。锁文件会保留，与恢复日志 `.pending` 分开。遇到 `SessionBusy` 请等当前轮结束。遇到 `SessionReloadRequired` 请在 TUI 用 `/resume <id>` 重新加载，或用 `--resume <id>` 重新启动。TUI 的 `/clear` 会在当前目录新建会话，保留原记录。

单轮执行返回 `3` 且标准错误含 `SessionSaveFailed` 时，回复已输出，但本轮上下文没有保存。请保留回复，核对上次保存的记录，避免自动重发。脚本应按明确的会话 ID 恢复，并确保每个会话同时只有一个写入者。

用 `scoot session fork <id>` 离线分叉已完成的会话。命令输出新 ID，可用 `scoot --resume <新 ID>` 继续。在 TUI 输入 `/fork` 会立即切换到新会话。副本保留完整对话，绑定当前物理目录。原会话不变。输出缓存和临时审批不会复制。请先处理待恢复的工具操作。分叉不会复制、修改或回滚工作目录里的文件，也不会撤销外部请求。

每批工具调用都必须有顺序和 ID 对应的回执。缺失、重复、孤立或错配的回执会让会话从列表及 `-c` 候选中排除。显式查看、续聊、恢复或分叉会返回 `InvalidSessionLog`，原始文件保持不变，工具不会重放。不同批次可以复用 ID。

## 长任务与回复恢复

可在 `[agent]` 中为每次用户请求设置两项独立限制。两者默认均为 `0`，表示关闭。继续同一会话时，新请求重新计数。

- `task_timeout_ms = 120000` 让所有模型轮次、重试等待和工具共用 120 秒。后端、Shell、HTTP 和 MCP 的超时取各自上限与剩余时间的较小值。计时从进入代理循环开始，启动时的预连接不计入。同步文件操作和人工审批返回后才检查是否超时。超时返回 `TaskTimeout`。
- `max_total_tokens = 20000` 按后端每轮返回的用量累计输入和输出，含缓存输入、空回复和截断续写。缺少可核算的用量时返回 `TaskUsageUnavailable`。刚好用完可接受完整的最终回复。超额或耗尽后仍需调用工具或模型时返回 `TaskTokenBudgetExceeded`。请求发出前会限制生成长度，但当轮输入用量只能在响应后核对，实际计费可能超过上限。

模型因输出上限截断正文时，Scoot 会自动续写。空回复会触发重试。每条回复最多追加两次请求，均计入 `max_turns`。续写期间禁用工具。包含工具调用的截断批次会在执行前报错。如果前面已有完成的批次，手动重试前请先核对它们的执行结果。

模型明确返回 `context_length_exceeded` 时，Scoot 会压缩当前上下文。只有请求体确实变小才重发一次，完整历史仍可回查。当前用户消息、固定内容和最近一批工具回执优先保留。较早的超长首条提问在必要时缩为 1 KiB 以内的预览。

暂时性 HTTP 429、500、502、503、504 最多重试两次，分别等待 200 和 400 毫秒。整数秒 `Retry-After` 会延长等待，超过 5 秒、格式不支持或剩余时间不足时直接返回错误。压缩、等待和重发共享本次请求的 `backend.timeout_ms`。认证失败、额度不足、单纯的 HTTP 413 或流式响应中断不会触发重试。只重发当前模型请求，不重新运行工具。

Scoot 忽略 SSE 的 `data: null` 保活事件，优先按调用 ID 合并工具调用片段，只在归属唯一时按 `index` 匹配。如果片段归属有歧义，整批调用都会在执行前被拒绝。

SSE 支持多行 `data:`，每个事件的正文上限为 8 MiB。仅当网关在首轮明确以 HTTP 400 或 422 拒绝 `stream_options`，且尚无输出或工具执行时，Scoot 才会去掉该参数，在原时限内重试一次。本次任务后续请求沿用兼容模式。启用 `max_total_tokens` 时改用非流式 JSON，用量不足以核算总数时仍会停止。

每次请求只支持一个候选。请省略 `extra_body` 中的 `n` 或设为整数 `1`。候选的 `index` 可省略或为整数 `0`，同一候选仍可调用多个工具。JSON 回复即使来自流式请求，也必须有有效的 `finish_reason`。顶层 `error` 非空、多候选或结束后追加候选数据都会阻止工具执行。SSE 仍支持仅用 `[DONE]` 结束，以及 `choices` 为空数组的用量尾帧。出错前已显示的流式文本仍可见。

`bash` 的超时限制覆盖输出读取和等待 Shell 退出，即使两个输出流都已关闭也有效。超时或输出超限时，Scoot 会终止命令所在的独立进程组。超时结果会保留已收集的标准输出和标准错误预览，限制长度并遮盖已知密钥。CLI 处理 SIGINT 或 SIGTERM 时会先清理进程组，无法确认终止时保留待核验记录。主动脱离进程组的子进程可能继续运行。Scoot 自身被 `SIGKILL` 强制结束时也无法清理命令。

命令输出超过预览长度时，Scoot 显示脱敏首尾和省略量，正常退出的命令保留实际退出码。标准输出和标准错误合计最多缓存 2 MiB，超出时会在缓存里标明缺口。合计输出超过 32 MiB 时终止进程组，命令时限始终有效。

工具输出过长时，预览中可能会出现 `[recall output_id=…]`。模型可用 `recall` 携带该 ID 搜索关键词，或按起始行号（从 1 开始）和行数回查，恢复同一会话后仍可用。缓存会遮盖已知密钥，以明文保存在 `state/sessions/<id>.outputs/`，每个会话最多 8 条，每条上限 2 MiB。条目 7 天后失效，该会话下次写入缓存时清理。在 `[tools]` 下设置 `cache_outputs = false` 可关闭缓存，已有文件和常规会话记录会保留。

工具执行后，下一次模型请求会附带轮次、耗时和上下文占用估算。在 `[agent]` 下设置 `budget_feedback = false` 可关闭自动提示。模型仍可通过 `context_status` 查询状态，使用 `context_pin` 固定最多 4 组消息（合计 4,096 字节，序号 0 清空），或用 `context_compact` 提交至多 2,048 字节的摘要。压缩后仍可用 `recall` 查看原始会话记录。必须保留的消息超出预算时会返回 `ContextBudgetExceeded`。

搜索会话时，`recall` 按 `query` 在命中位置附近摘录原文。`offset` 从 1 开始，表示原始消息序号，`limit` 默认返回 8 条命中，最多 20 条。若末尾出现 `... offset=N`，下次从 `N` 继续。也可指定 `seq` 和可选的 `query`，用 `context` 查看前后各最多 3 条消息。摘录最多 8,192 字节，设置历史预算时还受预算的三分之一及当前工具可用空间限制。指定 `output_id` 时仍按行分页。

### 恢复中断的工具调用

如果工具启动后 Scoot 意外退出，先运行 `scoot recover list`，再用 `scoot recover show <id>` 查看每次调用的 JSON 记录。两条命令都可离线运行。**`unknown` 表示缺少回执，操作可能已经执行。** 重试前请先核对文件或外部服务的实际状态。`returned` 表示工具已返回，可查看 `code` 字段中的 Shell 退出码或 HTTP 状态码。`error` 表示工具报错，`denied` 表示调用被拦截。

核实后选择一种处理方式。会话运行时持有文件锁，需等锁释放后才能处理。

- `scoot --recover <id> -e "已确认文件只写入了一次，请总结剩余工作。"` 将你的说明、最近至多 12 次调用的摘要和已保存的会话历史交给模型。本轮禁用工具，首次对话中断时也能使用。
- `scoot recover ack <id>` 离线清除调用记录，保留已保存的会话和已产生的操作结果。

Scoot 在执行工具前将调用元数据同步写入 `state/sessions/<id>.pending`（权限 0600，上限 1 MiB），返回后再写回执。记录不含提示词、参数和工具输出。关闭审计或输出缓存后仍会记录。如果写入调用记录失败，本次工具调用不会执行。处理完中断记录前，无法正常续聊该会话。完整会话的 `.jsonl` 文件原子保存成功后，Scoot 会清除中断记录。

### 可选的精简工具配置

使用 `--tool-profile minimal` 或在 `[agent]` 中设置 `tool_profile = "minimal"`，可缩短默认系统提示并减少内置工具。精简模式禁用 `outline` 和 `http_request`，非只读模式下还会禁用 `grep` 和 `glob`。原有权限、技能和 MCP 配置继续生效。要限制写入和 Shell 访问，请使用 `--readonly`。默认配置为 `full`，可用 `--tool-profile full` 临时恢复。

可用 [同任务对照评测](../eval/README.md) 比较两种配置的通过率、每个成功任务的未缓存输入、耗时和重复操作次数。失败尝试也计入消耗。

在 `[skills]` 下设置 `trusted_project_dirs = ["/absolute/physical/project"]`，仅在物理路径完全匹配时自动发现项目技能。设为 `[]` 可关闭项目自动发现，省略时沿用 `include_project_skills` 的行为。用户级技能和显式配置的额外路径不受影响。

### 项目说明

在 `[skills]` 下设置 `project_instructions_dirs = ["/项目的绝对物理路径"]`，才会把该目录的 `AGENTS.md` 发给模型。默认列表为空，和项目技能的信任设置相互独立。当前工作目录的物理路径必须完全匹配，子目录不会继承。启用前请先检查文件内容。

每次运行只读取一次。链接、非常规文件、空文本、无效 UTF-8 或超过 4,096 字节的文件会被跳过。说明按用户级内容计入上下文预算，无法授予工具权限。Scoot 不会把这份输入写入会话存档，恢复中断操作时也不会加载。

### MCP 连接与发现

在 `[mcp]` 中，`eager_limit` 默认是 5。超过这个服务数时，`mcp_search` 先列出服务名，用 `{"server":"github","query":"issue"}` 查询指定服务才建立连接，后续调用复用连接。设为 0 可让所有服务按需连接。`scoot mcp` 是主动连接全部服务的诊断命令。

预先连接的服务合计不超过 `inline_limit`（默认 8）个可用工具时，直接提供原生定义。较大目录和延迟连接的服务通过 `mcp_search`、`mcp_describe`、`mcp_call` 发现和调用工具，仍执行白名单和审批策略。`mcp_describe` 每轮可为下一次请求加载一个原生定义，额外或过大的定义返回预览。

每个服务的 `tools/list` 分页共用一次 `tools.timeout_ms`，最多 16 页、过滤前 1,024 个工具、合计 4 MiB 响应，每页最多 2 MiB。每页都执行 `allowed_tools` 过滤。重复游标或超过限制会丢弃该服务的整个目录，不影响其他服务。

### 可选进度事件

本地客户端调用 `scoot serve` 时，发送 `{"method":"run","params":{"goal":"检查项目","events":true}}`，即可在最终响应之前逐行接收进度。同时省略 `events` 和 `steer` 时每次请求只返回一行。进度事件只含元数据，不带提示、模型文本、工具参数或输出。

- `retry` 给出重试原因 `reason` 和计划等待的毫秒数 `wait_ms`。另有 `compacted` 和 `tool_result` 事件。
- `usage` 中的 `prompt`、`completion`、`cached` 属于当前轮，`total` 为累计已知用量。仅当 `cached_known` 为真时才使用缓存数。优先采用 `prompt_tokens_details.cached_tokens`（包括零），缺少该字段时识别 `prompt_cache_hit_tokens`。缺失、无效或大于输入的缓存数均视为未知。
- `terminal` 在任务结束时报告 `status`（`success` 或 `error`）、`total`、`usage_complete` 和整个任务的 `cached_known`。只有 `usage_complete` 为真时，累计数才代表完整用量。最终回复或错误仍在下一行。

### 运行中补充指令

在 TUI 输入 `/steer` 切换此功能。开启后，每批工具全部执行完毕、即将开始下一轮模型请求时，输入补充指令或按回车继续。Ctrl-C 取消任务并保留待恢复的工具记录。等待时间计入任务时限。审批仍单独进行，重试和续写不会重复询问。补充内容作为用户消息保存，最多 4,096 个 UTF-8 字节。

使用 `scoot serve` 时发送 `{"method":"run","params":{"goal":"检查项目","steer":true}}`。每次收到形如 `{"event":"steer","turn":1}` 的事件后，回复一行以换行符结尾的 JSON。用 `{"method":"steer","params":{"text":"也检查测试"}}` 补充指令，或用 `{"method":"continue"}` 继续、`{"method":"cancel"}` 取消。该功能与进度事件独立。Zig 宿主可以向 `runWithSteering` 传入 `Steering` 回调。

### 查看 Git 工作区的任务改动

在源码目录中运行以下命令，指定仓库外尚不存在的目录。Python 脚本执行一次任务，记录运行前后的文件净变化。

```sh
python3 scripts/scoot_review.py record /tmp/scoot-review-01 -- scoot -e 'Update the changelog'
python3 scripts/scoot_review.py diff /tmp/scoot-review-01 > /tmp/task.diff
python3 scripts/scoot_review.py replay /tmp/scoot-review-01
```

回放会列出任务前已有的改动、本次变更路径和退出状态。需要进度元数据时，用 `record --serve-events DIR -- scoot serve` 启动并请求 `events`。回放不会执行工具，也不能撤销操作。

差异按文件原始内容比较，会包含同期其他写入和未被忽略的未跟踪文件。子模块跳过，二进制文件只标示变化。临时副本需要额外磁盘空间。差异可能包含敏感文本，请妥善保管记录和导出文件。

## 多模型配置与切换

在 `~/.scoot/config.toml` 中通过 `[[models]]` 配置多个模型/服务商，支持在 TUI/REPL 中用 `/model` 实时切换，或在 CLI 用 `-m <别名>` 指定：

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

每个模型均支持独立配置参数：`context_window`（上下文窗口，单位 tokens，别名 `context_length`）、`max_output_tokens`（最大输出 tokens，别名 `max_tokens`）、`max_completion_tokens`、`temperature`、`top_p`、`top_k`、`min_p`、`presence_penalty`、`frequency_penalty`、`repetition_penalty`、`seed`、`reasoning_effort`、`enable_thinking`、`stop` 以及自定义 `extra_body`。配置 `context_window` 后，TUI 顶栏和 `/usage` 会实时显示 `ctx:XX%` 占用，并在逼近上限前按真实 token 数自动触发历史压缩。

```sh
scoot models                                       # 查看已配置模型与参数摘要
scoot -m deepseek --temperature 0.2 "分析这段代码" # 命令行选用配置并覆盖参数
scoot --context-window 65536 --max-output-tokens 2048 --no-thinking "一句话总结"
# TUI 内：/model [别名|序号] 切换模型，/param [键 值|reset] 实时调参（如 /param ctx 65536）
```

## 保险库（Vault）用法

```sh
# 创建机密（终端隐藏回显输入，或通过管道写入）
scoot vault set openai_key
printf '%s' "$GITHUB_TOKEN" | scoot vault set github_token

# 管理机密
scoot vault list          # 仅列名称
scoot vault get openai_key
scoot vault rm github_token
```

在 `~/.scoot/config.toml` 中按名称引用（完整示例见 [config.example.toml](../config.example.toml)）：

```toml
[backend]
api_key = "vault:openai_key"       # 或 api_key_vault = "openai_key"

[[mcp.servers]]
name = "github"
transport = "stdio"
command = "npx"
args = ["-y", "@modelcontextprotocol/server-github"]
env = [{ name = "GITHUB_PERSONAL_ACCESS_TOKEN", value_vault = "github_token" }]
```

在 TUI 内也可以直接执行 `/vault set <name>` 通过掩码输入框实时录入机密，并在 `http_request` 请求头/URL/Body 中以 `vault:<name>` 引用。

## 测试与自动评估

```sh
# 单元测试
zig build test

# 离线 Agent、MCP 和中断恢复回归测试
zig build -Doptimize=ReleaseSmall
python3 eval/agent_smoke.py
python3 eval/recovery_smoke.py
python3 eval/p3_smoke.py
python3 eval/p4_smoke.py

# 全量隔离端到端评估（含 <1 MB 纯静态体积门禁 + 实时 LLM + MCP + Vault + TUI）
make eval
```

评估套件说明见 [eval/README.md](../eval/README.md)，代码结构与开发约束见 [AGENT.md](../AGENT.md)。

## 许可证

MIT，见 [LICENSE](../LICENSE)。
