// Node-only JSONL sink. The hooks decide which events to emit; this module
// owns file paths, rotation, and ordering across concurrent hook callbacks.
import { appendFile, mkdir, rename, rm, stat } from "node:fs/promises"
import { dirname, join, resolve } from "node:path"
import { homedir } from "node:os"

const MAX_FILE_BYTES = 10 * 1024 * 1024
let writeQueue = Promise.resolve()

function defaultEventFile() {
  const configRoot = process.env.XDG_CONFIG_HOME || join(homedir(), ".config")
  return join(configRoot, "magpie", "gateway-events.jsonl")
}

export function eventFile(rawPath) {
  const requested = rawPath || defaultEventFile()
  const expanded = requested === "~" ? homedir()
    : requested.startsWith("~/") ? join(homedir(), requested.slice(2))
      : requested
  return resolve(expanded)
}

async function appendLine(file, line) {
  await mkdir(dirname(file), { recursive: true })
  try {
    const info = await stat(file)
    if (info.size + Buffer.byteLength(line) > MAX_FILE_BYTES) {
      const previous = `${file}.1`
      await rm(previous, { force: true })
      await rename(file, previous)
    }
  } catch (error) {
    if (error?.code !== "ENOENT") throw error
  }
  await appendFile(file, line, { mode: 0o600 })
}

// options has already been normalized by the hooks entrypoint. Returning this
// promise lets onRequest/onResponse await file output independently of HTTP.
export function appendEvent(envelope, options) {
  const file = eventFile(options.eventFile)
  const line = `${JSON.stringify(envelope)}\n`
  writeQueue = writeQueue
    .catch(() => {})
    .then(() => appendLine(file, line))
    .catch((error) => {
      console.error(`[magpie-gateway-events] failed to append event: ${error?.message ?? error}`)
    })
  return writeQueue
}

export const eventLogSettled = () => writeQueue

// Compatibility for the hook test harness; callers must settle pending writes
// before resetting, just as they did for the original entrypoint-owned queue.
export function resetEventLog() {
  writeQueue = Promise.resolve()
}
