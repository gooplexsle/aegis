# Codex CLI Hooks 事件清单

本文按本机 Codex CLI `0.177.4` 整理。该版本在官方版本化 schema 中列出 **14 种 hook 事件**。schema 的 app-server 枚举值使用 lowerCamelCase；`hooks.json` 配置键和 command hook 输入的 `hook_event_name` 使用表中的 PascalCase。OpenAI Hooks 指南是动态页面；事件数和名称以版本化 schema 为准，行为说明以查阅时的官方指南为准。

官方资料：

- [OpenAI Codex Hooks 指南](https://learn.chatgpt.com/docs/hooks)
- [Codex CLI 0.177.4 `HookEventName` schema](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-protocol/schema/typescript/v2/HookEventName.ts)
- [Codex CLI 0.177.4 hooks 实现](https://github.com/openai/codex/tree/rust-v0.177.4/codex-rs/hooks/src/events)

## 事件列表

| 事件 | 触发时机 | 用途与行为边界 |
| --- | --- | --- |
| `SessionStart` | 会话启动、恢复、清空、fork，或压缩后继续 | 可按 `source`（`startup`、`resume`、`clear`、`compact`、`fork`）筛选，也可给模型添加上下文。返回 `continue: false` 会结束该轮，不再发送下一次模型请求。 |
| `UserPromptSubmit` | 用户 prompt 即将发送给模型 | 可添加上下文或阻止该 prompt。输入包含 `prompt`。不支持 matcher。 |
| `PreToolUse` | 支持的工具调用即将执行 | 可阻止或改写部分工具输入，也可补充上下文。覆盖范围有边界，不能视为完整安全策略。matcher 按工具名筛选。 |
| `PermissionRequest` | Codex 即将询问用户是否批准某项操作 | 可选择允许、拒绝或不作决定以保留正常审批流程。只对确实需要审批的操作触发。matcher 按工具名筛选。 |
| `PostToolUse` | 支持的工具调用返回结果后 | 可把反馈交给后续模型处理；工具已经执行，hook 不能撤销其副作用。Bash 非零退出也会触发。matcher 按工具名筛选。 |
| `PreCompact` | Codex 压缩对话上下文之前 | 可记录或干预压缩前流程；返回 `continue: false` 可阻止本次压缩。matcher 按 `trigger`（`manual` 或 `auto`）筛选。 |
| `PostCompact` | Codex 压缩对话上下文之后 | 可补充压缩后的上下文或终止后续处理。matcher 按 `trigger`（`manual` 或 `auto`）筛选。 |
| `PreModelRequest` | 每次模型请求 attempt 发送之前 | 用于观察模型请求和重试。它不是用户 prompt hook；matcher 不生效，输出不能改模型上下文或阻止请求。 |
| `PostModelRequest` | 每次模型请求 attempt 返回之后 | 报告 `completed`、`failed` 或 `cancelled`，以及可用的错误和 token 使用量。一次 attempt 失败不能单独证明整轮任务失败；matcher 不生效，输出仅用于诊断。 |
| `SubagentStart` | 子代理启动时 | 可向子代理添加上下文。matcher 按 `agent_type` 筛选；`continue: false` 不会阻止子代理启动。 |
| `SubagentStop` | 子代理停止时 | 可检查子代理最后消息并要求继续执行；输入包含子代理身份和 `stop_hook_active`。matcher 按 `agent_type` 筛选。 |
| `Stop` | 主代理一轮即将结束时 | 可要求 Codex 基于新的 continuation prompt 继续。若 hook 拦截并要求继续，Stop 后续还可能再次触发；事件本身不表示任务成功。输入提供 `last_assistant_message` 和 `stop_hook_active`。不支持 matcher。 |
| `Interrupt` | 用户打断正在运行的主线程 turn 时 | 适合记录打断或清理 hook 自己启动的工作。空闲线程和子代理不会触发；不能取消这次打断，也不会自动重启 turn。不支持 matcher。 |
| `SessionEnd` | 主线程会话结束并执行收尾时 | 适合保存记录或清理资源。切换会话不代表立即结束；归档或删除仍打开的会话、正常关闭，或符合空闲条件时会触发。子代理不触发，输出不能改变 Codex 控制流。matcher 当前只匹配 `other`。 |

## 配置与运行规则

- hook 可来自系统、用户、可信项目、启用的插件，以及 MDM、cloud 或 `requirements.toml` 管理的来源。用户级路径默认是 `~/.codex/hooks.json`，设置 `CODEX_HOME` 时为 `$CODEX_HOME/hooks.json`。配置也可内联写在相应 `config.toml` 的 `[hooks]` 段。
- 每个事件可配置 matcher 组和一个或多个 handler。所有匹配的 hook 都会运行；同一事件的多个命令 hook 可以并行启动，因此一个 hook 不能阻止另一个匹配 hook 开始。
- matcher 是正则表达式，但只有表中列出的事件支持 matcher。`PreModelRequest`、`PostModelRequest`、`UserPromptSubmit`、`Stop` 和 `Interrupt` 会忽略 matcher。
- Command hook 每次从标准输入接收一个 JSON 对象。常见字段包括 `session_id`、`transcript_path`、`cwd`、`hook_event_name`、`model`；turn 相关事件通常也有 `turn_id`。Transcript 文件格式不是稳定 API。
- hook 默认同步执行。Command handler 可设置 `async: true` 在后台运行；Codex 每个 session 最多并发运行 8 个后台 hook。后台 hook 不能阻止、批准或改写正在发生的操作，session 结束时尚未完成的后台 hook 会被取消。
- `SessionEnd` 即使配置 `async: true` 也始终同步运行。`SessionEnd` 和 `Interrupt` 默认超时为 1 秒，最大为 3 秒；其他 hook 多数默认超时为 600 秒。
- 非托管 hook 首次运行或定义变更后需要在 Codex `/hooks` 中审查并信任。官方文档还说明，不同配置来源的匹配 hook 会合并运行；重复配置同一命令可能导致重复执行。

## Aegis 当前订阅

Aegis 安装 3 种事件：

| 事件 | Aegis 用途 |
| --- | --- |
| `PreModelRequest` | 跟踪主线程模型请求 attempt。 |
| `PostModelRequest` | 暂存主代理 sampling 请求的失败，重试期间不提醒或写入历史。本轮 `Stop` 后只记录并通知最后一次未解决的失败，同请求重试成功或取消时清除候选。带子代理身份的请求结果直接忽略。 |
| `Stop` | 收尾本轮事件。有待确认的模型失败时只发送最后一次错误通知，否则保存完成记录并发送完成通知。 |

若结束事件缺失且没有活跃模型请求，已有的 90 秒无活动超时会将最后候选失败收尾并通知。活跃重试期间继续等待其结果。

Aegis 未订阅其余 11 种事件。其本地 hook 是异步的尽力投递：如果 Aegis 退出或本地接收器不可用，Codex 不会为 Aegis 重放漏掉的通知。

`SubagentStop` 不再安装，避免为子代理结束额外调用 shell 和 curl。解码器仍兼容旧版投递的生命周期事件，但不解析最终消息判断失败，不触发错误提醒，也不写入错误历史。下一次启动安装 hooks 时会移除 Aegis 旧有的 `SubagentStop` 命令，第三方同名事件项保持原样。

子代理报错不提示、不记录；这一规则只作用于后续事件，已有错误历史不会因此删除。
