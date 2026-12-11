import { eventId, identity, projectName } from "./watch.shared.mjs"

const PREFIX = "MAGPIE_GATEWAY_EVENT "
// Match Magpie's Subagent purpose aliases (internal/usage/purpose.go).
const SUBAGENT_USAGE_KINDS = new Set(["collab_spawn", "thread_spawn", "agent_job"])

function allowed(agent, options) {
  if (options?.enabled === false) return false
  const agents = Array.isArray(options?.agents) ? options.agents.map(String) : []
  return !agents.length || agents.includes(String(agent ?? ""))
}

function writeEvent(event) {
  const envelope = {
    schema: "magpie.gateway-event.v1",
    id: eventId(),
    time: new Date().toISOString(),
    ...event,
  }
  console.log(`${PREFIX}${JSON.stringify(envelope)}`)
}

export function onProvider(body, ctx) {
  if (!allowed(ctx?.agent, ctx?.options)) return undefined
  ctx.state ??= {}
  ctx.state.gatewayEventsProviderAttempts = (ctx.state.gatewayEventsProviderAttempts ?? 0) + 1
  const attempt = ctx.state.gatewayEventsProviderAttempts
  if (attempt > 1) {
    const requestIdentity = identity(body, ctx)
    writeEvent({
      type: "provider.retry",
      attempt,
      agent: String(ctx?.agent ?? ""),
      model: String(ctx?.model ?? ""),
      protocol: String(ctx?.protocol ?? ""),
      ...(requestIdentity ? { conversation: requestIdentity.conversation } : {}),
      project: projectName(ctx?.cwd),
      provider: {
        id: String(ctx?.provider?.id ?? ""),
        name: String(ctx?.provider?.name ?? ""),
        model: String(ctx?.provider?.model ?? ""),
      },
    })
  }
  return undefined
}

export function onUsage(row, options) {
  if (!allowed(row?.agent, options)) return
  if (SUBAGENT_USAGE_KINDS.has(row?.kind)) return
  const tries = Number(row?.tries ?? 0)
  const status = Number(row?.status ?? 0)
  const errType = String(row?.errType ?? "")
  if (tries <= 1 && status < 400 && !errType) return
  writeEvent({
    type: "gateway.request_summary",
    agent: String(row?.agent ?? ""),
    provider: String(row?.provider ?? ""),
    model: String(row?.model ?? ""),
    tries,
    status: row?.status ?? null,
    errorType: errType,
    durationMs: Number(row?.ms ?? 0),
  })
}
