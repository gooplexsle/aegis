# Aegis 架构

Aegis 是 macOS 原生悬浮应用，使用 OpenAI 官方黑色 Blossom 矢量路径绘制 ChatGPT 图标。花结纹线为黑色，仅外轮廓内的空隙填白，外围透明，没有底板或边框。桌面图标和贴边把手均为 44×44 pt。悬停时图标保持原位，点击即可原地打开错误记录。拖动图标可调整位置，右键可退出应用。Aegis 不添加菜单栏图标，不读取 Codex 数据库，也不依赖外部插件或网关。

## 组件与数据流

```mermaid
flowchart TD
    Codex[Codex hooks] --> Script[pet-hook.zsh]
    Script --> Receiver[EventReceiver · POST /event]
    Receiver --> Decoder[PetEventDecoder / CodexHookDecoder]
    Decoder --> Pipe[EventPipe]
    Pipe --> Store[actor StateStore / SessionMachine]
    Store --> Snapshot[PetSnapshot]
    Snapshot --> Renderer[矢量桌宠 / 错误气泡]
    Renderer --> Panel[悬浮窗口]
    Pointer[拖动 / 悬停 / 点击 / 右键] --> Panel
```

`PetCore` 负责配置、hook 安装、HTTP 接收、Codex payload 解码和状态维护。`PetUI` 负责监听资源的应用级编排、AppKit 窗口和展示。SwiftPM 内部的 `PetX` 可执行目标负责启动 Aegis。

| 组件 | 拥有的职责 | 不承担的职责 |
| --- | --- | --- |
| `EventListeningCoordinator` | 接收器、运行配置、错误 hook 安装和监听状态 | 会话状态转移、窗口显隐 |
| `EventReceiver` | loopback 端口、token 校验、最小 HTTP 解析、连接生命周期 | 解读事件正文、保存历史或保证可靠投递 |
| `PetEventDecoder` / `CodexHookDecoder` | 校验 Codex 身份、提取字段、生成去重键和 `PetEvent` | 网络连接、状态存储、根据正文猜测其他来源 |
| `EventPipe` | 向状态层提供有界事件流 | 持久化、重放或可靠投递确认 |
| `SessionMachine` / `StateStore` | 按会话保存错误提醒、去重并提供待确认错误快照；持久化错误历史并按 ID 删除 | 窗口与贴边状态 |
| `ChatGPTAvatar` / `SimplePetRenderer` | 为桌面和贴边状态绘制相同的 44 pt 图标，并在出现新错误时显示气泡 | 网络资源、粒子、角色动画 |
| `ErrorHistoryPopover` | 按时间展示持久化的错误历史，支持逐条删除和一键清空 | 事件接收、状态转移 |
| `AppController` | 组合监听器、拖动吸附、边缘收起/展开、展示新错误并处理确认 | 直接管理端口绑定或 hook 安装流程 |

## 监听生命周期

`EventListeningCoordinator` 是 `@MainActor` 的内部类型，不依赖 AppKit。`Dependencies.live(paths:pipe:store:)` 连接真实服务；测试注入闭包句柄，避免写真实 hook 或占用桌宠端口。

`start()` 对同一协调器只生效一次。配置读取成功后启动接收器；接收器绑定成功，保存实际端口，再安装 Codex hooks。配置、端口和 hook 问题汇总为 `Status(text:isError:)`，并按顺序发布到 `StateStore.notice`，避免旧的清除覆盖新问题。没有独立的数据库扫描任务或第二个事件源。

`shutdown()` 幂等且可等待：先标记关闭、停止接收器并取消启动任务，再等待启动任务和已排队的提示任务。迟到的 listener 状态、启动结果和关闭后的回调不能复活本轮监听。`EventReceiver.stop()` 是同步入队接口，不能把返回时刻解释为所有在途连接都已处理完毕。

## 本地事件入口

接收器只绑定 IPv4 loopback，处理 `POST /event`，检查 `X-Pet-Token`，拒绝带 `Origin` 的浏览器请求，并且拒绝显式非 `codex` 的 `X-Pet-Agent`。`codex` 身份由 Aegis 自己生成的脚本发送；没有该 header 的请求仍保留旧脚本兼容行为，但正文仍必须是合法的 Codex hook payload。HTTP 解析只支持带 `Content-Length` 的最小请求子集，不支持 chunked 或 keep-alive。

HTTP 204 只表示请求通过接收器的格式和认证检查，不表示事件已经持久化、消费或显示。hook 投递是尽力而为；桌宠未运行时，Codex 不会从 Aegis 获得事件重放。

HTTP header 名在接收器中归一化为小写。`PetEventDecoder.decode(_:)` 只接受缺省或 `codex` 的 `x-pet-agent`，明确的其他值直接返回空事件；它不会根据 payload 内容把请求改判为另一种协议。Codex 会话使用 `codex:<thread/session ID>`。

## Codex hooks

`CodexHookInstaller` 把 4 种 command hooks 合并到 Codex home 的 `hooks.json`，默认目录为 `~/.codex/`；设置 `CODEX_HOME` 时使用该目录。安装时清除旧版 PetX / Aegis hook，再加入当前 4 个；其他条目保留，并在修改前备份。

Codex CLI `0.177.4` 定义 14 种 hook 事件：`PreModelRequest`、`PostModelRequest`、`PreToolUse`、`PermissionRequest`、`PostToolUse`、`PreCompact`、`PostCompact`、`SessionStart`、`SessionEnd`、`UserPromptSubmit`、`SubagentStart`、`SubagentStop`、`Stop`、`Interrupt`。Aegis 只注册需要的四种。完整事件名见 [Codex 0.177.4 HookEventName schema](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-protocol/schema/typescript/v2/HookEventName.ts)。

各事件用途、matcher 和执行规则见[完整 hook 清单](codex-hooks.md)。

`pet-hook.zsh` 读取标准输入 JSON 并转发到本地接收器。端口与 token 保存在权限为 `0600` 的 curl 配置中，token 不放入命令行参数。

| Codex hook | Aegis 行为 |
| --- | --- |
| `PreModelRequest` | 记录同一请求下一次 attempt 的开始，不确认旧失败提醒 |
| `PostModelRequest` | 主线程 sampling 请求失败时建立提醒；提醒保持显示，直到用户点击查看 |
| `SubagentStop` | 子代理最终消息被启发式规则判断为失败时建立提醒 |
| `Stop` | assistant turn 结束时建立完成通知，逐个点击确认 |

### 模型请求事件边界

Codex command hooks 提供 `PreModelRequest` 和 `PostModelRequest`。后者携带 `status`（`completed`、`failed`、`cancelled`）、`error`、`request_id`、`attempt_number`、`kind` 和子代理身份字段，可观察单次模型请求 attempt 的结果。Aegis 只接收无子代理身份的主 Codex 线程 `kind=sampling` 请求，并按 `thread_id` 关联会话。失败结果建立待查看提醒，后续重试或成功不会清除它；用户点击图标或错误气泡查看错误历史后才确认提醒。单次 attempt 失败不证明整个 assistant turn 最终失败。对应的 CLI 实现见 [model_request.rs](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/hooks/src/events/model_request.rs)。

`attempt_number` 可用于显示请求重试进展，但单次 `status=failed` 只表示该次 attempt 失败，不足以判断整个 assistant turn 最终失败。

`SubagentStop` 没有结构化成功/失败状态，Aegis 使用英文错误标记和短语匹配最终消息，可能出现误报或漏报。

## 状态、错误与完成确认

`SessionMachine` 是时间由调用方传入的值类型；`StateStore` 是 actor，每个会话维护状态和待确认错误，再聚合为 `PetSnapshot`。桌宠只读取错误提醒；其他会话状态不改变其外观。

错误提醒保存在内存中，应用退出后不保留。新错误替换同一会话旧提醒；确认时通过 `sessionID + errorID` 匹配，迟到的旧确认不能清除新提醒。

### 错误确认

hooks-only runtime 不产生通用的 `.errorObserved` 事件；`PostModelRequest(status=failed)` 为失败 attempt 建立待确认提醒，`SubagentStop` 在最终消息被判为失败时建立提醒。错误会一直展示到用户点击图标或错误气泡查看记录；重试、成功响应或新 prompt 都不会自动确认。`Stop` 用于产生完成通知，不会确认错误。

`SimplePetRenderer` 从快照中选择一条待确认错误，用项目名作为标题，显示错误来自主代理还是子代理，并附上简短摘要。点击错误气泡可确认当前提醒，历史记录仍会保留。如果其他会话还有待确认的错误，气泡会继续显示下一条。

点击 ChatGPT 图标或错误气泡会打开完整错误历史，并确认当前展示的错误提醒；历史记录仍保留。可以逐条删除，也可以点击「清空全部」一次删除所有会话的历史记录。面板在点击时收集要删除的记录 ID，`StateStore` 只确认与这些 ID 匹配的提醒。操作期间收到的新错误会保留。

拖动结束时，窗口在距屏幕有效边缘 28 pt 内吸附。贴边把手在悬停和点击时都保持原位，点击后错误记录面板直接以把手为锚点。开始拖动把手或收到新的待确认错误时，窗口才恢复 260×260 pt 的透明画布，图标仍为 44×44 pt。气泡使用固定图层，待确认错误会让画布保持展开。提醒清除后，鼠标离开且记录面板和右键菜单都已关闭时，贴边窗口会延迟收回。图标与气泡以外的透明区域允许鼠标穿透。

历史写入 `~/Library/Application Support/ClaudePet/errors.json`，文件权限为 `0600`，目录权限为 `0700`。启动时读取历史，但不恢复已经确认的实时提醒。

## 代码布局与扩展位置

```text
Sources/
├── PetCore/
│   ├── Adapter/  Codex hook decoder、JSON/身份解析工具、EventPipe
│   ├── Config/   PetPaths、AppConfig、安全文件写入
│   ├── Hooks/    Codex hook 合并安装与本地投递脚本
│   ├── Ingest/   EventReceiver
│   ├── Model/    PetEvent、PetState
│   └── State/    SessionMachine、StateStore、SessionInfo
├── PetUI/
│   ├── App/      AppController、EventListeningCoordinator、最小菜单
│   ├── Panels/   旧版会话与设置界面组件
│   ├── Render/   SimplePetRenderer、矢量气泡、离屏导出工具
│   └── Window/   桌宠窗口与位置
└── PetX/main.swift
Tests/
├── PetCoreTests/ Codex payload、HTTP、生命周期、状态与错误管线
└── PetUITests/   协调器 fake、完成确认、错误身份、边缘展示
```

新增 Codex hook 事件时，在 `CodexHookDecoder` 扩展字段校验、身份和去重键，并在 `SessionMachine` 定义状态语义。不要让 decoder 写文件、让渲染器清核心错误，或让窗口控制器重新拥有输入资源。

Swift Package Manager 构建 `PetCore`、`PetUI`、`PetX`，以及 `PetCoreTests`、`PetUITests`。最低 macOS 13，没有第三方 Swift package 依赖。

## 用户数据兼容

对外名称为 `Aegis`。SwiftPM 内部可执行目标仍叫 `PetX`；旧应用升级时保留下列标识：

- Bundle identifier：`local.claudepet`。
- Codex hook 使用稳定标记 `--agent codex` 识别并替换旧版命令。
- 数据目录：`~/Library/Application Support/ClaudePet/`。
- 偏好设置键，以及 `ClaudePet/bin/pet-hook.zsh` 脚本路径。

这些名称不代表接入 Claude Code。配置只保存本地端口和随机 token，旧 `agents` 字段被忽略。旧配置不再读取，也不在启动时自动删除或改写。Codex hooks 中其他用户条目保持原样。

## 构建与验证

在 `agent-desktop-pet` 目录执行：

```sh
swift test
zsh scripts/bundle.sh
```

核心测试使用临时输入和隔离端口；receiver 生命周期测试可控地投递 listener 状态，覆盖启动中停止、取消、迟到状态与重启。协议测试覆盖 Codex 身份、malformed payload、模型 request attempt 去重和 hook 安装合并。协调器测试用 fake 验证配置、绑定、hook、提示顺序及 shutdown。展示测试覆盖逐条完成确认、错误身份与边缘展开。

离屏气泡渲染用于核对实际缩放、长中英文项目名、两行标题、样式切换及动画边界；它不代替真实桌面点击或真实 hook 的端到端验证。具体通过结果与已安装版本属于当次交付记录，不在本文预置。
