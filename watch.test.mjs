import { afterEach, describe, expect, test } from "bun:test"
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises"
import { once } from "node:events"
import { createServer } from "node:http"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { _internal, onRequest, onResponse } from "./watch.hooks.mjs"
import { onProvider, onUsage } from "./watch.gateway.mjs"

let dir

afterEach(async () => {
  _internal.reset()
  await _internal.deliveriesSettled()
  if (dir) await rm(dir, { recursive: true, force: true })
  dir = undefined
})

async function setup(options = {}) {
  dir = await mkdtemp(join(tmpdir(), "magpie-events-"))
  return {
    ...options,
    desktopPetEnabled: options.desktopPetEnabled ?? false,
    eventFile: join(dir, "events.jsonl"),
  }
}

function context(options, overrides = {}) {
  return {
    protocol: "responses",
    model: "openai/gpt-test",
    agent: "codex",
    cwd: "/tmp/project",
    session: "session-1",
    origin: "local",
    success: false,
    options,
    state: {},
    ...overrides,
  }
}

function requestBody(text = "fix the build") {
  return {
    client_metadata: { thread_id: "thread-1" },
    input: [{ type: "message", role: "user", content: [{ type: "input_text", text }] }],
  }
}

async function events(options) {
  const content = await readFile(options.eventFile, "utf8").catch(() => "")
  return content.split("\n").filter(Boolean).map((line) => JSON.parse(line))
}

async function startPetServer(handler) {
  const server = createServer(handler)
  server.listen(0, "127.0.0.1")
  await once(server, "listening")
  return {
    port: server.address().port,
    close: () => new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve())),
  }
}

async function moduleGraph(entry) {
  const graph = new Map()
  const pending = [entry]
  const parser = new Bun.Transpiler({ loader: "js" })
  while (pending.length) {
    const file = pending.pop()
    if (graph.has(file.href)) continue
    const imports = parser.scanImports(await readFile(file, "utf8"))
    graph.set(file.href, imports)
    for (const dependency of imports) {
      if (dependency.path.startsWith(".")) pending.push(new URL(dependency.path, file))
    }
  }
  return graph
}

describe("gateway event hooks", () => {
  test("ignores identified subagent failures and retries without writing or posting events", async () => {
    const received = []
    const pet = await startPetServer((request, response) => {
      received.push(request.url)
      request.resume()
      response.writeHead(204).end()
    })
    try {
      const options = await setup({ desktopPetEnabled: true, desktopPetPort: pet.port, desktopPetToken: "pet-test-token" })
      const child = context(options, { kind: "subagent" })
      await onRequest(requestBody(), child)
      await onResponse({ error: { message: "child failed" } }, child)
      const retry = context(options, { kind: "subagent" })
      await onRequest(requestBody(), retry)
      await onResponse(null, retry)
      await _internal.deliveriesSettled()

      expect(child.state).not.toHaveProperty("gatewayEvents")
      expect(retry.state).not.toHaveProperty("gatewayEvents")
      expect(await events(options)).toEqual([])
      expect(received).toEqual([])
    } finally {
      await pet.close()
    }
  })

  test("keeps main failures and retries in a session that also runs a subagent", async () => {
    const options = await setup()
    const main = context(options, { kind: "" })
    await onRequest(requestBody(), main)
    await onResponse({ error: { message: "main failed" } }, main)

    // Even a child sharing the same session/thread must not consume or emit
    // a main retry, and its failure must not replace the main's last error.
    const child = context(options, { kind: "subagent" })
    await onRequest(requestBody(), child)
    await onResponse({ error: { message: "child failed" } }, child)

    const retry = context(options, { kind: "" })
    await onRequest(requestBody(), retry)
    await onResponse(null, retry)
    const result = await events(options)
    expect(result.map((event) => event.type)).toEqual(["request.error", "request.retry", "request.error"])
    expect(result[1].retryCount).toBe(1)
    expect(result[1].previousError.message).toBe("main failed")
  })

  test.each([undefined, "", "review", "compaction"])("keeps kind=%s requests without inferring subagent status from IDs or text", async (kind) => {
    const options = await setup()
    const body = requestBody("Review the subagent error in this project")
    body.client_metadata.agent_id = "codex"
    body.client_metadata.agent_type = "codex"
    const ctx = context(options, { kind })
    await onRequest(body, ctx)
    await onResponse(null, ctx)

    expect((await events(options)).map((event) => event.type)).toEqual(["request.error"])
  })

  test("also checks subagent status before processing a failure response", async () => {
    const options = await setup()
    const ctx = context(options)
    await onRequest(requestBody(), ctx)
    await onResponse(null, { ...ctx, kind: "subagent" })

    expect(await events(options)).toEqual([])
  })

  test("writes a default-config failure before onResponse returns", async () => {
    const options = await setup()
    const first = context(options)
    await onRequest(requestBody(), first)
    await onResponse(null, first)

    const result = await events(options)
    expect(result.map((event) => event.type)).toEqual(["request.error"])
    expect(result[0].retryCount).toBe(0)
    expect(result[0].reason).toBe("response_failed")
    expect(result[0].error).toEqual({
      message: "Gateway request failed or stream was incomplete",
      detailsAvailable: false,
    })
    expect(result[0].project).toBe("project")
    expect(result[0]).not.toHaveProperty("cwd")
  })

  test("rotates the actual 10 MiB feed and preserves concurrent callback order", async () => {
    const options = await setup()
    const previousLine = `${JSON.stringify({ id: "before-rotation", padding: "x".repeat(10 * 1024 * 1024 - 100) })}\n`
    await writeFile(options.eventFile, previousLine)
    await writeFile(`${options.eventFile}.1`, "older rotation")
    const requests = Array.from({ length: 12 }, (_, index) => context(options, { session: `rotation-${index}` }))
    await Promise.all(requests.map((ctx) => onRequest(requestBody(), ctx)))
    await Promise.all(requests.map((ctx, index) => onResponse({ error: { message: `failure-${index}` } }, ctx)))
    await _internal.settled()

    expect(await readFile(`${options.eventFile}.1`, "utf8")).toBe(previousLine)
    const result = await events(options)
    expect(result.map((event) => event.error.message)).toEqual(requests.map((_, index) => `failure-${index}`))
    expect(new Set(result.map((event) => event.id)).size).toBe(requests.length)
  })

  test("leaves project empty when the gateway does not provide a working directory", async () => {
    const options = await setup()
    const ctx = context(options, { cwd: "" })
    await onRequest(requestBody(), ctx)
    await onResponse(null, ctx)

    const [event] = await events(options)
    expect(event.project).toBe("")
    expect(event).not.toHaveProperty("cwd")
  })

  test("keeps a failure when a matching retry succeeds on another model", async () => {
    const options = await setup()
    const first = context(options)
    await onRequest(requestBody(), first)
    await onResponse(null, first)

    const retry = context(options, { model: "openai/another-model" })
    await onRequest(requestBody(), retry)
    await onResponse({ status: "completed", output: [] }, { ...retry, success: true })

    const result = await events(options)
    expect(result.map((event) => event.type)).toEqual(["request.error", "request.retry"])
    expect(result[1].retryCount).toBe(1)
    expect(result[1].previousError.message).toContain("Gateway request failed")
    expect(result[1].previousErrorReported).toBe(true)
    expect(result[1].conversation).toBe(result[0].conversation)
    expect(result[0].model).toBe("openai/gpt-test")
    expect(result[1].model).toBe("openai/another-model")
  })

  test("keeps an immediate failure after a successful response", async () => {
    const options = await setup()
    const first = context(options)
    await onRequest(requestBody(), first)
    await onResponse(null, first)
    await onResponse({ status: "completed", output: [] }, { ...first, success: true })

    expect((await events(options)).map((event) => event.type)).toEqual(["request.error"])
  })

  test("records consecutive failures and retries in order", async () => {
    const options = await setup()
    const first = context(options)
    await onRequest(requestBody(), first)
    await onResponse({ error: { message: "first failure" } }, first)

    const retry = context(options)
    await onRequest(requestBody(), retry)
    await onResponse({ error: { message: "second failure" } }, retry)

    const nextRetry = context(options)
    await onRequest(requestBody(), nextRetry)

    const result = await events(options)
    expect(result.map((event) => event.type)).toEqual(["request.error", "request.retry", "request.error", "request.retry"])
    expect(result.map((event) => event.retryCount)).toEqual([0, 1, 1, 2])
    expect(result[1].previousError.message).toBe("first failure")
    expect(result[3].previousError.message).toBe("second failure")
  })

  test("preserves real error details and redacts credentials", async () => {
    const options = await setup()
    const ctx = context(options)
    await onRequest(requestBody(), ctx)
    await onResponse({ error: { type: "server_error", code: "upstream_failed", message: "Bearer abc123secret upstream failed" } }, ctx)

    const result = await events(options)
    expect(result.map((event) => event.type)).toEqual(["request.error"])
    expect(result[0].error.message).toContain("Bearer [redacted]")
    expect(result[0].error.message).not.toContain("abc123secret")
    expect(result[0].error.detailsAvailable).toBe(true)
    expect(result[0].error.code).toBe("upstream_failed")
  })

  test("does not repeat an old failure or treat a new user message as a retry", async () => {
    const options = await setup()
    const first = context(options)
    await onRequest(requestBody("first request"), first)
    await onResponse(null, first)

    const next = context(options)
    await onRequest(requestBody("a different request"), next)
    await onResponse({ error: { message: "new prompt failure" } }, next)

    const result = await events(options)
    expect(result.map((event) => event.type)).toEqual(["request.error", "request.error"])
    expect(result.map((event) => event.retryCount)).toEqual([0, 0])
    expect(result[1].error.message).toBe("new prompt failure")
  })

  test("ignores a legacy 60-second hold without scheduling duplicate errors", async () => {
    const options = await setup({ failureHoldSeconds: 60 })
    const first = context(options)
    const timers = []
    const originalSetTimeout = globalThis.setTimeout
    globalThis.setTimeout = (...args) => {
      timers.push(args)
      return { unref() {} }
    }
    try {
      await onRequest(requestBody(), first)
      await onResponse(null, first)
    } finally {
      globalThis.setTimeout = originalSetTimeout
    }

    const result = await events(options)
    expect(result.map((event) => event.type)).toEqual(["request.error"])
    expect(timers).toHaveLength(0)
  })

  test("does not associate a retry after its configured window", async () => {
    const options = await setup({ retryWindowSeconds: 30 })
    const first = context(options)
    await onRequest(requestBody(), first)
    await onResponse(null, first)

    const originalNow = Date.now
    const later = Date.now() + 31_000
    Date.now = () => later
    try {
      const next = context(options)
      await onRequest(requestBody(), next)
      await onResponse(null, next)
    } finally {
      Date.now = originalNow
    }

    const result = await events(options)
    expect(result.map((event) => event.type)).toEqual(["request.error", "request.error"])
    expect(result.map((event) => event.retryCount)).toEqual([0, 0])
  })

  test("detects protocol error replies even when the request completed", () => {
    const options = _internal.optionsOf({})
    const error = _internal.errorDetails({ type: "error", error: { type: "overloaded_error", message: "busy" } }, { protocol: "anthropic", success: true }, options)
    expect(error).toEqual({ message: "busy", detailsAvailable: true, type: "overloaded_error" })
  })

  test("marks a failed Responses status without a protocol error as lacking details", () => {
    const error = _internal.errorDetails({ status: "failed" }, { protocol: "responses", success: true }, _internal.optionsOf({}))
    expect(error).toEqual({ message: "Responses API status: failed", detailsAvailable: false, responseStatus: "failed" })
  })

  test("distinguishes an empty error object from structured error information", () => {
    const options = _internal.optionsOf({})
    const empty = _internal.errorDetails({ error: {} }, { success: false }, options)
    const coded = _internal.errorDetails({ error: { code: "capacity_exceeded" } }, { success: false }, options)
    expect(empty.detailsAvailable).toBe(false)
    expect(coded.detailsAvailable).toBe(true)
    expect(coded.message).toBe("capacity_exceeded")
  })

  test("posts the same authenticated event envelope to the local desktop pet", async () => {
    const received = []
    const pet = await startPetServer((request, response) => {
      let body = ""
      request.setEncoding("utf8")
      request.on("data", (chunk) => { body += chunk })
      request.on("end", () => {
        received.push({
          method: request.method,
          url: request.url,
          token: request.headers["x-pet-token"],
          agent: request.headers["x-pet-agent"],
          contentLength: request.headers["content-length"],
          body,
        })
        response.writeHead(204).end()
      })
    })
    try {
      const options = await setup({ desktopPetEnabled: true, desktopPetPort: pet.port, desktopPetToken: "local-secret" })
      const ctx = context(options)
      await onRequest(requestBody(), ctx)
      await onResponse({ error: { message: "upstream unavailable" } }, ctx)
      await _internal.deliveriesSettled()

      const [logged] = await events(options)
      expect(received).toHaveLength(1)
      expect(received[0].method).toBe("POST")
      expect(received[0].url).toBe("/event")
      expect(received[0].token).toBe("local-secret")
      expect(received[0].agent).toBe("magpie")
      expect(Number(received[0].contentLength)).toBe(Buffer.byteLength(received[0].body))
      expect(JSON.parse(received[0].body)).toEqual(logged)
      expect(logged.project).toBe("project")
    } finally {
      await pet.close()
    }
  })

  test("loads the pet port and token from its configured file", async () => {
    let receivedToken = ""
    const pet = await startPetServer((request, response) => {
      receivedToken = request.headers["x-pet-token"]
      request.resume()
      request.on("end", () => response.writeHead(204).end())
    })
    try {
      const options = await setup({ desktopPetEnabled: true })
      const configFile = join(dir, "pet-config.json")
      await writeFile(configFile, JSON.stringify({ port: pet.port, token: "from-config" }))
      Object.assign(options, { desktopPetConfigFile: configFile })
      const ctx = context(options)
      await onRequest(requestBody(), ctx)
      await onResponse(null, ctx)
      await _internal.deliveriesSettled()
      expect(receivedToken).toBe("from-config")
    } finally {
      await pet.close()
    }
  })

  test("does not send when disabled or when the pet config is invalid", async () => {
    let fetchCalls = 0
    const originalFetch = globalThis.fetch
    globalThis.fetch = async () => {
      fetchCalls += 1
      return new Response(null, { status: 204 })
    }
    try {
      const disabled = await setup({ desktopPetEnabled: false, desktopPetPort: 47615, desktopPetToken: "secret" })
      const invalidFile = join(dir, "invalid.json")
      const disabledContext = context(disabled)
      await onRequest(requestBody(), disabledContext)
      await onResponse(null, disabledContext)

      Object.assign(disabled, {
        desktopPetEnabled: true,
        desktopPetPort: null,
        desktopPetToken: "",
        desktopPetConfigFile: invalidFile,
      })
      await writeFile(invalidFile, JSON.stringify({ port: "not-a-port", token: "" }))
      const invalidContext = context(disabled)
      await onRequest(requestBody(), invalidContext)
      await onResponse(null, invalidContext)
      await _internal.deliveriesSettled()
      expect(fetchCalls).toBe(0)
      expect(_internal.optionsOf({ desktopPetPort: 99999 }).desktopPetPort).toBeNull()
    } finally {
      globalThis.fetch = originalFetch
    }
  })

  test("keeps JSONL logging when pet delivery fails and never awaits a stuck POST", async () => {
    const originalFetch = globalThis.fetch
    let requestStarted = false
    globalThis.fetch = (_url, { signal }) => {
      requestStarted = true
      return new Promise((_resolve, reject) => {
        signal.addEventListener("abort", () => reject(signal.reason), { once: true })
      })
    }
    try {
      const options = await setup({ desktopPetEnabled: true, desktopPetPort: 47615, desktopPetToken: "secret" })
      const ctx = context(options)
      await onRequest(requestBody(), ctx)
      await Promise.race([
        onResponse(null, ctx),
        new Promise((_, reject) => setTimeout(() => reject(new Error("response hook waited for desktop pet")), 250)),
      ])
      expect(requestStarted).toBe(true)
      expect((await events(options)).map((event) => event.type)).toEqual(["request.error"])
      await _internal.deliveriesSettled()
    } finally {
      globalThis.fetch = originalFetch
    }
  })

  test("keeps pet delivery independent when JSONL append fails or the pet returns an error status", async () => {
    const originalFetch = globalThis.fetch
    const originalError = console.error
    let deliveries = 0
    globalThis.fetch = async () => {
      deliveries += 1
      return new Response(null, { status: 503 })
    }
    console.error = () => {}
    try {
      const options = await setup({ desktopPetEnabled: true, desktopPetPort: 47615, desktopPetToken: "secret" })
      options.eventFile = dir
      const ctx = context(options)
      await onRequest(requestBody(), ctx)
      await onResponse(null, ctx)
      await _internal.deliveriesSettled()
      expect(deliveries).toBe(1)
    } finally {
      globalThis.fetch = originalFetch
      console.error = originalError
    }
  })

  test("logs structured provider retry envelopes without attempting pet delivery", () => {
    const options = { desktopPetEnabled: true, desktopPetPort: 47615, desktopPetToken: "secret" }
    const lines = []
    const originalLog = console.log
    console.log = (line) => lines.push(line)
    try {
      const ctx = {
        agent: "codex",
        model: "openai/gpt-test",
        protocol: "responses",
        options,
        state: { gatewayEventsProviderAttempts: 1 },
        cwd: "/work/project",
        session: "session-1",
        provider: { id: "openai", name: "OpenAI", model: "gpt-test" },
      }
      onProvider(requestBody(), ctx)
    } finally {
      console.log = originalLog
    }
    const event = JSON.parse(lines[0].replace("MAGPIE_GATEWAY_EVENT ", ""))
    expect(event).toMatchObject({
      schema: "magpie.gateway-event.v1",
      type: "provider.retry",
      attempt: 2,
      project: "project",
      provider: { id: "openai", name: "OpenAI", model: "gpt-test" },
    })
    expect(event.conversation).toBeTruthy()
    expect(event).not.toHaveProperty("cwd")
  })
})

describe("gateway middleware events", () => {
  test("ignores Codex collaboration subagent usage summaries", () => {
    const lines = []
    const originalLog = console.log
    console.log = (line) => lines.push(line)
    try {
      for (const kind of ["collab_spawn", "thread_spawn", "agent_job"]) {
        onUsage({ agent: "codex", kind, tries: 3, status: 503, errType: "upstream_error" }, {})
      }
      expect(lines).toEqual([])
      onUsage({ agent: "codex", kind: "", tries: 2, status: 503, errType: "upstream_error" }, {})
      expect(lines).toHaveLength(1)
      expect(JSON.parse(lines[0].replace("MAGPIE_GATEWAY_EVENT ", "")).type).toBe("gateway.request_summary")
      onUsage({ agent: "codex", kind: "compact", tries: 2, status: 503, errType: "upstream_error" }, {})
      expect(lines).toHaveLength(2)
    } finally {
      console.log = originalLog
    }
  })

  test("logs each provider retry and aggregate retry summary", () => {
    const lines = []
    const originalLog = console.log
    console.log = (line) => lines.push(line)
    try {
      const state = {}
      const ctx = {
        agent: "codex",
        model: "openai/gpt-test",
        protocol: "responses",
          options: { enabled: true, desktopPetEnabled: false, agents: [] },
        provider: { id: "openai", name: "OpenAI", model: "gpt-test" },
        state,
      }
      onProvider({}, ctx)
      onProvider({}, ctx)
      onUsage({ agent: "codex", provider: "openai", model: "gpt-test", tries: 2, status: 200, errType: "", ms: 1200 }, ctx.options)

      const events = lines.map((line) => JSON.parse(line.replace("MAGPIE_GATEWAY_EVENT ", "")))
      expect(events.map((event) => event.type)).toEqual(["provider.retry", "gateway.request_summary"])
      expect(events[0].attempt).toBe(2)
      expect(events[1].tries).toBe(2)
    } finally {
      console.log = originalLog
    }
  })
})

describe("plugin runtime and packaging boundaries", () => {
  test("keeps the complete synchronous middleware import graph runtime-neutral", async () => {
    const graph = await moduleGraph(new URL("./watch.gateway.mjs", import.meta.url))
    expect(graph.size).toBeGreaterThan(1)
    for (const imports of graph.values()) {
      // A bare or node:* import would escape Magpie's sibling-only sandbox.
      expect(imports.every((dependency) => dependency.path.startsWith("."))).toBe(true)
    }
  })

  test("publishes every transitive local dependency of both Magpie entrypoints", async () => {
    const manifest = JSON.parse(await readFile(new URL("./package.json", import.meta.url), "utf8"))
    const published = new Set(manifest.files.map((file) => new URL(file, import.meta.url).href))
    for (const entrypoint of [manifest.magpie.hooks, manifest.magpie.gateway]) {
      const graph = await moduleGraph(new URL(entrypoint, import.meta.url))
      for (const file of graph.keys()) expect(published.has(file)).toBe(true)
    }
  })
})
