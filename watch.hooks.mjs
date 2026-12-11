import { randomUUID } from "node:crypto"
import { identity, isObject, projectName } from "./watch.shared.mjs"
import { appendEvent, eventFile, eventLogSettled, resetEventLog } from "./watch.event-log.mjs"
import { deliverDesktopPet, desktopPetTarget, petConfigPath, settlePetDeliveries } from "./watch.desktop-pet.mjs"

// Preserve the helper exports used by local consumers while keeping the
// implementation in the runtime-neutral shared module.
export { identity, projectName }

const MAX_TURNS = 500
const STALE_MS = 24 * 60 * 60 * 1000
const turns = new Map()

const clamp = (value, min, max, fallback) => {
  const n = Number(value)
  return Number.isFinite(n) ? Math.max(min, Math.min(max, n)) : fallback
}

function optionsOf(raw) {
  const o = raw && typeof raw === "object" ? raw : {}
  const petPort = Number(o.desktopPetPort)
  return {
    enabled: o.enabled !== false,
    eventFile: typeof o.eventFile === "string" ? o.eventFile.trim() : "",
    agents: Array.isArray(o.agents) ? o.agents.map(String) : [],
    includeRemote: o.includeRemote === true,
    retryWindowSeconds: clamp(o.retryWindowSeconds, 30, 3600, 900),
    maxErrorLength: clamp(o.maxErrorLength, 80, 4000, 1000),
    desktopPetEnabled: o.desktopPetEnabled !== false,
    desktopPetConfigFile: typeof o.desktopPetConfigFile === "string" ? o.desktopPetConfigFile.trim() : "",
    desktopPetPort: Number.isInteger(petPort) && petPort >= 1 && petPort <= 65535 ? petPort : null,
    desktopPetToken: typeof o.desktopPetToken === "string" ? o.desktopPetToken : "",
  }
}

function eligible(ctx, options) {
  if (!options.enabled) return false
  // Magpie derives this per-request flag from the client's subagent header.
  // Do not infer it from session/agent IDs, which main and child can share.
  if (ctx?.kind === "subagent") return false
  if (options.agents.length && !options.agents.includes(String(ctx?.agent ?? ""))) return false
  if (!options.includeRemote && ctx?.origin && ctx.origin !== "local") return false
  return true
}

function safeErrorText(value, limit) {
  const text = String(value ?? "")
    .replace(/\bBearer\s+[^\s,;]+/gi, "Bearer [redacted]")
    .replace(/\b(sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9_]{12,})\b/g, "[redacted]")
    .replace(/[\r\n\t]+/g, " ")
    .replace(/\s{2,}/g, " ")
    .trim()
  return text.length > limit ? `${text.slice(0, limit)}…` : text
}

function errorDetails(reply, ctx, options) {
  let error = null
  const detailsAvailable = typeof reply?.error === "string"
    ? reply.error.trim().length > 0
    : isObject(reply?.error) && ["message", "detail", "code", "type"]
      .some((field) => reply.error[field] != null && String(reply.error[field]).trim().length > 0)
  if (isObject(reply) && isObject(reply.error)) {
    error = reply.error
  } else if (isObject(reply) && typeof reply.error === "string") {
    error = { message: reply.error }
  } else if (ctx?.protocol === "anthropic" && reply?.type === "error") {
    error = isObject(reply.error) ? reply.error : { message: "Anthropic API returned an error" }
  } else if (ctx?.protocol === "responses" && ["failed", "incomplete"].includes(reply?.status)) {
    error = isObject(reply.error) ? reply.error : { message: `Responses API status: ${reply.status}` }
  }

  if (!error && ctx?.success !== false) return null
  const source = error ?? {}
  const message = source.message ?? source.detail ?? source.code ?? "Gateway request failed or stream was incomplete"
  return {
    message: safeErrorText(message, options.maxErrorLength),
    detailsAvailable,
    ...(source.type != null ? { type: safeErrorText(source.type, 120) } : {}),
    ...(source.code != null ? { code: safeErrorText(source.code, 160) } : {}),
    ...(reply?.status != null ? { responseStatus: safeErrorText(reply.status, 80) } : {}),
  }
}

function emit(event, options) {
  const envelope = { schema: "magpie.gateway-event.v1", id: randomUUID(), ...event }
  const written = appendEvent(envelope, options)
  deliverDesktopPet(envelope, options)
  return written
}

// Preserve the raw-options public helper while internal delivery uses the
// normalized configuration already owned by each hook callback.
export function notifyDesktopPet(envelope, rawOptions) {
  deliverDesktopPet(envelope, optionsOf(rawOptions))
}

function prune(now) {
  for (const [key, state] of turns) {
    if (now - state.updatedAt > STALE_MS) {
      turns.delete(key)
    }
  }
  while (turns.size > MAX_TURNS) {
    const [key] = turns.entries().next().value ?? []
    turns.delete(key)
  }
}

function baseEvent(type, ctx, id, extra = {}) {
  return {
    type,
    time: new Date().toISOString(),
    conversation: id.conversation,
    agent: String(ctx?.agent ?? ""),
    model: String(ctx?.model ?? ""),
    protocol: String(ctx?.protocol ?? ""),
    project: projectName(ctx?.cwd),
    ...extra,
  }
}

export async function onRequest(body, ctx) {
  const options = optionsOf(ctx?.options)
  if (!eligible(ctx, options)) return undefined
  const id = identity(body, ctx)
  if (!id) return undefined

  const now = Date.now()
  prune(now)
  let state = turns.get(id.key)
  if (state && now - state.updatedAt > options.retryWindowSeconds * 1000) {
    turns.delete(id.key)
    state = null
  }

  if (state?.error && state.promptHash !== id.promptHash) {
    turns.delete(id.key)
    state = null
  } else if (state?.error && state.promptHash === id.promptHash) {
    state.retryCount += 1
    state.updatedAt = now
    await emit(baseEvent("request.retry", ctx, id, {
      retryCount: state.retryCount,
      previousError: state.error,
      previousErrorReported: true,
    }), options)
  }

  ctx.state ??= {}
  ctx.state.gatewayEvents = { key: id.key, identity: id, options }
  if (state) state.updatedAt = now
  return undefined
}

export async function onResponse(reply, ctx) {
  const info = ctx?.state?.gatewayEvents
  const options = optionsOf(ctx?.options)
  if (!info || !eligible(ctx, options)) return

  const error = errorDetails(reply, ctx, options)
  if (!error) {
    turns.delete(info.key)
    return
  }

  const prior = turns.get(info.key)
  const state = {
    identity: info.identity,
    promptHash: info.identity.promptHash,
    error,
    retryCount: prior?.retryCount ?? 0,
    updatedAt: Date.now(),
  }
  turns.set(info.key, state)
  await emit(baseEvent("request.error", ctx, state.identity, {
    error: state.error,
    retryCount: state.retryCount,
    reason: "response_failed",
  }), options)
  prune(Date.now())
}

export const _internal = {
  optionsOf,
  identity,
  errorDetails,
  eventFile,
  petConfigPath: (rawOptions) => petConfigPath(optionsOf(rawOptions)),
  desktopPetTarget: (rawOptions) => desktopPetTarget(optionsOf(rawOptions)),
  settled: eventLogSettled,
  deliveriesSettled: settlePetDeliveries,
  reset() {
    turns.clear()
    resetEventLog()
  },
}
