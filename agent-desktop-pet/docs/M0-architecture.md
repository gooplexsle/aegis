# Aegis 架构

Aegis 是 macOS 原生菜单栏应用。左键点击菜单栏图标，在图标下方打开「消息记录」列表，统一展示错误和任务完成记录。右键或 Control 左键打开包含通知测试、邮件设置与退出命令的菜单。新错误和完成事件通过 macOS 系统通知提示，菜单栏图标旁显示 Notification Center 中已送达的通知数量。点击系统通知也会在菜单栏下方打开同一列表。Aegis 不读取 Codex 数据库，也不依赖外部插件或网关。

## 组件与数据流

```mermaid
flowchart TD
    Codex[Codex hooks] --> Script[pet-hook.zsh]
    Script --> Receiver[EventReceiver · POST /event]
    Receiver --> Decoder[PetEventDecoder / CodexHookDecoder]
    Decoder --> Pipe[EventPipe]
    Pipe --> Store[actor StateStore / SessionMachine]
    Store --> Snapshot[PetSnapshot]
    Store --> MessageEvents[错误与完成事件]
    Snapshot --> History[消息记录]
    MessageEvents --> Notifications[macOS 系统通知]
    Notifications -->|点击通知| History
    Notifications -->|已送达数量| MenuBar[菜单栏图标与通知数量]
    MenuBar -->|左键| History
    MenuBar -->|右键或 Control 左键| TestMenu[通知测试 / 邮件 / 退出菜单]
    TestMenu --> Notifications
    MessageEvents --> Email[邮件推送]
    TestMenu --> Email
```

`PetCore` 负责配置、hook 安装、HTTP 接收、Codex payload 解码和状态维护。`PetUI` 负责监听资源的应用级编排、AppKit 窗口和展示。SwiftPM 内部的 `PetX` 可执行目标负责启动 Aegis。

| 组件 | 拥有的职责 | 不承担的职责 |
| --- | --- | --- |
| `EventListeningCoordinator` | 接收器、运行配置、错误 hook 安装和监听状态 | 会话状态转移、窗口显隐 |
| `EventReceiver` | loopback 端口、token 校验、最小 HTTP 解析、连接生命周期 | 解读事件正文、保存历史或保证可靠投递 |
| `PetEventDecoder` / `CodexHookDecoder` | 校验 Codex 身份、提取字段、生成去重键和 `PetEvent` | 网络连接、状态存储、根据正文猜测其他来源 |
| `EventPipe` | 向状态层提供有界事件流 | 持久化、重放或可靠投递确认 |
| `SessionMachine` / `StateStore` | 按会话去重、生成提醒，发布快照与错误/完成事件，保存记录并按 ID 删除 | 菜单栏与窗口展示 |
| `ChatGPTAvatar` / `SimplePetRenderer` | 为离屏预览绘制静态图标 | 运行时菜单栏交互、系统通知 |
| `MacOSNotificationCenter` | 请求通知权限、提交错误与完成通知，并还原通知点击目标 | 消息历史存储、Codex 事件解码 |
| `MessageHistoryPopoverController` | 在菜单栏图标下方按时间倒序展示错误和完成记录，支持逐条删除和一键清空 | 事件接收、状态转移 |
| `EmailPushCoordinator` / `SMTPMailSender` | 管理邮件开关、消息去重、串行发送，以及 QQ SMTP 投递 | macOS 系统通知、消息历史存储 |
| `EmailSettingsStore` / `EmailCredentialStore` | 保存普通邮件配置并将 QQ 授权码存入 macOS 钥匙串 | 邮件发送队列、系统通知 |
| `StatusMenu` | 提供菜单栏入口、通知计数、左键消息列表和右键通知测试、邮件与退出菜单 | 系统通知投递、消息历史存储 |
| `AppController` | 组合监听器、系统通知、邮件推送、菜单栏计数和消息记录，协调按钮与通知点击 | 直接管理端口绑定或 hook 安装流程 |

## 监听生命周期

`EventListeningCoordinator` 是 `@MainActor` 的内部类型，不依赖 AppKit。`Dependencies.live(paths:pipe:store:)` 连接真实服务；测试注入闭包句柄，避免写真实 hook 或占用应用接收端口。

`start()` 对同一协调器只生效一次。配置读取成功后启动接收器；接收器绑定成功，保存实际端口，再安装 Codex hooks。配置、端口和 hook 问题汇总为 `Status(text:isError:)`，并按顺序发布到 `StateStore.notice`，避免旧的清除覆盖新问题。没有独立的数据库扫描任务或第二个事件源。

`shutdown()` 幂等且可等待：先标记关闭、停止接收器并取消启动任务，再等待启动任务和已排队的提示任务。迟到的 listener 状态、启动结果和关闭后的回调不能复活本轮监听。`EventReceiver.stop()` 是同步入队接口，不能把返回时刻解释为所有在途连接都已处理完毕。

## 本地事件入口

接收器只绑定 IPv4 loopback，处理 `POST /event`，检查 `X-Pet-Token`，拒绝带 `Origin` 的浏览器请求，并且拒绝显式非 `codex` 的 `X-Pet-Agent`。`codex` 身份由 Aegis 自己生成的脚本发送；没有该 header 的请求仍保留旧脚本兼容行为，但正文仍必须是合法的 Codex hook payload。HTTP 解析只支持带 `Content-Length` 的最小请求子集，不支持 chunked 或 keep-alive。

HTTP 204 只表示请求通过接收器的格式和认证检查，不表示事件已经持久化、消费或显示。hook 投递是尽力而为；Aegis 未运行时，Codex 不会从 Aegis 获得事件重放。

HTTP header 名在接收器中归一化为小写。`PetEventDecoder.decode(_:)` 只接受缺省或 `codex` 的 `x-pet-agent`，明确的其他值直接返回空事件；它不会根据 payload 内容把请求改判为另一种协议。Codex 会话使用 `codex:<thread/session ID>`。

每条连接使用增量解析器：分片只检查可能跨片的 header 分隔符，header 完整后解析一次并保存正文偏移和声明长度，后续只等待正文补齐，不重复扫描已收到的 body。

## Codex hooks

`CodexHookInstaller` 把 3 种 command hooks 合并到 Codex home 的 `hooks.json`，默认目录为 `~/.codex/`；设置 `CODEX_HOME` 时使用该目录。安装时清除旧版 PetX / Aegis hook（包含旧有的 `SubagentStop` 命令），再加入当前 3 个；其他条目保留，并在修改前备份。

Codex CLI `0.177.4` 定义 14 种 hook 事件：`PreModelRequest`、`PostModelRequest`、`PreToolUse`、`PermissionRequest`、`PostToolUse`、`PreCompact`、`PostCompact`、`SessionStart`、`SessionEnd`、`UserPromptSubmit`、`SubagentStart`、`SubagentStop`、`Stop`、`Interrupt`。Aegis 只注册需要的三种。完整事件名见 [Codex 0.177.4 HookEventName schema](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-protocol/schema/typescript/v2/HookEventName.ts)。

各事件用途、matcher 和执行规则见[完整 hook 清单](codex-hooks.md)。

`pet-hook.zsh` 读取标准输入 JSON 并转发到本地接收器。端口与 token 保存在权限为 `0600` 的 curl 配置中，token 不放入命令行参数。

| Codex hook | Aegis 行为 |
| --- | --- |
| `PreModelRequest` | 记录当前请求的重试进展，失败候选在重试期间暂存 |
| `PostModelRequest` | 暂存主线程 sampling 请求失败，`Stop` 后仅将最后一次未解决的失败写入历史并通知；子代理结果忽略 |
| `Stop` | 本轮有未解决的模型失败时只记录最终错误，其余情况保存完成记录并发送完成通知 |

### 模型请求事件边界

Codex command hooks 提供 `PreModelRequest` 和 `PostModelRequest`。后者携带 `status`（`completed`、`failed`、`cancelled`）、`error`、`request_id`、`attempt_number`、`kind` 和可选的子代理身份字段，可观察单次模型请求 attempt 的结果。Aegis 将主线程请求按 `thread_id` 关联会话；携带子代理身份的请求结果直接忽略。主线程失败结果先独立暂存，重试期间不建立错误提醒或写入错误历史。`Stop`（或已接收的 `SessionEnd`）确认结束后，仅将最后一次尚未解决的失败写入错误历史并发送系统通知。同一请求重试成功或取消时清除候选失败。若结束事件缺失，沿用已有的 90 秒无活动超时收尾；存在活跃模型请求时继续等待，不将上一轮失败提前推送。用户点击系统通知或左键点击菜单栏图标查看「消息记录」后确认提醒。单次 attempt 失败不证明整个 assistant turn 最终失败。对应的 CLI 实现见 [model_request.rs](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/hooks/src/events/model_request.rs)。

`attempt_number` 可用于显示请求重试进展，但单次 `status=failed` 只表示该次 attempt 失败，不足以判断整个 assistant turn 最终失败。

`SubagentStop` 不再注册，以减少子代理结束时的 shell / curl 调用。解码器仍兼容旧版投递的事件，只移除活跃子代理，不分析最终消息，也不建立错误提醒或历史记录；下一次启动安装 hooks 时会清理 Aegis 的旧命令，保留第三方条目。

## 状态、错误与完成确认

`SessionMachine` 是时间由调用方传入的值类型；`StateStore` 是 actor，每个会话维护状态和待确认错误，再聚合为 `PetSnapshot`。新错误和完成记录还会沿独立事件流发布，避免快照合并时漏掉消息展示。消息通过系统通知、邮件和菜单栏通知计数提示。

会话集合未改变时，状态仓库只替换发生展示变化的会话快照，复用既有顺序和各状态的主会话缓存。重复事件只更新必要的去重数据，不重新构建整份展示快照。唤醒调度取各会话 deadline 和防抖结束时间的最早值，目标时间未变时复用已有等待任务；没有期限时不保持周期任务。

没有收到 `SessionEnd` 的会话，在进入 idle 后连续 30 分钟无新活动时回收其状态、去重集合和最近事件；后续收到事件可重新创建该会话。待确认错误、等待输入或审批的会话不按此期限回收，持久化错误历史也不受影响。`StateRules.idleRemoveAfter` 控制该保留期。

错误提醒保存在内存中，应用退出后不保留。新错误替换同一会话旧提醒；确认时通过 `sessionID + errorID` 匹配，迟到的旧确认不能清除新提醒。

### 错误确认

hooks-only runtime 不产生通用的 `.errorObserved` 事件；仅主线程的 `PostModelRequest(status=failed)` 为失败 attempt 建立待确认提醒。子代理请求结果、`SubagentStop` 的失败字段以及标记为 `Subagent` 的补充错误均不会建立提醒或新增历史记录，也不会覆盖主代理错误；既有持久化历史不会自动删除。同一轮请求的重试失败先暂存，`Stop` 或超时收尾时只记录并通知最后一次未解决的失败。用户点击错误通知或左键点击菜单栏图标查看记录后确认对应提醒。`Stop` 产生完成通知，不会确认错误。

左键点击菜单栏图标会在图标下方打开「消息记录」，并确认当前聚焦的错误提醒。右键或 Control 左键打开包含通知测试、邮件开关与配置、退出命令的菜单。选择错误或完成系统通知会在菜单栏下方打开同一列表，并处理对应的通知提醒。列表按时间倒序显示错误和任务完成记录，每条都带项目名和时间。确认提醒后仍可查看记录。逐条删除或点击「清空全部」时，面板分别收集两类记录的 ID，只删除点击时选中的记录并移除对应提醒。操作期间收到的新消息会保留。

`AppController` 在启动时创建菜单栏入口，启动事件监听并连接消息记录与系统通知的交互。`ChatGPTAvatar` 和 `SimplePetRenderer` 保留给离屏预览导出使用。

新的主代理错误和 `Stop` 完成通知进入 macOS Notification Center。首条通知准备投递时才请求系统 alert 权限。前台通知同时请求横幅和通知中心列表展示。点击错误通知会在菜单栏图标下方打开「消息记录」，并按 `sessionID + errorID` 确认对应错误；点击完成通知会打开同一列表，并移除对应完成通知。菜单栏图标旁的数字跟随 Notification Center 当前已送达通知数更新。消息历史保留已确认记录。

### 邮件推送

邮件推送默认关闭。右键或 Control 左键菜单可以开启或关闭邮件推送，也可以打开配置窗口。邮件发送使用 QQ SMTP。默认配置使用 `smtp.qq.com:465` 和 SSL，默认发件地址与收件地址均为 `1509693283@qq.com`。配置窗口可以修改发件与收件地址，并输入 QQ 授权码。授权码只写入 macOS 钥匙串，普通配置写入 `~/Library/Application Support/ClaudePet/email-settings.json`，文件权限为 `0600`。

错误邮件包含项目、工作目录、会话、发生时间和完整错误详情。完成邮件包含项目、完成时间和状态。`EmailPushCoordinator` 按队列串行执行，并按消息 ID 对已发送和进行中的消息去重。邮件发送状态或失败不会阻塞、替代或改变 macOS 系统通知，两个通道独立运行。

「消息记录」的 SwiftUI host 和 model 在打开时创建，关闭后释放。隐藏期间只保留来源记录，显示期间合并排序并复用时间和摘要缓存。

`StateStore` 在处理事件时将错误写入 `errors.json`，将完成记录写入 `completions.json`。两个文件都位于 `~/Library/Application Support/ClaudePet/`，文件权限为 `0600`，目录权限为 `0700`。启动时读取两类记录，旧版保存的错误可直接加载。完成记录从新版首次运行时开始积累。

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
│   ├── App/      AppController、EventListeningCoordinator、菜单栏入口与通知
│   ├── Email/    SMTP 邮件发送、QQ 授权码钥匙串和邮件配置窗口
│   ├── Panels/   消息记录面板、旧版会话与设置界面组件
│   ├── Render/   离屏预览使用的 SimplePetRenderer 与头像图形
│   └── Window/   旧版预览窗口与位置组件
└── PetX/main.swift
Tests/
├── PetCoreTests/ Codex payload、HTTP、生命周期、状态与错误管线
└── PetUITests/   协调器 fake、完成确认、错误身份、菜单栏与消息列表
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

核心测试使用临时输入和隔离端口；receiver 生命周期测试可控地投递 listener 状态，覆盖启动中停止、取消、迟到状态与重启。协议测试覆盖 Codex 身份、malformed payload、模型 request attempt 去重和 hook 安装合并。协调器测试用 fake 验证配置、绑定、hook、提示顺序及 shutdown。展示测试覆盖空记录、单条与多条错误、多条完成、混合记录、通知点击身份、清空记录和菜单栏交互。

`PetX --snapshot <dir>` 使用离屏 renderer 导出不同状态下的静态图标预览，以及浅色和深色「消息记录」混合列表与空状态。
