import { afterEach, describe, expect, test } from "bun:test"
import { mkdtemp, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import type { Accounts } from "./accounts.ts"
import { duration, pinsText, statusText, usageLine } from "./display.ts"
import { fixture, NOW } from "./fixture.ts"
import { createTally } from "./tally.ts"
import { addTools, callApi } from "./tools.ts"
import { machineChoices } from "./tui.tsx"
import { createReporter, readFrame, readHeaders } from "./usage.ts"

const cleanups: (() => unknown)[] = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0)) await cleanup()
})

const threadPins = [
  { sessionId: "ses_1", title: "One", loginId: "mac_work", backupLoginIds: ["mac_home"] },
  { sessionId: "ses_2", title: "Two", loginId: "mac_home", backupLoginIds: [] },
  { sessionId: "ses_3", title: "Three", loginId: "gone", backupLoginIds: [] },
  { sessionId: "ses_4", title: "Four", loginId: "mac_work", backupLoginIds: [], archived: true },
].map((pin) => ({ t3ThreadId: pin.sessionId === "ses_1" ? "mcp:launch:1" : null, archived: false, ...pin, integration: "anthropic", activeAt: new Date(NOW).toISOString() }))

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
      if (pathname.endsWith("/thread-pins"))
        return Response.json({ pins: pathname.includes("machine_mac") ? threadPins : [] })
      if (pathname.includes("/threads/nobody/") || pathname.includes("machine_mac/threads/ses_box/"))
        return Response.json({ error: { code: "thread_not_found", message: "There is no such thread on this machine." } }, { status: 404 })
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
    await tally.renewalRefused("mac_work")
    expect(calls.at(-1)?.body).toEqual({ loginId: "mac_work", windows: [], renewalRefused: true })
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
    } as unknown as Accounts
    addTools({ add: (tool: Added) => added.set(tool.name, tool) } as never, tally, accounts)
    return async (name: string, input: unknown = {}) =>
      (await added.get(name)!.execute(input, { sessionID: "ses_own" })).content
  }

  test("usage lists each account once, with its machines and this thread's pin", async () => {
    const text = await tools()("tally_usage")
    expect(text.match(/work@example.com/g)).toHaveLength(1)
    expect(text).toContain('on devbox as "Work", mac as "Work" (active)')
    expect(text).toContain('This thread: uses "Personal" for anthropic')
    expect(await tools(offline())("tally_usage")).toBe("Usage is not available. Tally is not running at http://127.0.0.1:1.")
  })

  test("shows each Antigravity account's cached model quotas without treating it as a login", async () => {
    const state = fixture()
    const [work] = state.subscriptions
    const usage = work.usage!
    const labels = ["Gemini 5-hour", "Gemini weekly", "Claude/GPT 5-hour", "Claude/GPT weekly"]
    state.subscriptions.push(
      {
        ...work, id: "agy_work", provider: "antigravity", plan: "Pro",
        usage: {
          ...usage,
          windows: labels.map((label, i) => ({ ...usage.windows[i % 2], id: label, label, scope: "model" })),
        },
        reading: { ...work.reading, stale: true },
      },
      {
        ...work, id: "agy_other", provider: "antigravity", name: "Other", plan: null, usage: null,
        reading: { ...work.reading, observedAt: null, error: { code: "unavailable", message: "No cached quotas." } },
      },
    )
    const { tally, calls } = stub()
    const run = tools({ ...tally, state: async () => state })
    const text = await run("tally_usage")
    expect(text).toContain("- antigravity: work@example.com (Pro)")
    for (const label of labels) expect(text).toContain(`${label} ${label.endsWith("weekly") ? 80 : 42}% left`)
    expect(text).toContain("- antigravity: Other\n  usage unknown; last read failed: No cached quotas.")
    expect(text.match(/quota only, cached by T3 Code/g)).toHaveLength(2)
    expect(text).not.toContain("on no machine")
    expect(statusText(state, NOW + 3_600_000)).toContain("read 1h ago")
    expect(machineChoices(state, NOW)).toEqual(machineChoices(fixture(), NOW))
    expect(usageLine(state, "antigravity", undefined, NOW)).toBeUndefined()

    expect(await run("tally_set_default_account", { account: work.name })).toContain("Give the provider or login ID")
    expect(await run("tally_pin_threads", { account: work.name, provider: "antigravity" })).toContain("only show quotas")
    expect(await run("tally_pin_threads", { account: "Work", backups: ["Other"] })).toContain("not changed")
    expect(calls).toEqual([])
    await run("tally_set_default_account", { account: work.name, provider: "anthropic" })
    expect(calls.at(-1)?.body).toEqual({ loginId: "mac_work" })
  })

  test("changes a machine's default by its own login, this machine's unless told otherwise", async () => {
    const { tally, calls } = stub()
    const run = tools(tally)
    await run("tally_set_default_account", { account: "personal" })
    expect(calls.at(-1)).toEqual({ method: "POST", path: "/api/v2/machines/machine_mac/active", body: { loginId: "mac_home" } })
    await run("tally_set_default_account", { account: "work@example.com", machine: "Devbox" })
    expect(calls.at(-1)).toMatchObject({ path: "/api/v2/machines/machine_box/active", body: { loginId: "box_work" } })
    expect(await run("tally_set_default_account", { account: "Nobody" })).toStartWith("Not switched. No account matches")
    expect(await run("tally_set_default_account", { account: "Work", machine: "attic" })).toContain("No machine is called")
  })

  test("reports sleeping failover after a switch and in usage", async () => {
    const state = fixture()
    state.machines[1].failover.push({
      enabled: true, integration: "anthropic", loginIds: ["mac_home"], thresholdPercent: 2,
      sleepingUntil: new Date(NOW + 7_200_000).toISOString(), nextLoginId: null, last: null, problem: null,
    })
    const run = tools({ ...stub().tally, state: async () => state, activate: async () => state })
    expect(await run("tally_set_default_account", { account: "Work" })).toContain("Failover sleeping until ")
    expect(await run("tally_usage")).toContain("anthropic: Failover sleeping until ")
  })

  test("finds a machine by its chosen or default name, and asks when two share one", async () => {
    const { tally, calls } = stub()
    await tools(tally)("tally_set_default_account", { account: "Work", machine: "guhost01" })
    expect(calls.at(-1)).toMatchObject({ path: "/api/v2/machines/machine_box/active" })
    const state = fixture()
    for (const machine of state.machines) machine.name = "Desk"
    const run = tools({ ...tally, state: async () => state })
    expect(await run("tally_list_pins", { machine: "desk" })).toBe(
      'Pins are not available. Several machines are called "desk". Machines: Desk (machine_box), Desk (machine_mac).',
    )
  })

  test("says when a new pin has nowhere to go", async () => {
    expect(await tools()("tally_pin_threads", { threads: ["ses_box"], account: "Work" })).toEndWith(
      "from its next model request. It has no backups to move to when that account is used up.",
    )
  })

  test("lists pins on every machine, and only one account's when asked", async () => {
    const run = tools()
    const all = await run("tally_list_pins")
    expect(all).toMatch(/^mac:\n- ses_1 \(T3 thread mcp:launch:1\) "One": anthropic "Work"; 42% left, .*; backups "Personal"; last active /)
    expect(all).toContain('- ses_3 "Three": anthropic "removed account gone"; NEEDS ATTENTION: account removed; usage unknown; no backups')
    expect(all).toEndWith("devbox:\n- none")
    const some = await run("tally_list_pins", { account: "personal", machine: "mac" })
    expect(some.match(/ses_\w+/g)).toEqual(["ses_2"])
    expect(all).not.toContain("ses_4")
    expect(await run("tally_list_pins", { account: "Work", archived: true })).toContain('- ses_4 "Four": anthropic "Work"; archived; 42% left')
  })

  test("pins several threads at once, each with the login of the machine that has it", async () => {
    const { tally, calls } = stub()
    const text = await tools(tally)("tally_pin_threads", { threads: ["mcp:launch:1", "ses_box", "nobody"], account: "Work", backups: ["Personal"] })
    expect(text.split("\n")).toEqual([
      '- mcp:launch:1: uses the anthropic account "Work", then "Personal" on mac, from its next model request.',
      '- ses_box: uses the anthropic account "Work", then "Personal" on devbox, from its next model request.',
      "- nobody: not changed. No machine has this thread.",
    ])
    expect(calls.filter(({ method }) => method === "PUT").slice(0, 3)).toEqual([
      { method: "PUT", path: "/api/v2/machines/machine_mac/threads/mcp%3Alaunch%3A1/pins/anthropic", body: { loginId: "mac_work", backupLoginIds: ["mac_home"] } },
      { method: "PUT", path: "/api/v2/machines/machine_mac/threads/ses_box/pins/anthropic", body: { loginId: "mac_work", backupLoginIds: ["mac_home"] } },
      { method: "PUT", path: "/api/v2/machines/machine_box/threads/ses_box/pins/anthropic", body: { loginId: "box_work", backupLoginIds: ["box_home"] } },
    ])
  })

  test("pins and unpins the calling thread by default, and sends nothing for an unknown account", async () => {
    const { tally, calls } = stub()
    const run = tools(tally)
    await run("tally_pin_threads", { account: "Key" })
    expect(calls.at(-1)).toMatchObject({ path: "/api/v2/machines/machine_mac/threads/ses_own/pins/anthropic", body: { loginId: "mac_key" } })
    expect(await run("tally_unpin_threads")).toBe(
      "- ses_own: has no pin of its own on mac. It uses the active account, or as a T3 Code delegate its parent thread's pin.",
    )
    expect(calls.at(-1)).toEqual({ method: "DELETE", path: "/api/v2/machines/machine_mac/threads/ses_own/pins/anthropic" })
    const sent = calls.length
    expect(await run("tally_pin_threads", { account: "Work", backups: ["Nobody"] })).toContain('not changed. mac: No account matches "Nobody"')
    expect(calls.slice(sent).map(({ method }) => method)).toEqual(["GET"])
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

  test("pins flag accounts that are low or signed out, counting a model's limit when passing it costs money", () => {
    const state = fixture()
    const mac = state.machines[1]
    const pin = { ...threadPins[0], loginId: "mac_work" }
    expect(pinsText(state, mac, [pin], NOW)).not.toContain("NEEDS ATTENTION")
    state.subscriptions[0].usage!.extraUsage = { enabled: true, used: null, limit: null }
    expect(pinsText(state, mac, [pin], NOW)).toContain("NEEDS ATTENTION: low; 3% left for Opus, resets in 2d 2h; extra usage is on")
    state.subscriptions[0].usage!.extraUsage = null
    state.subscriptions[0].usage!.credits = { balance: "5.00", unlimited: false }
    expect(pinsText(state, mac, [pin], NOW)).toContain("NEEDS ATTENTION: low; 3% left for Opus")
    mac.logins[0].needsSignIn = true
    const notice = "Work is signed out on mac. Run /claude-login in OpenCode there."
    mac.logins[0].notice = notice
    expect(pinsText(state, mac, [pin], NOW)).toContain(`NEEDS ATTENTION: ${notice}`)
    expect(statusText(state, NOW)).toStartWith(`Needs attention:\n- ${notice}\n\nAccounts:`)
    expect(usageLine(state, "anthropic", undefined, NOW)).toBe("Work · needs sign-in")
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
