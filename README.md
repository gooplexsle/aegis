# Aegis

Aegis is a macOS menu bar app for Codex messages. The menu bar icon shows the number of notifications currently delivered to Notification Center.

Left-click the menu bar icon to open **消息记录** beneath it. The panel lists errors and completed turns together, newest first. Delete individual records or click **清空全部** to clear the list across sessions and dismiss the corresponding reminders. Messages received after the click stay in the list. Right-click or Control-click the menu bar icon to open the notification test, email settings and quit menu.

New main-agent errors and completed turns are delivered through macOS notifications. When a notification contains a Ghostty surface ID, selecting it brings that terminal to the front. Ghostty's `macos-applescript` setting must be enabled, which it is by default. macOS may ask for permission the first time Aegis controls Ghostty. If the notification has no usable Ghostty surface ID, selecting it opens the **消息记录** panel beneath the menu bar icon. If several model attempts fail before one turn ends, Aegis records and notifies only the last unresolved failure. Aegis asks for notification permission when the first notification is ready. Both types of records remain available after restarting Aegis.

Email delivery is off by default and can be enabled or disabled from the right-click menu. The default QQ SMTP configuration uses `smtp.qq.com:465` with SSL. The default sender and recipient are both `1509693283@qq.com`. The email settings window lets you change the sender and recipient addresses and enter a QQ authorization code. The authorization code is stored only in the macOS Keychain. Other email settings are saved in `~/Library/Application Support/ClaudePet/email-settings.json` with `0600` permissions.

Error emails include the project, working directory, session, timestamp and complete error details. Completion emails include the project, completion time and status. Email delivery is serialized and deduplicated by message ID, so the same message is sent at most once and email work does not change the independent macOS notification flow.

The vector mark is the OpenAI Blossom from the [official OpenAI brand assets](https://openai.com/brand/). The mark belongs to OpenAI.

## Build and run

Requires macOS 13 or later and Swift 5.9 or later.

```sh
cd agent-desktop-pet
swift test
./scripts/bundle.sh
open dist/Aegis.app
```

On launch, Aegis starts a loopback-only event receiver and installs three command hooks in `~/.codex/hooks.json`: `PreModelRequest`, `PostModelRequest`, and `Stop`. If `CODEX_HOME` is set, it uses that directory instead. Installation merges Aegis's hooks with existing entries and backs up the previous file; obsolete PetX/Aegis hooks are removed while other Codex entries are preserved.

Keep Aegis running while using Codex so hook events can reach the app. Hook delivery is best-effort; hooks do not replay events missed while Aegis is stopped.

## Events and limits

Aegis uses these native Codex hooks to create error reminders:

| Hook | Aegis behavior |
| --- | --- |
| `PreModelRequest` | Records the next attempt when Codex retries |
| `PostModelRequest` | Tracks main-thread sampling attempts; system alerts use the last failed attempt after the turn stops |
| `Stop` | Finalizes an unresolved model failure or shows a completion notification for the assistant turn |

Codex CLI `0.177.4` defines 14 hook events: `PreModelRequest`, `PostModelRequest`, `PreToolUse`, `PermissionRequest`, `PostToolUse`, `PreCompact`, `PostCompact`, `SessionStart`, `SessionEnd`, `UserPromptSubmit`, `SubagentStart`, `SubagentStop`, `Stop`, and `Interrupt`. Aegis installs the three events it uses. The complete list is in the [Codex 0.177.4 hook schema](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-protocol/schema/typescript/v2/HookEventName.ts).

See [the Chinese Codex hooks reference](agent-desktop-pet/docs/codex-hooks.md) for what each event does and its matcher and runtime limits.

`PostModelRequest` carries `request_id`, `attempt_number`, `status` (`completed`, `failed`, or `cancelled`), and an error field. Aegis tracks sampling requests on the main Codex thread, using `thread_id` for session identity. Failed attempts are held until `Stop` confirms the turn has ended. Only the latest unresolved failure enters error history and triggers a system notification. A successful or cancelled retry clears the provisional failure. If the turn-end hook is missed, an unresolved failure is finalized after the existing 90-second inactivity timeout, provided no model request is active. See the Codex [`model_request.rs` hook definition](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/hooks/src/events/model_request.rs).

`SubagentStop` has no structured success or failure field. Aegis uses text markers in the final message as a heuristic; this can miss failures or match quoted error text. `Stop` marks the assistant turn ending; it does not carry a reliable turn success result. Hooks also do not provide a complete stream of generated text.

Aegis receives hook payloads over an authenticated HTTP endpoint bound to IPv4 loopback. The hook script and private curl configuration are managed by the app; no Magpie plugin or gateway listener is involved.

## Project layout

- `agent-desktop-pet/Sources/PetCore/Hooks` installs Codex hooks and generates the local hook script.
- `agent-desktop-pet/Sources/PetCore/Ingest` receives local events and decodes Codex payloads.
- `agent-desktop-pet/Sources/PetCore/State` maps events to session state and message records.
- `agent-desktop-pet/Sources/PetCore/State/StateStore.swift` saves errors and completed turns in `errors.json` and `completions.json` under `~/Library/Application Support/ClaudePet/`.
- `agent-desktop-pet/Sources/PetUI` manages the menu bar entry, notification count and email delivery, sends macOS notifications and presents **消息记录**. Renderer components support off-screen previews.

Run the Swift tests from `agent-desktop-pet` with `swift test`.
