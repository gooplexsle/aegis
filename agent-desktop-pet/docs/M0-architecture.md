# PetX 架构

PetX 是 macOS 原生桌宠，接收 Codex 会话事件和 Magpie 网关的错误、重试推送。Codex 本地历史数据库另行补充主会话回合的最终失败。输入统一转换为 `PetEvent`，由状态层生成会话快照，再由展示层决定宠物、气泡和未确认提醒。

## 组件与数据流

```mermaid
flowchart TD
    Codex[Codex hooks] --> Script[pet-hook.zsh]
    Script --> Receiver[EventReceiver · POST /event]
    Magpie[Magpie hooks · HTTP 推送] --> Receiver
    Receiver --> Router[PetEventDecoder]
    Router --> CodexDecoder[CodexHookDecoder]
    Router --> MagpieDecoder[MagpieGatewayDecoder]
    CodexDecoder --> Pipe[EventPipe]
    MagpieDecoder --> Pipe
    DB[Codex SQLite 历史] --> Monitor[CodexErrorMonitor]
    Monitor --> Pipe
    Pipe --> Store[actor StateStore / SessionMachine]
    Store --> Snapshot[PetSnapshot]
    Snapshot --> List[设置 / 会话列表 / 菜单]
    Snapshot --> Presentation[CompletionPresentation]
    Presentation --> Render[渲染副本 / 气泡 / 边缘展开]
```

`PetCore` 负责接收、解码、安装 hook、读取 Codex 失败历史和维护状态。`PetUI` 负责监听资源的应用级编排、AppKit 窗口和展示。`PetX` 可执行目标只负责启动应用。

| 组件 | 拥有的职责 | 不承担的职责 |
| --- | --- | --- |
| `EventListeningCoordinator` | 接收器、运行配置、Codex hook 安装、数据库监控的启动与关闭；监听健康状态和有序系统提示 | 会话状态转移、完成确认、窗口交互 |
| `PetEventDecoder` | 按请求来源选择协议解码器 | 根据正文猜测来源、合并两个来源的会话 |
| `CodexHookDecoder` / `MagpieGatewayDecoder` | 各自协议的校验、身份、去重键和 `PetEvent` 转换 | 网络连接、状态存储 |
| `EventPipe` | 各输入到状态层的有界事件流 | 持久化、重放或可靠投递确认 |
| `SessionMachine` / `StateStore` | 每会话活动、错误锁存、定时转移与跨会话聚合 | 用户未读完成队列、窗口显示 |
| `CompletionPresentation` | 保存已观察到的未确认完成，生成渲染副本 | 改写核心会话快照、确认错误 |
| `AppController` | 组合上述组件，处理窗口、点击、边缘收起和快照分发 | 直接管理端口绑定、数据库监控和 hook 安装流程 |

## 监听生命周期

`EventListeningCoordinator` 是 `@MainActor` 的内部类型，不依赖 AppKit。它通过 `Dependencies.live(paths:pipe:store:)` 连接真实服务，测试则注入闭包句柄，避免写真实 hook、占用桌宠端口或读取用户数据库。

`start()` 对同一协调器只生效一次。数据库补充监控独立启动；配置读取失败不会阻止它运行。接收器成功绑定后，才保存实际端口并安装 Codex hooks。监听、配置、hook 和数据库问题汇总为 `Status(text:isError:)`，供设置界面显示；`StateStore.notice` 的更新按先后顺序串行提交，避免旧的清除覆盖新问题。

`shutdown()` 幂等且可等待：标记关闭、使监控代际 ID 失效、请求停止接收器并取消启动任务，然后等待启动任务、停止监控并等待已排队的提示任务。关闭后的监控回调和迟到启动结果会被丢弃，迟到启动成功的接收器也会再次收到停止请求。`AppController` 的正常退出路径等待同一个 shutdown 任务。

`EventReceiver` 在串行队列中管理正在绑定和已绑定的 listener、端口尝试及连接。启动任务取消或启动期间 `stop()` 会以 `CancellationError` 结束待完成的启动；binding UUID 防止旧 listener 的迟到状态复活本轮监听。`stop()` 保持同步调用接口，实际关闭操作入队执行，不能把它的返回视为 socket 已同步释放，也不能据此保证所有在途事件已处理完毕。

## 本地事件入口与来源路由

接收器只绑定 IPv4 loopback，处理 `POST /event`，检查 `X-Pet-Token` 并拒绝带 `Origin` 的浏览器请求。HTTP 解析支持带 `Content-Length` 的最小请求子集，不支持 chunked 或 keep-alive。HTTP 204 表示请求通过接收器检查，不是事件已持久化或已显示的确认。

HTTP header 名在接收器中归一化为小写。`PetEventDecoder.decode(_:)` 使用 `x-pet-agent` 的值路由：

| 来源值 | 解码规则 |
| --- | --- |
| `codex` 或缺省 | Codex hook payload；缺省行为保留历史兼容 |
| `magpie` | 必须具有支持的 Magpie envelope schema 和事件类型 |
| 其他显式值 | 拒绝，不根据正文改判为支持的来源 |

`CodexHookDecoder.decode(_:)` 保留兼容入口，委托给中性路由；新接入代码使用 `PetEventDecoder`。`MagpieGatewayDecoder.decode(_:)` 的直接调用同样要求 Magpie 来源身份。共用 JSON、序号与终端字段解析放在 `EventPayloadDecoding`，协议专属逻辑留在各 decoder。

Codex 会话使用 `codex:<thread/session ID>`，Magpie 使用 `magpie:<conversation/event ID>`。它们不会自动合并成同一个会话；同一次底层失败可能分别被模型 hook、网关和最终失败历史观察到，各自粒度和去重键不同。

## Codex hooks

`CodexHookInstaller` 把自己的 9 种 command hooks 合并到 Codex home 的 `hooks.json`，默认目录为 `~/.codex/`；设置 `CODEX_HOME` 时使用该目录。安装和卸载仅匹配 PetX 的 hook 标记，保留其他条目，并在修改前备份。

`pet-hook.zsh` 读取标准输入 JSON 并转发到本地接收器。端口与 token 保存在权限为 `0600` 的 curl 配置中，token 不放入命令行参数。

| Codex hook | PetX 行为 |
| --- | --- |
| `SessionStart` | 创建或恢复空闲会话 |
| `UserPromptSubmit` | 开始新一轮思考，清除工具集合 |
| `PreToolUse` | 进入工具执行；输入类工具显示等待输入 |
| `PermissionRequest` | 进入等待批准 |
| `PostToolUse` | 结束对应工具，回到思考或仍在执行的工具状态 |
| `PostModelRequest` | 锁存符合条件的主线程模型请求 attempt 失败 |
| `Stop` | 核心状态进入完成；展示层记录未确认完成 |
| `Interrupt` | 当前活动回到空闲，不生成失败，也不确认已有错误 |
| `SessionEnd` | 标记离线；到期后移除没有待确认错误的会话 |

`PostModelRequest` 仅接收 `kind=sampling`、`status=failed`、无 `agent_id/agent_type`，且具有有效 `thread_id`、`turn_id`、`request_id`、正数 `attempt_number` 的输入。会话使用 `thread_id`，以 thread/turn/request/attempt 去重。`completed`、`cancelled`、compaction 和子代理请求被忽略。

这种失败表示一次模型请求尝试失败，不能据此判定整个任务最终失败；Codex 可能继续重试或后续成功。普通进展和成功 hook 不会自动确认已锁存错误。单个工具非零退出也不直接生成任务失败提醒。

## Magpie 网关推送

网关插件通过异步 hooks 生成 `magpie.gateway-event.v1` envelope，同时写 JSONL 并尽力推送到桌宠。两个输出使用相同事件 ID，桌宠不依赖读取 JSONL。插件配置、完整模块说明和开发命令见[根 README](../../README.md)。

| 插件模块 | 责任 |
| --- | --- |
| `watch.hooks.mjs` | 筛选、错误脱敏、客户端重试关联、事件封装及双输出分发 |
| `watch.event-log.mjs` | 文件路径、串行追加和 10 MiB 轮转 |
| `watch.desktop-pet.mjs` | 读取桌宠端口/token、loopback POST、900 ms 超时与 32 个待投递上限 |
| `watch.gateway.mjs` / `watch.shared.mjs` | 同步诊断与无 Node 依赖的公共身份解析，保持受限运行环境边界 |

`request.error` 在异步响应 hook 观察到失败时立即产生，后续成功不会撤回日志。相同会话和用户输入的后续请求可产生 `request.retry`。插件过滤宿主明确标识的子代理请求；缺少宿主标识的客户端无法可靠区分。HTTP 与文件失败彼此独立，不会在进程重启后重放未送达事件。

桌宠解码 `request.error` 为 `errorObserved`，解码 `request.retry` 为 `retryObserved`。decoder 也兼容 `provider.retry`，但当前同步 middleware 只把它写入 Magpie 诊断日志，不向桌宠或 JSONL 投递，不能把解码支持视为已启用这条推送。

插件 `project` 只包含 `cwd` 的最后一级目录名，可能为空，不含完整路径。桌宠将有效 `cwd` 或 `project` 用作项目身份；缺失时显示“未记录项目”，不从会话 ID 猜项目名。插件拿不到的上游错误正文也无法由桌宠恢复。

## Codex 最终失败的数据库补充

`CodexErrorMonitor` 每秒以只读连接检查 Codex home 中两个数据库：

- `thread_history_1.sqlite`：查询 `thread_turns.status = 'failed'`，从 `error_json.message` 读取回合错误。
- `state_5.sqlite`：查询 `threads` 的 `source`、`cwd`、`attached_thread_parent_id`，确认主会话身份和项目。

以 `(thread_id, turn_id)` 去重，过滤 source 为 subagent 或带父线程 ID 的记录。只有元数据已存在的主会话失败才生成 `errorObserved`；元数据暂缺时留待后续扫描。正常完成、用户中断、工具失败后继续成功的回合，不通过这条路径生成失败提醒。

每次启用后的首次成功扫描只建立基线，不重放已有失败，包括未监听期间发生的失败。读取异常时报告监听问题并在后续扫描重试，恢复后清除问题。扫描完整成功后才提交已观察集合，避免一次数据库错误导致漏记。

这条路径只报告 Codex 已持久化的回合最终失败。模型请求重试期间，即时提醒可以已经由 `PostModelRequest` 或 Magpie 发出；不能把“数据库尚无最终失败”解释为整个桌宠不提醒。

实现依赖当前 paginated SQLite 历史投影与 schema。Legacy、ephemeral、不写这些数据库的运行方式或投影故障可能不被此路径覆盖；没有 rollout 文件回退。历史投影的版本化源码依据可参考官方 `rust-v0.174.0` 的[失败状态投影](https://github.com/openai/codex/blob/rust-v0.174.0/codex-rs/app-server-protocol/src/protocol/thread_history.rs)和[SQLite 历史写入](https://github.com/openai/codex/blob/rust-v0.174.0/codex-rs/thread-store/src/local/thread_history.rs)，不应把该版本作为未来 schema 的保证。

## 状态、错误与完成确认

`SessionMachine` 是时间由调用方传入的值类型；`StateStore` 是 actor，每个会话维护一台状态机，再聚合为 `PetSnapshot`。显示优先级从低到高为：离线、空闲、完成、思考、输出、执行工具、正在重试、错误、等待输入、等待批准。升级和明确结束立即生效，工作状态间降级短暂防抖。

工作状态静默默认 90 秒回空闲，不产生完成。`Stop` 让核心 `.done` 默认保持 2.5 秒后回空闲；工具、完成、离线和防抖期限由 `StateStore` 定时推进。

### 错误确认

`errorObserved` 只更新有效项目路径并锁存本次错误，不刷新 hook 序号、活跃时间、当前工具、活动状态计时或离线删除期限。每个会话保留当前一条待确认错误，新失败会替换该会话旧提醒。

`SessionMachine.displayInfo` 在活动信息上附加待确认错误；等待输入和等待批准保持更高优先级。因此 `PetSnapshot.sessions` 已包含错误展示覆盖，并非纯底层活动。底层活动继续更新，普通进展不自动确认错误。

确认必须同时匹配 `sessionID + errorID`。气泡点击确认当前显示的错误；详情面板的关闭按钮确认打开时捕获的身份，迟到的旧确认不能清除新失败。窗口外点击或普通收起只关闭面板。`retryObserved` 则明确清除同会话的单次错误并进入正在重试；不同来源的会话 namespace 不会互相清除。

离线会话有待确认错误时暂缓删除，确认后沿用原离线清理期限。错误仅保存在内存，应用退出后不保留。

### 完成确认与窗口展示

`CompletionPresentation` 从收到的快照中收集 `.done`，以 `sessionID + stateSince` 标识一次完成，容量 128。已接收的未确认提示不会按时间过期；一次点击只确认当前一条，随后推进下一条。容量满时保护已接收项，拒收项不记为已见；后续快照仍有该完成且容量空出时，可以再接收。

错误会暂时遮住已进入完成队列的提示，确认错误后继续展示。由于输入快照已经包含错误覆盖，尚未被展示层观察到的 `.done` 可能被遮住；此队列不提供持久化或每次完成必达保证。

会话列表、设置和菜单继续使用 `StateStore` 原始快照，完成气泡使用展示层生成的副本。确认最后一条后，展示层抑制核心短暂 `.done` 的气泡回退，不改实际会话状态。

新完成开始展示时，桌宠会从隐藏或边缘收起状态恢复一次；重复快照、同一提醒暂停后恢复不会反复覆盖主动隐藏。还有可见完成或未确认错误时保持边缘展开，确认完恢复普通收缩规则。

`BubbleLayer` 只负责文字、测量、动画和命中区域，不拥有确认状态。错误、重试、等待和完成共用清晰的项目行；长标题最多两行、项目单行截断，布局与弹簧缩放按实际画布边界调整。透明边缘头像和用户的缩放、位置、偏好独立于通知状态。

## 代码布局与扩展位置

```text
Sources/
├── PetCore/
│   ├── Adapter/  来源路由、两种协议 decoder、中性解析工具、EventPipe
│   ├── Config/   PetPaths、AppConfig、安全文件写入
│   ├── Hooks/    Codex hook 合并安装与本地投递脚本
│   ├── Ingest/   EventReceiver、CodexErrorMonitor
│   ├── Model/    PetEvent、PetState
│   └── State/    SessionMachine、StateStore、SessionInfo
├── PetUI/
│   ├── App/      AppController、EventListeningCoordinator、CompletionPresentation、菜单
│   ├── Panels/   设置、会话列表、错误详情
│   ├── Render/   像素宠物、动画、BubbleLayer
│   └── Window/   桌宠窗口、位置与边缘收起
└── PetX/main.swift
Tests/
├── PetCoreTests/ 协议、HTTP、生命周期、数据库、状态与错误管线
└── PetUITests/   协调器 fake、完成确认、错误身份、边缘展示
```

新增协议来源时，在 `Adapter` 实现 decoder 并显式接入路由；新增监听服务时，由协调器组合其生命周期。状态语义改动放在事件和状态机，未读交互放在展示层，排版只改渲染层。不要让 decoder 写文件、让渲染器清核心错误，或让窗口控制器重新拥有输入资源。

Swift Package Manager 构建 `PetCore`、`PetUI`、`PetX`，以及 `PetCoreTests`、`PetUITests`。最低 macOS 13，没有第三方 Swift package 依赖。

## 用户数据兼容

对外名称为 `PetX`，以下旧名称保留用于升级兼容：

- Bundle identifier：`local.claudepet`。
- 数据目录：`~/Library/Application Support/ClaudePet/`。
- 偏好设置键和 hook 脚本标记中的 `ClaudePet`。

这些名称不代表接入 Claude Code。配置只保存本地端口和随机 token，旧 `agents` 字段被忽略。旧 Claude 或 OpenCode 配置不再读取，也不在启动时自动删除或改写。Codex hooks 中其他用户条目保持原样。

## 构建与验证

在 `agent-desktop-pet` 目录执行：

```sh
swift test
zsh scripts/bundle.sh
```

打包脚本生成 `dist/PetX.app`、写入 `Info.plist` 并进行 ad-hoc 签名。SwiftPM 构建和打包应由同一执行者顺序完成，避免共享 `.build` 的并发冲突。

核心测试使用临时数据库和隔离端口；receiver 生命周期测试可控地投递 listener 状态，覆盖启动中停止、取消、迟到状态与重启。协议测试保留旧入口兼容和来源隔离。协调器测试用 fake 验证配置、绑定、hook、监控问题、有序提示及 shutdown。展示测试覆盖逐条完成确认、错误身份与边缘展开。

离屏气泡渲染用于核对实际缩放、长中英文项目名、两行标题、样式切换及动画边界；它不代替真实桌面点击或真实 hook 的端到端验证。测试与探针应使用临时输入，不向正在运行的桌宠注入模拟事件。具体通过结果与已安装版本属于当次交付记录，不在本文预置。
