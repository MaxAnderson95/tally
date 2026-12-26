import { afterEach, describe, expect, test } from "bun:test"
import { mkdtemp, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import type { Accounts } from "./accounts.ts"
import { duration, statusText, usageLine } from "./display.ts"
import { fixture, NOW } from "./fixture.ts"
import { createTally } from "./tally.ts"
import { addTools, callApi } from "./tools.ts"
import { machineChoices } from "./tui.tsx"
import { createReporter, readFrame, readHeaders } from "./usage.ts"

const cleanups: (() => unknown)[] = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0)) await cleanup()
})

/** A Tally server that knows the fixture state and records every request. */
function stub() {
  const calls: { method: string; path: string; body?: unknown }[] = []
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const { pathname } = new URL(request.url)
      if (request.headers.get("authorization") !== "Bearer secret-token")
        return Response.json({ error: { code: "unauthorized", message: "The token is wrong." } }, { status: 401 })
      const text = await request.text()
      calls.push({ method: request.method, path: pathname, ...(text ? { body: JSON.parse(text) } : {}) })
      if (pathname.endsWith("/observations")) return new Response(null, { status: 204 })
      if (pathname.endsWith("/openapi.yaml"))
        return new Response("openapi: 3.0.3", { headers: { "content-type": "application/yaml" } })
      if (pathname.endsWith("/moved")) return new Response(null, { status: 302, headers: { location: "/api/v2/clients" } })
      return Response.json(fixture())
    },
  })
  cleanups.push(() => server.stop(true))
  const env = { TALLY_URL: `http://127.0.0.1:${server.port}/`, TALLY_TOKEN: "secret-token" }
  return { calls, env, tally: createTally(env) }
}

const offline = () => createTally({ TALLY_URL: "http://127.0.0.1:1", TALLY_TOKEN: "secret-token" })

describe("tally client", () => {
  test("reads the token file the server saves, once it exists", async () => {
    const { env } = stub()
    const directory = await mkdtemp(join(tmpdir(), "tally-plugin-"))
    cleanups.push(() => rm(directory, { recursive: true, force: true }))
    const tally = createTally({ TALLY_URL: env.TALLY_URL, TALLY_STATE_DIR: directory })
    await expect(tally.state()).rejects.toThrow("No Tally token at")
    await writeFile(join(directory, "token"), "secret-token\n")
    expect((await tally.state()).machineId).toBe("machine_mac")
  })

  test("reports Tally's own message, and when it is not running", async () => {
    const { env } = stub()
    await expect(createTally({ ...env, TALLY_TOKEN: "wrong" }).state()).rejects.toThrow("The token is wrong.")
    await expect(offline().state()).rejects.toThrow("Tally is not running at http://127.0.0.1:1.")
  })

  test("reports usage to the answering server's own machine, and stays silent when Tally is not running", async () => {
    const { tally, calls } = stub()
    const windows = [{ id: "session", usedPercent: 98, resetsAt: null }]
    await tally.observe("mac_work", windows)
    expect(calls.at(-1)).toEqual({
      method: "POST",
      path: "/api/v2/machines/machine_mac/observations",
      body: { loginId: "mac_work", windows },
    })
    await offline().observe("mac_work", windows)
  })
})

describe("usage from responses", () => {
  const reset = 1_798_200_000
  const resetsAt = new Date(reset * 1000).toISOString()

  test("reads Anthropic's fractions and Codex's percentages", () => {
    expect(
      readHeaders(
        new Headers({
          "anthropic-ratelimit-unified-5h-utilization": "0.57",
          "anthropic-ratelimit-unified-5h-reset": String(reset),
          "anthropic-ratelimit-unified-7d-utilization": "1.02",
          "anthropic-ratelimit-unified-7d-reset": "1e300",
          "anthropic-ratelimit-unified-grace-5h-utilization": "0.12",
        }),
      ),
    ).toEqual([
      { id: "session", usedPercent: 57, resetsAt },
      { id: "weekly_all", usedPercent: 102, resetsAt: null },
    ])
    expect(
      readHeaders(
        new Headers({
          "x-codex-primary-used-percent": "93",
          "x-codex-primary-reset-at": String(reset),
          "x-codex-secondary-used-percent": "0",
          "x-codex-secondary-window-minutes": "0",
        }),
      ),
    ).toEqual([{ id: "rate_limit:primary", usedPercent: 93, resetsAt }])
    expect(readHeaders(new Headers({ "anthropic-ratelimit-unified-5h-utilization": "soon" }))).toEqual([])
  })

  test("reads the account's limits from a WebSocket frame, not a single model's", () => {
    const frame = { type: "codex.rate_limits", rate_limits: { primary: { used_percent: 12.5, reset_at: reset }, secondary: null } }
    expect(readFrame(JSON.stringify(frame))).toEqual([{ id: "rate_limit:primary", usedPercent: 12.5, resetsAt }])
    expect(readFrame(JSON.stringify({ ...frame, metered_limit_name: "codex_other" }))).toEqual([])
    expect(readFrame('{"type":"response.output_text.delta","delta":"codex.rate_limits"}')).toEqual([])
    expect(readFrame("codex.rate_limits")).toEqual([])
  })

  test("posts every 10 seconds per login, and at once when a low window changes", () => {
    let now = 0
    const posts: [string, number][] = []
    const report = createReporter({ observe: async (id, [window]) => void posts.push([id, window.usedPercent]) }, () => now)
    const use = (id: string, usedPercent: number) => report(id, [{ id: "session", usedPercent, resetsAt: null }])
    use("a", 50)
    use("a", 51)
    use("b", 10)
    use("a", 95)
    use("a", 95)
    use("a", 99)
    now = 10_000
    use("a", 99)
    report("a", [])
    expect(posts).toEqual([
      ["a", 50],
      ["b", 10],
      ["a", 95],
      ["a", 99],
      ["a", 99],
    ])
  })
})

describe("tools", () => {
  interface Added {
    name: string
    execute(input: unknown, call: { sessionID: string }): Promise<{ content: string }>
  }

  function tools(tally = stub().tally) {
    const added = new Map<string, Added>()
    const pins: (string | null)[] = []
    const accounts = {
      list: async () => [
        {
          id: "anthropic",
          name: "Anthropic",
          accounts: [
            { type: "credential", id: "mac_work", label: "Work", method: "oauth" },
            { type: "credential", id: "mac_home", label: "Personal", method: "oauth" },
          ],
          pinned: "mac_home",
        },
      ],
      set: async (_session: string, _integration: string, id: string | null) => {
        pins.push(id)
        return `set ${id}`
      },
    } as unknown as Accounts
    addTools({ add: (tool: Added) => added.set(tool.name, tool) } as never, tally, accounts)
    return {
      pins,
      run: async (name: string, input: unknown = {}) => (await added.get(name)!.execute(input, { sessionID: "root" })).content,
    }
  }

  test("status lists each account once, with its machines and this thread's pin", async () => {
    const text = await tools().run("tally_status")
    expect(text.match(/work@example.com/g)).toHaveLength(1)
    expect(text).toContain('on devbox as "Work", mac as "Work" (active)')
    expect(text).toContain('This thread: pinned to "Personal" for anthropic')
    expect(await tools(offline()).run("tally_status")).toBe("Usage is not available. Tally is not running at http://127.0.0.1:1.")
  })

  test("switches a machine by its own login, and defaults to this machine", async () => {
    const { tally, calls } = stub()
    const { run, pins } = tools(tally)
    await run("tally_switch_account", { scope: "machine", account: "personal" })
    expect(calls.at(-1)).toEqual({ method: "POST", path: "/api/v2/machines/machine_mac/active", body: { loginId: "mac_home" } })
    await run("tally_switch_account", { scope: "machine", account: "work@example.com", machine: "Devbox" })
    expect(calls.at(-1)).toMatchObject({ path: "/api/v2/machines/machine_box/active", body: { loginId: "box_work" } })
    expect(await run("tally_switch_account", { scope: "machine", account: "Nobody" })).toStartWith("Not switched. No account matches")
    expect(await run("tally_switch_account", { scope: "machine", account: "Work", machine: "attic" })).toContain("No machine is called")
    expect(pins).toEqual([])
  })

  test("switches only this thread, and works without Tally", async () => {
    const { run, pins } = tools(offline())
    expect(await run("tally_switch_account", { scope: "thread", account: "work" })).toBe("set mac_work")
    await run("tally_switch_account", { scope: "thread", account: "default" })
    expect(pins).toEqual(["mac_work", null])
    expect(await run("tally_switch_account", { scope: "thread", account: "Nobody" })).toContain("- Personal (this thread)")
  })

  test("the API tool never sends pairing, client or unconfirmed reset calls", async () => {
    const { tally, calls } = stub()
    const refused = [
      "/pairing-codes",
      "/pair",
      "/links",
      "/links/machine_box",
      "/clients",
      "/Clients",
      "/%63lients",
      "/pins/../clients",
      "/./clients",
      "//clients",
      "/clients/",
      "/clients?x=1",
      "/clients#x",
      "/state\\..\\clients",
      "/cli\tents",
      "clients",
      "/events",
      "/machines/machine_mac/resets",
      "/machines/machine_mac/resets/op/acknowledge",
      "/machines/machine_mac/%72esets",
    ]
    for (const path of refused) await expect(callApi(tally, { method: "POST", path }), path).rejects.toThrow()
    await expect(callApi(tally, { method: "POST", path: "/clients", userConfirmed: true })).rejects.toThrow()
    await expect(callApi(tally, { method: "GET", path: "/moved" })).rejects.toThrow("Tally answered 302.")
    expect(calls.map((call) => call.path)).toEqual(["/api/v2/moved"])

    const body = { operationId: "op", subscriptionId: "sub_work", creditId: null }
    await callApi(tally, { method: "POST", path: "/machines/machine_mac/resets", body, userConfirmed: true })
    expect(calls.at(-1)).toEqual({ method: "POST", path: "/api/v2/machines/machine_mac/resets", body })
    await callApi(tally, { method: "GET", path: "/machines/machine_mac/subscriptions/sub_work/reset-credits" })
    expect(await callApi(tally, { method: "GET", path: "/openapi.yaml" })).toBe("openapi: 3.0.3")
  })
})

describe("display", () => {
  test("the usage line shows the tightest account-wide window of the account in use", () => {
    expect(usageLine(fixture(), "anthropic", undefined, NOW)).toBe("Work · 42% left, resets in 2h 30m")
    expect(usageLine(fixture(), "anthropic", "mac_home", NOW)).toBe("Personal · 100% left, resets in 5h")
    expect(usageLine(fixture(), "anthropic", "mac_key", NOW)).toBe("Key · API key")
    expect(usageLine(fixture(), "openai", undefined, NOW)).toBeUndefined()
  })

  test("follows a login whose subscription was merged into another", () => {
    const state = fixture()
    state.subscriptions = state.subscriptions.filter(({ id }) => id !== "sub_work")
    state.subscriptions[0].merged = [{ id: "sub_work", name: "Work" }]
    expect(usageLine(state, "anthropic", undefined, NOW)).toBe("Work · 100% left, resets in 5h")
  })

  test("does not present a reading from before a reset as current", () => {
    const state = fixture()
    for (const window of state.subscriptions[0].usage!.windows) window.resetPassed = true
    expect(usageLine(state, "anthropic", undefined, NOW)).toBe("Work")
    expect(statusText(state, NOW)).toContain("5-hour reset, not read since")
  })

  test("durations use their two largest units", () => {
    expect([30_000, 3_600_000, 9_000_000, 180_000_000, 86_460_000].map(duration)).toEqual(["under 1m", "1h", "2h 30m", "2d 2h", "1d"])
  })

  test("machine choices put this machine first and mark the active account", () => {
    const rows = machineChoices(fixture(), NOW)
    expect(rows.map((row) => [row.category, row.title, row.footer])).toEqual([
      ["mac · anthropic", "Work", "active"],
      ["mac · anthropic", "Personal", undefined],
      ["mac · anthropic", "Key", undefined],
      ["devbox · anthropic", "Work", undefined],
      ["devbox · anthropic", "Personal", "active"],
    ])
  })
})
