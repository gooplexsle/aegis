# Magpie Gateway Events

A local event feed and desktop-pet notifier for API errors, client retries, and Magpie provider failover. It uses Magpie's asynchronous gateway hooks and gateway middleware, and can POST events to the local Agent Desktop Pet receiver. It does not connect to an external push service.

## Install

From this directory:

```sh
magpie plugin add .
```

The hook writes JSON Lines to `~/.config/magpie/gateway-events.jsonl` by default. Override the path and filters in Plugins or with:

```sh
magpie plugin options magpie-gateway-events '{"eventFile":"/tmp/magpie-events.jsonl","retryWindowSeconds":900}'
```

Read the feed with `tail -F ~/.config/magpie/gateway-events.jsonl` (the extension is `.jsonl`, including the final `l`). Each line is an independent JSON event with schema `magpie.gateway-event.v1`.

When Agent Desktop Pet is running, the asynchronous hooks automatically read its `port` and `token` from `~/Library/Application Support/ClaudePet/config.json` and send `request.error` and `request.retry` events to `http://127.0.0.1:<port>/event`. No hook URL or external push service is needed. Disable delivery with `desktopPetEnabled:false`; the JSONL event feed remains enabled. The POST uses `X-Pet-Token`, `X-Pet-Agent: magpie`, and the same `magpie.gateway-event.v1` JSON envelope as the JSONL record for hook events. The receiver should accept HTTP 204 as success.

The desktop-pet POST is authenticated and restricted to IPv4 loopback. The plugin does not accept or send to a configurable host. Each request has a 900 ms timeout and is best-effort: a stopped pet, missing/invalid config, or failed POST does not block the gateway or disable local event logging. Only the `port` and `token` fields are read from the pet config; secrets are not logged. The synchronous middleware cannot use the Node file/config helper and is kept independent so it loads in Magpie's restricted middleware host. Its `provider.retry` event is written to Magpie's structured log only; it is not currently sent to the desktop pet or JSONL file.

To use a nonstandard config path, set `desktopPetConfigFile`. For a controlled setup without reading a config file, set both `desktopPetPort` and `desktopPetToken`. The normal setup needs no additional Magpie option because config discovery is automatic.

For a locally installed folder plugin, Magpie normally watches the declared hook files and rebuilds its plugin host when they change; the new host then loads the updated asynchronous hooks. Confirm the reload in Magpie's plugin status or log before testing. If an installed version does not detect the change, turn the plugin off and on manually as a fallback. Existing options are preserved.

## Events

- `request.retry`: the agent sent another request for the same conversation and latest user input after an API failure. The event includes the previous error and retry count.
- `request.error`: each failure observed by the asynchronous response hook, written immediately before that callback returns. A later retry or success keeps the original failure in the feed. A request failure is not a final failure of the whole Codex task.
- `provider.retry`: Magpie began a second or later provider attempt for one gateway request. This is written to Magpie's log with the prefix `MAGPIE_GATEWAY_EVENT `; the synchronous middleware currently does not push it to the desktop pet. It includes a hashed `conversation` when the middleware has enough request context and the project directory name when `cwd` is present; the full path is never sent.
- `gateway.request_summary`: the usage observer writes a completion summary to Magpie's log when a request used multiple tries or ended with a status/error type.

The JSONL feed reports client retries and request failures. The synchronous middleware does not write files; Magpie's own per-provider attempts and usage summaries are available as structured Magpie log lines. Those records include provider order and aggregate `tries`, but Magpie does not expose each failed provider response body to middleware. A desktop pet or another consumer can also read the JSONL file.

Subagent failures and retries are excluded from the JSONL feed and desktop-pet notifications. The asynchronous hooks use Magpie's per-request `ctx.kind === "subagent"` flag, derived from Codex's `x-openai-subagent: collab_spawn` or Claude Code's `x-claude-code-agent-id` header. Main requests in the same session remain included; prompt text, tool history and ordinary agent/session IDs are never used to guess this flag. Clients that omit subagent identification cannot be distinguished. The usage observer also skips Magpie's Subagent purpose kinds: `collab_spawn`, `thread_spawn` and `agent_job`. The synchronous provider middleware currently receives no subagent flag, so `provider.retry` may still appear in Magpie's diagnostic log; it never enters the JSONL feed or desktop-pet notifications.

Each immediate failure has `reason: "response_failed"`. `error.detailsAvailable` is `true` when Magpie passes a non-empty protocol error string or an error object with a non-empty `message`, `detail`, `code` or `type` field. These are the structured error details the SDK returned; they may consist only of a code or type and do not guarantee the provider's original wording. A failed or incomplete capture can instead arrive as `reply: null` with `success: false`; the event then has `error.detailsAvailable: false` and the generic message `Gateway request failed or stream was incomplete`. That generic message does not preserve an upstream error or Codex's displayed wording. The response hook is best-effort: requests that never reach Magpie, missed callbacks, and plugin shutdown cannot be recovered from this feed.

Events include the agent, model, protocol, project directory name, and a hashed conversation key. The `project` field is derived from the final directory name in Magpie's `cwd`; the full path is not written. If Magpie does not provide a usable working directory, `project` is an empty string, so a consumer should display a fallback such as “未知项目”. Events never include prompts, model replies, account names, gateway keys, or request headers. Error messages are truncated and common bearer/API key patterns are redacted.

## Options

```json
{
  "enabled": true,
  "eventFile": "",
  "agents": [],
  "includeRemote": false,
  "retryWindowSeconds": 900,
  "maxErrorLength": 1000,
  "desktopPetEnabled": true,
  "desktopPetConfigFile": "",
  "desktopPetPort": null,
  "desktopPetToken": ""
}
```

- `eventFile`: JSONL path. Empty uses `~/.config/magpie/gateway-events.jsonl`; `~` is expanded. The current file rotates at 10 MiB to `<path>.1`.
- `agents`: optional agent IDs such as `codex` or `claude`; empty includes all agents.
- `includeRemote`: include requests with a named gateway key or from another device. By default, known non-local requests are skipped.
- `failureHoldSeconds`: deprecated and ignored for compatibility with existing options. Every observed request failure is now written immediately, including when an older configuration still sets this to `60`.
- `retryWindowSeconds`: how long after an error to associate a matching request as a retry, from 30 to 3600 seconds.
- `maxErrorLength`: maximum error message length, from 80 to 4000 characters.
- `desktopPetEnabled`: controls direct local desktop-pet delivery; defaults to enabled, but nothing is sent unless a valid config or explicit port/token pair is available. It does not disable JSONL logging.
- `desktopPetConfigFile`: optional path to the pet's JSON config; empty uses `~/Library/Application Support/ClaudePet/config.json`.
- `desktopPetPort` and `desktopPetToken`: optional explicit receiver settings. Set both to override config-file discovery. Ports must be from 1 to 65535; the target host remains `127.0.0.1`.

## Development

The plugin has two entrypoints with deliberately different runtime requirements:

| Module | Responsibility | Runtime |
| --- | --- | --- |
| `watch.hooks.mjs` | Normalize options, filter requests, associate client retries, redact errors, and create one event envelope for both outputs | Asynchronous Node hooks |
| `watch.event-log.mjs` | Resolve the feed path, serialize writes, and rotate the file at 10 MiB | Node only |
| `watch.desktop-pet.mjs` | Discover the receiver, authenticate loopback POSTs, and bound pending delivery work and timeouts | Node only |
| `watch.gateway.mjs` | Record provider attempts and request summaries in Magpie's diagnostic log | Restricted synchronous middleware |
| `watch.shared.mjs` | Extract anonymous request identity and project names without Node imports | Both runtimes |

The request hooks create a `magpie.gateway-event.v1` envelope once. They await the JSONL sink and start desktop-pet delivery independently; both outputs use the same event ID. Each sink owns its I/O queue or pending requests. Internal sinks receive normalized options, while the hooks retain the existing public helper exports for local consumers. A failed append does not suppress HTTP delivery, and a failed or stalled POST does not delay the response hook's file write. Neither channel replays events after process shutdown.

The synchronous entrypoint imports only the runtime-neutral shared module. Keep Node transports out of its entire dependency graph. `package.json.files` includes every local dependency of both entrypoints so a published plugin has the same modules as the folder installation.

```sh
bun test
node --check watch.hooks.mjs
node --check watch.event-log.mjs
node --check watch.desktop-pet.mjs
```

Tests use temporary feeds and isolated loopback receivers. They cover event and retry behavior, subagent exclusion, independent delivery failures, actual 10 MiB rotation and concurrent write order, the middleware import graph, and published dependency completeness. They do not send test events to the running desktop pet.
