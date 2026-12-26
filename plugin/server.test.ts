import { afterEach, expect, spyOn, test } from "bun:test"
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
  const notices: unknown[] = []
  const resolved: string[] = []
  const broken = new Set<string>()
  const rpcs = new Map<string, Record<string, (input: object) => Promise<unknown>>>()
  const stop = await plugin.setup({
    session: {
      get: async ({ sessionID }: { sessionID: string }) => sessions[sessionID],
      update: async ({ sessionID, metadata }: { sessionID: string; metadata: object }) => {
        sessions[sessionID] = { ...sessions[sessionID], metadata }
      },
      synthetic: async (notice: unknown) => void notices.push(notice),
      hook: async (name: string, hook: Hook) => void hooks.set(name, hook),
    },
    integration: {
      get: async () => ({ data: { id: integrationID, name: "Acme", connections } }),
      connection: {
        active: async () => connections[0],
        resolve: async ({ id }: { id: string }) => {
          resolved.push(id)
          if (broken.has(id)) throw new Error("refresh failed")
          return { type: "key", key: `key-${id}`, metadata: { accountID: `account-${id}` } }
        },
      },
    },
    provider: { get: async () => ({ data: { id: "acme-models", integrationID } }) },
    rpc: { register: async ({ id }: { id: string }, methods: never) => void rpcs.set(id, methods) },
    tool: { transform: async () => {} },
  } as never)
  stops.push(stop as () => unknown)
  return { hooks, sessions, connections, notices, resolved, broken, rpcs }
}

test("requests refused together all retry on the default account, with one notice", async () => {
  const { hooks, notices } = await harness("acme")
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
  expect(notices).toHaveLength(1)

  // The default account running out is an ordinary failure.
  expect(await send("one")).toBe("key-work")
  expect(await refuse("one")).toEqual({ retry: false })
})

test("sends nothing for a pinned thread when its account can't be used, and still names that account", async () => {
  const { hooks, sessions, connections, notices, broken, rpcs } = await harness("acme")
  connections.push({ type: "credential", id: "spare", label: "spare", method: "key" })
  const metadata = { sessionAccount: { acme: "home" }, tallyBackupAccounts: { acme: ["spare"] } }
  sessions.root.metadata = metadata
  const send = (key: string) => {
    const headers = { "x-api-key": key }
    const scope = { sessionID: "one", kind: "primary", model: { providerID: "acme-models" } }
    return Promise.allSettled([
      hooks.get("http.request")!({ ...scope, request: new Request("https://api.test", { headers }) }),
      hooks.get("experimental.ws.handshake")!({ ...scope, url: "wss://api.test", headers }),
    ]).then((results) => results.map((result) => result.status === "rejected" && String(result.reason)))
  }
  const fetched = spyOn(globalThis, "fetch").mockRejectedValue(new Error("refused"))
  stops.push(() => fetched.mockRestore())
  // The request carries no saved account's key, so it can't be rewritten, and Tally doesn't answer.
  for (const error of await send("key-from-elsewhere")) expect(error).toContain("so it was not sent")

  broken.add("home").add("spare")
  for (const error of await send("key-work")) expect(error).toContain("couldn't sign in")
  // Other plugins ask which account the thread uses, and take the default without an answer.
  const connection = await rpcs.get("session-account")!.connection!({ sessionID: "one", integrationID: "acme" })
  expect(connection).toEqual(connections[1])
  expect(sessions.root.metadata).toEqual(metadata)
  expect(notices).toHaveLength(0)
})

test("matches the account header to the token after another OpenCode process switches the default", async () => {
  const { hooks, sessions, connections, notices, resolved } = await harness("acme")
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
  expect(notices).toHaveLength(0)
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
