# 更新日志

本文件从 0.11.0 开始记录中文发布说明。早期版本见[英文更新日志](../CHANGELOG.md)。

## [Unreleased]

## [0.11.0] - 2027-01-01

### 新增

- 支持用 NDK 构建 Android ARM64 PIE。保存失败时保留上一次完整会话，单次执行如未能保存回复会返回退出码 3。 ([#208](https://github.com/talkincode/scoot/pull/208))
- 为不完整回复提供有限次续写，支持找回截断的工具输出，压缩上下文时保留固定消息与摘要。 ([#209](https://github.com/talkincode/scoot/pull/209))
- 用 `scoot recover` 检查中断任务，无需重新执行工具。可选择 `minimal` 工具集或在 `serve` 中启用元数据事件。 ([#210](https://github.com/talkincode/scoot/pull/210))
- 按需发现 MCP 工具，在原截止时间内重试暂时性模型错误，并保留大量命令输出的脱敏预览。 ([#212](https://github.com/talkincode/scoot/pull/212))
- 支持限制任务时长和总 token 数，为已完成的会话创建分支，并用配对文件任务比较工具集。 ([#213](https://github.com/talkincode/scoot/pull/213))
- 支持用 `recall` 分页查阅长会话。为剥离符号的 Linux musl 构建启用链接时优化，执行工具前拦截格式错误或含有歧义的模型回复。 ([#214](https://github.com/talkincode/scoot/pull/214))
- 加载和保存会话时校验工具回执。支持多行 SSE 事件，兼容拒绝 `stream_options` 的网关，并报告用量和缓存统计的覆盖情况。 ([#215](https://github.com/talkincode/scoot/pull/215))
- 可在受信任的目录中启用项目说明，使用 `/steer` 在工具批次之间追加指令，并通过 `scripts/scoot_review.py` 审阅工作区变化。 ([#216](https://github.com/talkincode/scoot/pull/216))
- 宿主可启用按 ID 关联的问答、进度提示和提前返回会话 ID，交互失败时可查询是否需要恢复。终端新增多行粘贴、手动技能和脱敏失败摘要。Git 审阅会列出受快照上限影响的文件，评测脚本可对比两个二进制版本。 ([#217](https://github.com/talkincode/scoot/pull/217))

### 修复

- 按 ID 匹配流式工具调用，终止超时的命令进程组，隔离并发会话轮次。`scoot -c` 只续聊当前物理目录下的会话。 ([#211](https://github.com/talkincode/scoot/pull/211))
- 终端中按 Ctrl-C 可中断运行中的任务，结构化拒绝会阻止整批工具调用。续聊时刷新技能，追加指令后保留预算提示，上下文紧张时保护当前目标，并兼容更多窗口溢出错误和流式空帧。 ([#217](https://github.com/talkincode/scoot/pull/217))

### 变更

- 代码仓库和发行渠道已迁至 `talkincode`。Homebrew 软件包为 `talkincode/tap/scoot`，apt 软件源为 `https://talkincode.github.io/apt-tap`。 ([#207](https://github.com/talkincode/scoot/pull/207))
- Linux ARMv7 安装包和镜像改用 Thumb-2 指令集，保留 Cortex-A7 硬浮点 ABI。三种 Linux 发行目标均须通过静态链接和 1,000,000 字节上限检查。

[Unreleased]: https://github.com/talkincode/scoot/compare/v0.11.0...HEAD
[0.11.0]: https://github.com/talkincode/scoot/compare/v0.10.1...v0.11.0
