# Aegis

Aegis is a floating macOS app with a 44 × 44 pt ChatGPT icon. It draws the official black Blossom knot and fills only the gaps inside its outline with white. Everything outside the knot is transparent, with no tile or border. Aegis does not add a menu bar icon.

Drag the icon near a screen edge to snap it there, or drag it back onto the desktop. The icon stays the same size in both positions. Hovering over the docked icon leaves it in place. Click the icon to open saved error history without moving it. Delete individual records or click **清空全部** to clear the entire list across sessions and dismiss the corresponding reminders. Errors received after the click stay in the list. Right-click the icon to quit Aegis.

When Codex reports a new error, Aegis makes room for a bubble even if the icon is docked. The bubble shows the project name, whether the error came from the main agent or a subagent, and a short error summary. An error stays visible through retries and successful responses until you click the bubble or icon to view its history. Viewing acknowledges the reminder while keeping its history record.

Each completed Codex turn also shows a notification. Completion notifications queue across sessions and remain visible until clicked.

The vector mark is the OpenAI Blossom from the [official OpenAI brand assets](https://openai.com/brand/). The mark belongs to OpenAI.

## Build and run

Requires macOS 13 or later and Swift 5.9 or later.

```sh
cd agent-desktop-pet
swift test
./scripts/bundle.sh
open dist/Aegis.app
```

On launch, Aegis starts a loopback-only event receiver and installs four command hooks in `~/.codex/hooks.json`: `PreModelRequest`, `PostModelRequest`, `SubagentStop`, and `Stop`. If `CODEX_HOME` is set, it uses that directory instead. Installation merges Aegis's hooks with existing entries and backs up the previous file; obsolete PetX/Aegis hooks are removed while other Codex entries are preserved.

Keep Aegis running while using Codex so hook events can reach the desktop pet. Hook delivery is best-effort; hooks do not replay events missed while Aegis is stopped.

## Events and limits

Aegis uses these native Codex hooks to create error reminders:

| Hook | Aegis behavior |
| --- | --- |
| `PreModelRequest` | Records the next attempt when Codex retries |
| `PostModelRequest` | Alerts when a main thread sampling attempt fails; the alert stays until viewed |
| `SubagentStop` | Heuristically alerts when the final message explicitly reports failure |
| `Stop` | Shows a completion notification for the assistant turn |

Codex CLI `0.177.4` defines 14 hook events: `PreModelRequest`, `PostModelRequest`, `PreToolUse`, `PermissionRequest`, `PostToolUse`, `PreCompact`, `PostCompact`, `SessionStart`, `SessionEnd`, `UserPromptSubmit`, `SubagentStart`, `SubagentStop`, `Stop`, and `Interrupt`. Aegis installs the four events it uses. The complete list is in the [Codex 0.177.4 hook schema](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/app-server-protocol/schema/typescript/v2/HookEventName.ts).

See [the Chinese Codex hooks reference](agent-desktop-pet/docs/codex-hooks.md) for what each event does and its matcher and runtime limits.

`PostModelRequest` carries `request_id`, `attempt_number`, `status` (`completed`, `failed`, or `cancelled`), and an error field. Aegis tracks sampling requests on the main Codex thread, using `thread_id` for session identity. A failed attempt stays pending even if a later attempt succeeds; one failed attempt does not prove the whole assistant turn failed. See the Codex [`model_request.rs` hook definition](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/hooks/src/events/model_request.rs).

`SubagentStop` has no structured success or failure field. Aegis uses text markers in the final message as a heuristic; this can miss failures or match quoted error text. `Stop` marks the assistant turn ending; it does not carry a reliable turn success result. Hooks also do not provide a complete stream of generated text.

Aegis receives hook payloads over an authenticated HTTP endpoint bound to IPv4 loopback. The hook script and private curl configuration are managed by the app; no Magpie plugin or gateway listener is involved.

## Project layout

- `agent-desktop-pet/Sources/PetCore/Hooks` installs Codex hooks and generates the local hook script.
- `agent-desktop-pet/Sources/PetCore/Ingest` receives local events and decodes Codex payloads.
- `agent-desktop-pet/Sources/PetCore/State` maps events to session and pet state.
- `agent-desktop-pet/Sources/PetCore/State/StateStore.swift` saves the error history in `~/Library/Application Support/ClaudePet/errors.json`.
- `agent-desktop-pet/Sources/PetUI` draws the ChatGPT icon and error bubble, presents the error history and handles edge docking.

Run the Swift tests from `agent-desktop-pet` with `swift test`.
