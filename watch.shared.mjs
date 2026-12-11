// Runtime-neutral helpers shared by asynchronous hooks and the synchronous
// gateway middleware. Keep this module free of Node built-in imports: Magpie's
// middleware host bundles sibling files but does not expose node:* modules.

export const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value)

function textParts(content) {
  if (typeof content === "string") return [content]
  if (!Array.isArray(content)) return []
  return content.flatMap((part) => {
    if (typeof part === "string") return [part]
    if (!isObject(part) || typeof part.text !== "string") return []
    if (part.type === "tool_result" || part.type === "functionResponse") return []
    return [part.text]
  })
}

function userMessages(body, protocol) {
  if (!isObject(body)) return []
  if (protocol === "responses") {
    if (typeof body.input === "string") return [body.input]
    if (!Array.isArray(body.input)) return []
    return body.input
      .filter((item) => isObject(item) && (item.type == null || item.type === "message") && item.role === "user")
      .flatMap((item) => textParts(item.content))
  }
  if (protocol === "gemini") {
    if (!Array.isArray(body.contents)) return []
    return body.contents
      .filter((item) => isObject(item) && (item.role == null || item.role === "user"))
      .flatMap((item) => textParts(item.parts))
  }
  if (!Array.isArray(body.messages)) return []
  return body.messages
    .filter((item) => isObject(item) && item.role === "user")
    .flatMap((item) => textParts(item.content))
}

function hash(value) {
  let h = 0x811c9dc5
  for (let i = 0; i < value.length; i++) h = Math.imul(h ^ value.charCodeAt(i), 0x01000193)
  return (h >>> 0).toString(36)
}

export function identity(body, ctx) {
  const agent = String(ctx?.agent ?? "")
  const cwd = String(ctx?.cwd ?? "")
  const session = String(ctx?.session ?? "")
  const protocol = String(ctx?.protocol ?? "chat")
  const messages = userMessages(body, protocol)
  const first = messages.find((message) => message.trim()) ?? ""
  const latest = [...messages].reverse().find((message) => message.trim()) ?? ""
  if (!first || !latest) return null

  const thread = protocol === "responses" && typeof body?.client_metadata?.thread_id === "string"
    ? body.client_metadata.thread_id
    : ""
  const base = session ? `s:${session}` : `a:${agent}|${cwd}`
  const conversation = thread ? `t:${thread}` : `f:${hash(first)}`
  return {
    key: `${base}|${conversation}`,
    promptHash: hash(latest),
    conversation: hash(`${base}|${conversation}`),
  }
}

export function projectName(cwd) {
  const clean = String(cwd ?? "").replace(/[\\/]+$/, "")
  return clean ? clean.slice(Math.max(clean.lastIndexOf("/"), clean.lastIndexOf("\\")) + 1) : ""
}

/** Generate an event id without relying on Node's `crypto` module. */
export function eventId() {
  const uuid = globalThis.crypto?.randomUUID?.()
  if (uuid) return uuid
  return `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}-${Math.random().toString(36).slice(2)}`
}

