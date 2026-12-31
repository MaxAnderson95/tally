import { afterEach, expect, spyOn, test } from "bun:test"
import { fixture } from "./fixture.ts"
import plugin from "./server.ts"

const stops: (() => unknown)[] = []

type Hook = (evt: Record<string, unknown>) => Promise<void>

const original = process.env.TALLY_TOKEN
afterEach(() => {
  for (const stop of stops.splice(0)) stop()
  if (original === undefined) delete process.env.TALLY_TOKEN
  else process.env.TALLY_TOKEN = original
})

/** Runs the plugin with two accounts, `work` (the default) and `home`, and the root session pinned to `home`. */
async function harness(integrationID: string) {
  const hooks = new Map<string, Hook>()
  const sessions: Record<string, { id: string; parentID?: string; metadata?: object }> = {
    root: { id: "root", metadata: { sessionAccount: { [integrationID]: "home" } } },
    one: { id: "one", parentID: "root" },
    two: { id: "two", parentID: "root" },
  }
  const connections = ["work", "home"].map((id) => ({ type: "credential", id, label: id, method: "key" }))
  const resolved: string[] = []
  const stop = await plugin.setup({
    session: {
      get: async ({ sessionID }: { sessionID: string }) => sessions[sessionID],
      update: async ({ sessionID, metadata }: { sessionID: string; metadata: object }) => {
        sessions[sessionID] = { ...sessions[sessionID], metadata }
      },
      hook: async (name: string, hook: Hook) => void hooks.set(name, hook),
    },
    integration: {
      get: async () => ({ data: { id: integrationID, name: "Acme", connections } }),
      connection: {
        active: async () => connections[0],
        resolve: async ({ id }: { id: string }) => {
          resolved.push(id)
          return { type: "key", key: `key-${id}`, metadata: { accountID: `account-${id}` } }
        },
      },
    },
    provider: { get: async () => ({ data: { id: "acme-models", integrationID } }) },
    rpc: { register: async () => {} },
    tool: { transform: async () => {} },
  } as never)
  stops.push(stop as () => unknown)
  return { hooks, sessions, connections, resolved }
}

test("requests refused together all retry on the default account", async () => {
  const { hooks } = await harness("acme")
  const send = async (sessionID: string) => {
    const request = new Request("https://api.test", { headers: { "x-api-key": "key-work" } })
    const evt = { sessionID, kind: "primary", model: { providerID: "acme-models" }, request }
    await hooks.get("http.request")!(evt)
    expect(evt.request).toBe(request)
    return request.headers.get("x-api-key")
  }
  const refuse = async (sessionID: string) => {
    const evt = { sessionID, error: { type: "provider.quota" }, decision: { retry: false } }
    await hooks.get("retry")!(evt)
    return evt.decision
  }

  expect(await Promise.all([send("one"), send("two")])).toEqual(["key-home", "key-home"])
  expect(await refuse("one")).toEqual({ retry: true, delay: 0 } as never)
  expect(await refuse("two")).toEqual({ retry: true, delay: 0 } as never)

  // The default account running out is an ordinary failure.
  expect(await send("one")).toBe("key-work")
  expect(await refuse("one")).toEqual({ retry: false })
})

test("an unpinned thread waits when its account is out of usage, but not when its subscription lapsed", async () => {
  process.env.TALLY_TOKEN = "secret-token"
  const state = fixture()
  const machine = state.machines.find(({ id }) => id === state.machineId)!
  machine.logins = [{ ...machine.logins[0]!, id: "work", integration: "opencode-go" }]
  state.subscriptions[0]!.usage!.windows[0]!.remainingPercent = 0
  const fetched = spyOn(globalThis, "fetch").mockImplementation((async () => Response.json(state)) as unknown as typeof fetch)
  try {
    const { hooks, sessions } = await harness("opencode-go")
    sessions.loose = { id: "loose" }
    const request = new Request("https://api.test", { headers: { "x-api-key": "key-work" } })
    await hooks.get("http.request")!({ sessionID: "loose", kind: "primary", model: { providerID: "acme-models" }, request })
    const refuse = async (type: string) => {
      const evt = { sessionID: "loose", attempt: 3, error: { type }, decision: { retry: false } }
      await hooks.get("retry")!(evt)
      return evt.decision.retry
    }
    expect(await refuse("provider.go-access")).toBe(false)
    expect(await refuse("provider.go-limit")).toBe(true)
  } finally {
    fetched.mockRestore()
  }
})

test("matches the account header to the token after another OpenCode process switches the default", async () => {
  const { hooks, sessions, connections, resolved } = await harness("acme")
  sessions.loose = { id: "loose" }
  // OpenCode read the token for this request, but kept the header it loaded the location with.
  const send = async (sessionID: string, token: string, account: string) => {
    const headers = { "x-api-key": `key-${token}`, "chatgpt-account-id": `account-${account}` }
    const scope = { sessionID, kind: "primary", model: { providerID: "acme-models" } }
    const http = { ...scope, request: new Request("https://api.test", { headers }) }
    await hooks.get("http.request")!(http)
    const socket = { ...scope, url: "wss://api.test", headers }
    await hooks.get("experimental.ws.handshake")!(socket)
    const sent = [http.request.headers.get("x-api-key"), http.request.headers.get("chatgpt-account-id")]
    expect(Object.values(socket.headers)).toEqual(sent as string[])
    return sent
  }
  connections.reverse()
  expect(await send("loose", "home", "work")).toEqual(["key-home", "account-home"])
  expect(await send("one", "home", "work")).toEqual(["key-home", "account-home"])

  // The account the header names doesn't have to be readable, or saved any more.
  resolved.length = 0
  await send("loose", "home", "work")
  expect(resolved).not.toContain("work")

  // The default changed after OpenCode built the request.
  expect(await send("one", "work", "work")).toEqual(["key-home", "account-home"])
})

test("reports usage for the login that sent the request, without holding up the response", async () => {
  process.env.TALLY_TOKEN = "secret-token"
  const posts: unknown[] = []
  const fetched = spyOn(globalThis, "fetch").mockImplementation((async (url: string, init: RequestInit) => {
    if (!url.endsWith("/observations")) return Response.json({ machineId: "machine_mac" })
    posts.push(JSON.parse(String(init.body)).loginId)
    // Tally never answers.
    return new Promise(() => {})
  }) as unknown as typeof fetch)
  try {
    const { hooks, sessions, connections } = await harness("anthropic")
    sessions.loose = { id: "loose" }
    const scope = (sessionID: string) => ({ sessionID, kind: "primary", model: { providerID: "acme-models" } })
    const ask = (sessionID: string, key = "key-work") =>
      hooks.get("http.request")!({
        ...scope(sessionID),
        request: new Request("https://api.test", { headers: { "x-api-key": key } }),
      })
    const answer = async (sessionID: string) => {
      const headers = { "anthropic-ratelimit-unified-5h-utilization": "0.5" }
      const response = new Response("body", { headers })
      const evt = { ...scope(sessionID), response }
      await hooks.get("http.response")!(evt)
      expect(evt.response).toBe(response)
      await Bun.sleep(5)
    }

    await ask("one")
    await answer("one")
    expect(posts).toEqual(["home"])

    // The default account changes while the request is out.
    await ask("loose")
    await Bun.sleep(5)
    connections.reverse()
    await answer("loose")
    expect(posts).toEqual(["home", "work"])

    // A request signed with some other credential belongs to no known login.
    await ask("loose", "key-from-elsewhere")
    await answer("loose")
    expect(posts).toHaveLength(2)
  } finally {
    fetched.mockRestore()
  }
})
