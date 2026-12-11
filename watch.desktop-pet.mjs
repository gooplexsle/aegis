// Node-only best-effort delivery. Configuration discovery and in-flight HTTP
// work belong here, separate from both retry association and JSONL persistence.
import { readFile } from "node:fs/promises"
import { join, resolve } from "node:path"
import { homedir } from "node:os"

const MAX_PENDING_PET_DELIVERIES = 32
const PET_REQUEST_TIMEOUT_MS = 900
const PET_EVENT_TYPES = new Set(["request.error", "request.retry", "provider.retry"])
const petDeliveries = new Set()

export function petConfigPath(options) {
  const requested = options.desktopPetConfigFile || join(homedir(), "Library", "Application Support", "ClaudePet", "config.json")
  const expanded = requested === "~" ? homedir()
    : requested.startsWith("~/") ? join(homedir(), requested.slice(2))
      : requested
  return resolve(expanded)
}

function validPetPort(value) {
  const port = Number(value)
  return Number.isInteger(port) && port >= 1 && port <= 65535 ? port : null
}

// All exports receive normalized options from the hooks entrypoint; no I/O
// helper reinterprets raw plugin settings.
export async function desktopPetTarget(options) {
  if (!options.enabled || !options.desktopPetEnabled) return null

  if (options.desktopPetPort && options.desktopPetToken.trim()) {
    return { port: options.desktopPetPort, token: options.desktopPetToken }
  }

  try {
    const config = JSON.parse(await readFile(petConfigPath(options), "utf8"))
    const port = validPetPort(config?.port)
    const token = typeof config?.token === "string" ? config.token : ""
    if (!port || !token.trim()) return null
    return { port, token }
  } catch {
    return null
  }
}

async function postToDesktopPet(envelope, options) {
  if (!PET_EVENT_TYPES.has(envelope?.type)) return
  const target = await desktopPetTarget(options)
  if (!target || typeof fetch !== "function") return

  const body = JSON.stringify(envelope)
  const controller = new AbortController()
  const timeout = setTimeout(() => controller.abort(), PET_REQUEST_TIMEOUT_MS)
  timeout?.unref?.()
  try {
    const response = await fetch(`http://127.0.0.1:${target.port}/event`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Content-Length": String(Buffer.byteLength(body)),
        "X-Pet-Token": target.token,
        "X-Pet-Agent": "magpie",
      },
      body,
      signal: controller.signal,
    })
    if (response.body) await response.body.cancel().catch(() => {})
  } catch {
    // The local feed remains authoritative; desktop pet delivery is best effort.
  } finally {
    clearTimeout(timeout)
  }
}

export function deliverDesktopPet(envelope, options) {
  if (!options.enabled || !options.desktopPetEnabled || petDeliveries.size >= MAX_PENDING_PET_DELIVERIES) return
  const task = postToDesktopPet(envelope, options).catch(() => {})
  petDeliveries.add(task)
  task.then(() => petDeliveries.delete(task), () => petDeliveries.delete(task))
}

export async function settlePetDeliveries() {
  while (petDeliveries.size) await Promise.allSettled([...petDeliveries])
}
