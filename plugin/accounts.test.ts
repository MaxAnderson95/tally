import { describe, expect, test } from "bun:test"
import { createAccounts, Refused, type Context } from "./accounts.ts"
import { fixture } from "./fixture.ts"
import { refusal } from "./server.ts"
import type { State } from "./tally.ts"
import { accountLines, threadChoices } from "./tui.tsx"

interface FakeSession {
  id: string
  parentID?: string
  metadata?: Record<string, unknown>
}

const work = { type: "credential", id: "cred_work", label: "Work", method: "oauth" } as const
const home = { type: "credential", id: "cred_home", label: "Personal", method: "oauth" } as const
const api = { type: "credential", id: "cred_api", label: "API", method: "key" } as const

/** Tally's state for the harness's accounts, with failover at 10% left. An account without `left` was never read. */
function usage(accounts: Record<string, { left?: number; extra?: boolean | null; key?: boolean }>): State {
  const state = fixture()
  const machine = state.machines.find(({ id }) => id === state.machineId)!
  const [login] = machine.logins
  const [subscription] = state.subscriptions
  const [window] = subscription!.usage!.windows
  machine.failover = [{ integration: "anthropic", thresholdPercent: 10 } as (typeof machine.failover)[number]]
  machine.logins = Object.keys(accounts).map((id) => ({ ...login!, id, subscriptionId: `sub_${id}` }))
  state.subscriptions = Object.entries(accounts).map(([id, { left, extra = false, key }]) => ({
    ...subscription!,
    kind: key ? "api_key" : "subscription",
    id: `sub_${id}`,
    usage:
      left === undefined
        ? null
        : {
            ...subscription!.usage!,
            windows: [{ ...window!, remainingPercent: left }],
            extraUsage: { enabled: extra, used: null, limit: null },
          },
  }))
  return state
}

function harness(options: { broken?: string[]; id?: string; state?: () => State } = {}) {
  const sessions = new Map<string, FakeSession>([
    ["root", { id: "root", metadata: { other: 1 } }],
    ["child", { id: "child", parentID: "root", metadata: { sessionAccount: { anthropic: "cred_stale" } } }],
  ])
  const integration = {
    id: options.id ?? "anthropic",
    name: "Anthropic",
    connections: [work, home, api] as (typeof work | typeof home | typeof api)[],
  }
  const notices: { sessionID: string; description?: string }[] = []
  const ctx = {
    session: {
      get: async ({ sessionID }: { sessionID: string }) => sessions.get(sessionID),
      update: async ({ sessionID, metadata }: { sessionID: string; metadata: Record<string, unknown> }) => {
        sessions.set(sessionID, { ...sessions.get(sessionID)!, metadata })
      },
      synthetic: async (notice: { sessionID: string; description?: string }) => void notices.push(notice),
    },
    integration: {
      get: async () => ({ data: integration }),
      list: async () => ({ data: [integration] }),
      connection: {
        resolve: async ({ id }: { id: string }) => {
          if (options.broken?.includes(id)) throw new Error("refresh failed")
          return { type: "oauth", access: `token-${id}` }
        },
      },
    },
  } as unknown as Context
  const tally = {
    state: async () => {
      if (!options.state) throw new Error("Tally is not running")
      return options.state()
    },
  }
  return { accounts: createAccounts(ctx, tally), sessions, integration, notices }
}

describe("accounts", () => {
  test("pins the whole thread from a subagent and keeps other metadata", async () => {
    const { accounts, sessions } = harness()
    await accounts.set("child", "anthropic", "cred_home")
    expect(sessions.get("root")?.metadata).toEqual({ other: 1, sessionAccount: { anthropic: "cred_home" } })
    expect((await accounts.pinned("child", "anthropic"))?.connection.label).toBe("Personal")
    expect((await accounts.pinned("root", "anthropic"))?.connection.label).toBe("Personal")

    await accounts.set("root", "anthropic", null)
    expect(await accounts.pinned("child", "anthropic")).toBeUndefined()
  })

  test("refuses an account that signs in differently from the default", async () => {
    const { accounts } = harness({ id: "openai" })
    await expect(accounts.set("root", "openai", "cred_api")).rejects.toBeInstanceOf(Refused)
  })

  test("mixes subscriptions and API keys on Anthropic, whichever is the default", async () => {
    const { accounts, integration, notices } = harness()
    await accounts.set("root", "anthropic", "cred_api")
    expect((await accounts.pinned("root", "anthropic"))?.connection.label).toBe("API")
    integration.connections = [api, work, home]
    await accounts.set("root", "anthropic", "cred_home")
    expect((await accounts.pinned("root", "anthropic"))?.connection.label).toBe("Personal")
    expect(notices).toHaveLength(0)
  })

  test("falls back with one notice on the root when the account is removed", async () => {
    const { accounts, integration, notices } = harness()
    await accounts.set("root", "anthropic", "cred_home")
    integration.connections = [work, api]
    const results = await Promise.all([accounts.pinned("child", "anthropic"), accounts.pinned("root", "anthropic")])
    expect(results).toEqual([undefined, undefined])
    expect(notices.map((item) => [item.sessionID, item.description])).toEqual([
      ["root", 'The Anthropic account this thread was using was removed. This thread now uses the default account, "Work".'],
    ])
  })

  test("falls back when the account can't sign in", async () => {
    const { accounts, notices } = harness({ broken: ["cred_home"] })
    await accounts.set("root", "anthropic", "cred_home")
    expect(await accounts.pinned("root", "anthropic")).toBeUndefined()
    expect(notices).toHaveLength(1)
  })

  const third = { ...home, id: "cred_third", label: "Third" }

  test("uses the first backup that can sign in, right away and with one notice", async () => {
    const { accounts, sessions, integration, notices } = harness({ broken: ["cred_home"] })
    integration.connections.push(third as never)
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_gone" },
      tallyBackupAccounts: { anthropic: ["cred_home", "cred_third"] },
    }
    expect((await accounts.pinned("child", "anthropic"))?.connection.label).toBe("Third")
    expect(sessions.get("root")?.metadata).toEqual({
      sessionAccount: { anthropic: "cred_third" },
      tallyBackupAccounts: { anthropic: ["cred_home"] },
    })
    expect(notices).toHaveLength(1)
  })

  test("keeps the pin and its backups through a sign-in outage, and doesn't use the default", async () => {
    for (const state of [undefined, () => usage({ cred_third: { left: 0 } })]) {
      const { accounts, sessions, integration, notices } = harness({ broken: ["cred_home", "cred_third"], state })
      integration.connections.push(third as never)
      const metadata = {
        sessionAccount: { anthropic: "cred_home" },
        tallyBackupAccounts: { anthropic: ["cred_third"] },
      }
      sessions.get("root")!.metadata = metadata
      expect(await accounts.pinned("child", "anthropic")).toEqual({
        connection: home,
        problem: expect.stringContaining('"Personal" couldn\'t sign in'),
      })
      expect(sessions.get("root")?.metadata).toEqual(metadata)
      expect(notices).toHaveLength(0)
    }
  })

  test("skips used-up backups and leaves one that can or might cost money for last", async () => {
    const move = async (left: Parameters<typeof usage>[0], broken?: string[]) => {
      const { accounts, sessions, integration } = harness({ state: () => usage(left), broken })
      integration.connections.push(third as never)
      const metadata = {
        sessionAccount: { anthropic: "cred_home" },
        tallyBackupAccounts: { anthropic: ["cred_api", "cred_third"] },
      }
      sessions.get("root")!.metadata = metadata
      const moved = await accounts.fallBack("root", "anthropic", home, "is out of usage")
      if (!moved) expect(sessions.get("root")?.metadata).toEqual(metadata)
      return moved && (sessions.get("root")?.metadata as typeof metadata).sessionAccount.anthropic
    }
    // Never read.
    expect(await move({ cred_api: {}, cred_third: { left: 50 } })).toBe("cred_third")
    expect(await move({ cred_api: { left: 90, extra: true }, cred_third: { left: 50 } })).toBe("cred_third")
    expect(await move({ cred_api: { left: 90, extra: null }, cred_third: { left: 50 } })).toBe("cred_third")
    expect(await move({ cred_api: { key: true }, cred_third: { left: 50, extra: true } })).toBe("cred_third")
    // The failover threshold counts as used up.
    expect(await move({ cred_api: { key: true }, cred_third: { left: 9 } })).toBe("cred_api")
    expect(await move({ cred_api: { left: 9 }, cred_third: { left: 9 } })).toBe(false)
    // An outage of the free one is no reason to pay.
    expect(await move({ cred_api: {}, cred_third: { left: 50 } }, ["cred_third"])).toBe(false)
  })

  test("leaves a pin alone whose backups changed while it looked for one", async () => {
    const { accounts, sessions, integration, notices } = harness({
      state: () => {
        sessions.get("root")!.metadata = changed
        return usage({})
      },
    })
    integration.connections.push(third as never)
    const pin = (...backups: string[]) => ({
      sessionAccount: { anthropic: "cred_home" },
      tallyBackupAccounts: { anthropic: backups },
    })
    const changed = pin("cred_api")
    sessions.get("root")!.metadata = pin("cred_third")
    expect(await accounts.fallBack("root", "anthropic", home, "is out of usage")).toBe(false)
    expect(sessions.get("root")?.metadata).toEqual(changed)
    expect(notices).toHaveLength(0)
  })

  test("falls back when the default changes to a different kind of login", async () => {
    const { accounts, integration, notices } = harness({ id: "openai" })
    await accounts.set("root", "openai", "cred_home")
    integration.connections = [api, work, home]
    expect(await accounts.pinned("root", "openai")).toBeUndefined()
    expect(notices).toHaveLength(1)
  })

  test("keeps a pin whose backups don't fit the new default, instead of moving to it", async () => {
    const { accounts, sessions, integration, notices } = harness({ id: "openai" })
    integration.connections = [api, work, home]
    const metadata = {
      sessionAccount: { openai: "cred_home" },
      tallyBackupAccounts: { openai: ["cred_work"] },
    }
    sessions.get("root")!.metadata = metadata
    expect(await accounts.pinned("root", "openai")).toHaveProperty("problem")
    expect(sessions.get("root")?.metadata).toEqual(metadata)
    expect(notices).toHaveLength(0)
  })

  test("falls back through usable backups, each once, and then to the default", async () => {
    const { accounts, sessions, integration, notices } = harness()
    integration.connections = [work, home, api, third as never]
    sessions.get("root")!.metadata = {
      other: 1,
      sessionAccount: { anthropic: "cred_home", openai: "gpt" },
      tallyBackupAccounts: { anthropic: ["cred_gone", "cred_home", "cred_third", "cred_api"] },
    }
    expect(await accounts.fallBack("child", "anthropic", home, "is out of usage")).toBe(true)
    // A second request that failed on the first account must not skip a backup.
    expect(await accounts.fallBack("root", "anthropic", home, "is out of usage")).toBe(true)
    expect(sessions.get("root")?.metadata).toEqual({
      other: 1,
      sessionAccount: { anthropic: "cred_third", openai: "gpt" },
      tallyBackupAccounts: { anthropic: ["cred_api"] },
    })
    expect(notices.map((item) => item.description)).toEqual([
      'Anthropic account "Personal" is out of usage. This thread now uses its backup, "Third".',
    ])
    await accounts.fallBack("root", "anthropic", third, "is out of usage")
    await accounts.fallBack("root", "anthropic", api, "is out of credit")
    expect(sessions.get("root")?.metadata).toEqual({ other: 1, sessionAccount: { openai: "gpt" } })
    expect(notices.at(-1)?.description).toEndWith('This thread now uses the default account, "Work".')
  })

  test("has nothing to fall back to when the pinned account is the default", async () => {
    const { accounts, notices } = harness()
    await accounts.set("root", "anthropic", "cred_work")
    expect(await accounts.fallBack("root", "anthropic", work, "is out of usage")).toBe(false)
    expect((await accounts.pinned("root", "anthropic"))?.connection.label).toBe("Work")
    expect(notices).toHaveLength(0)
  })
})

test("refusal separates a used-up plan from a short rate limit and other failures", () => {
  expect(refusal({ type: "provider.rate-limit", retryAfterMs: 9_305_000 })).toBe("is out of usage")
  expect(refusal({ type: "provider.rate-limit", retryAfterMs: 20_000 })).toBeUndefined()
  expect(refusal({ type: "provider.quota" })).toBe("is out of usage")
  expect(refusal({ type: "provider.auth" })).toBe("was refused by the provider")
  expect(refusal({ type: "provider.invalid-request", message: "Your credit balance is too low to access the Anthropic API." })).toBe(
    "is out of credit",
  )
  expect(refusal({ type: "provider.internal" })).toBeUndefined()
})

test("threadChoices lists providers with several accounts, marks the thread's and leaves out unusable ones", () => {
  const rows = threadChoices(
    [
      { id: "xai", name: "xAI", connections: [home] },
      { id: "openai", name: "OpenAI", connections: [work, home, api] },
      { id: "anthropic", name: "Anthropic", connections: [work, home, api] },
    ],
    { anthropic: "cred_home" },
    "anthropic",
  )
  expect(rows.map((row) => [row.category, row.title, row.footer])).toEqual([
    ["Anthropic", "Follow default", undefined],
    ["Anthropic", "Work", undefined],
    ["Anthropic", "Personal", "this thread"],
    ["Anthropic", "API", undefined],
    ["OpenAI", "Follow default", "this thread"],
    ["OpenAI", "Work", undefined],
    ["OpenAI", "Personal", undefined],
  ])
})

test("accountLines names the account a thread uses for providers with several", () => {
  const integrations = [
    { id: "xai", name: "xAI", connections: [home] },
    { id: "openai", name: "OpenAI", connections: [work, home] },
    { id: "anthropic", name: "Anthropic", connections: [work, home, api] },
  ]
  expect(accountLines(integrations, { anthropic: "cred_home", openai: "cred_gone" })).toEqual([
    "OpenAI · Work",
    "Anthropic · Personal (this thread)",
  ])
})
