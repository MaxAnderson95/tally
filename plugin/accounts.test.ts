import { afterAll, describe, expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { DatabaseSync } from "node:sqlite"
import { createAccounts, Refused, type Context } from "./accounts.ts"
import { fixture } from "./fixture.ts"
import { refusal } from "./server.ts"
import { accountLines, threadChoices } from "./tui.tsx"

interface FakeSession {
  id: string
  parentID?: string
  metadata?: Record<string, unknown>
}

const work = { type: "credential", id: "cred_work", label: "Work", method: "oauth" } as const
const home = { type: "credential", id: "cred_home", label: "Personal", method: "oauth" } as const
const api = { type: "credential", id: "cred_api", label: "API", method: "key" } as const

const third = { ...home, id: "cred_third", label: "Third" }

const temporary = mkdtempSync(join(tmpdir(), "tally-accounts-"))
afterAll(() => rmSync(temporary, { recursive: true }))

interface T3Thread {
  sessions: string[]
  parent?: string
  relationship?: "subagent" | "fork"
}

/** T3 Code's directory, with threads by ID and their sessions, oldest first. */
function t3Code(threads: Record<string, T3Thread>, data = "userdata") {
  const home = mkdtempSync(join(temporary, "t3-"))
  mkdirSync(join(home, data), { recursive: true })
  const db = new DatabaseSync(join(home, data, "statev2.sqlite"))
  db.exec("CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT, payload_json TEXT)")
  db.exec("CREATE TABLE orchestration_v2_projection_provider_threads (thread_id TEXT, provider TEXT, payload_json TEXT)")
  for (const [id, { sessions, parent = null, relationship = parent && "subagent" }] of Object.entries(threads)) {
    const lineage = { parentThreadId: parent, relationshipToParent: relationship }
    db.prepare("INSERT INTO orchestration_v2_projection_threads VALUES (?, ?)").run(id, JSON.stringify({ lineage }))
    sessions.forEach((nativeId, index) => {
      const payload = { nativeThreadRef: { nativeId }, updatedAt: `2026-12-2${index}` }
      db.prepare("INSERT INTO orchestration_v2_projection_provider_threads VALUES (?, 'opencode', ?)").run(id, JSON.stringify(payload))
    })
  }
  db.close()
  return home
}

/** `left` is what Tally shows as remaining for each account, with failover at 10%. Without it Tally doesn't answer. */
function harness(options: { broken?: string[]; ended?: string[]; signedOut?: string[]; id?: string; left?: Record<string, number>; t3?: string } = {}) {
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
          if (options.ended?.includes(id)) throw new Error("", { cause: new Error("token refresh failed (400): Refresh token expired") })
          return { type: "oauth", access: `token-${id}` }
        },
      },
    },
  } as unknown as Context
  const refused = new Set(options.signedOut)
  const tally = {
    renewalRefused: async (id: string) => void refused.add(id),
    state: async () => {
      if (!options.left) throw new Error("Tally is not running")
      const state = fixture()
      const machine = state.machines.find(({ id }) => id === state.machineId)!
      const [login] = machine.logins
      const [subscription] = state.subscriptions
      const usage = subscription!.usage!
      machine.failover = [{ integration: integration.id, thresholdPercent: 10 } as (typeof machine.failover)[number]]
      machine.logins = Object.keys(options.left).map((id) => ({ ...login!, id, subscriptionId: `sub_${id}`, needsSignIn: refused.has(id) }))
      state.subscriptions = Object.entries(options.left).map(([id, remainingPercent]) => ({
        ...subscription!,
        id: `sub_${id}`,
        usage: { ...usage, windows: [{ ...usage.windows[0]!, remainingPercent }] },
      }))
      return state
    },
  }
  return { accounts: createAccounts(ctx, tally, options.t3 ?? temporary), sessions, integration, notices }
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
    const { accounts, sessions, integration, notices } = harness()
    await accounts.set("root", "anthropic", "cred_home")
    integration.connections = [work, api]
    const results = await Promise.all([accounts.pinned("child", "anthropic"), accounts.pinned("root", "anthropic")])
    expect(results).toEqual([undefined, undefined])
    expect(notices.map((item) => [item.sessionID, item.description])).toEqual([
      ["root", 'The Anthropic account this thread was using was removed. This thread now uses the default account, "Work".'],
    ])
    // The server returns the thread if the account comes back with a new login.
    expect(sessions.get("root")?.metadata).toEqual({ other: 1, tallyPreferredAccounts: { anthropic: ["cred_home"] } })
  })

  test("falls back when the account can't sign in", async () => {
    const { accounts, notices } = harness({ broken: ["cred_home"] })
    await accounts.set("root", "anthropic", "cred_home")
    expect(await accounts.pinned("root", "anthropic")).toBeUndefined()
    expect(notices).toHaveLength(1)
  })

  test("keeps an account whose sign-in ended in the order, so the thread returns after a new one", async () => {
    const { accounts, sessions, integration } = harness({ ended: ["cred_home"], left: { cred_home: 50, cred_third: 50 } })
    integration.connections.push(third as never)
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyBackupAccounts: { anthropic: ["cred_third", "cred_api"] },
    }
    expect((await accounts.pinned("root", "anthropic"))?.connection.label).toBe("Third")
    expect(sessions.get("root")?.metadata).toEqual({
      sessionAccount: { anthropic: "cred_third" },
      tallyBackupAccounts: { anthropic: ["cred_api"] },
      tallyPreferredAccounts: { anthropic: ["cred_home"] },
    })
  })

  test("keeps the pin as it is when only a signed-out default is left", async () => {
    const { accounts, sessions, integration, notices } = harness({ signedOut: ["cred_work"], left: { cred_work: 50, cred_third: 0 } })
    integration.connections = [work, third as never]
    const metadata = {
      sessionAccount: { anthropic: "cred_gone" },
      tallyBackupAccounts: { anthropic: ["cred_third"] },
    }
    sessions.get("root")!.metadata = metadata
    expect(await accounts.pinned("root", "anthropic")).toBeUndefined()
    expect(sessions.get("root")?.metadata).toEqual(metadata)
    expect(notices).toHaveLength(0)
  })

  test("keeps the pin as it is when the default fails to sign in just now", async () => {
    for (const backups of [["cred_work"], ["cred_third"]]) {
      const { accounts, sessions, integration, notices } = harness({ ended: ["cred_work"], left: { cred_work: 50, cred_third: 0 } })
      integration.connections = [work, third as never]
      const metadata = {
        sessionAccount: { anthropic: "cred_gone" },
        tallyBackupAccounts: { anthropic: backups },
      }
      sessions.get("root")!.metadata = metadata
      expect(await accounts.pinned("root", "anthropic")).toBeUndefined()
      expect(sessions.get("root")?.metadata).toEqual(metadata)
      expect(notices).toHaveLength(0)
    }
  })

  test("uses the first backup that can sign in, right away and with one notice", async () => {
    const { accounts, sessions, integration, notices } = harness({ broken: ["cred_home"] })
    integration.connections.push(third as never)
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_gone" },
      tallyBackupAccounts: { anthropic: ["cred_home", "cred_third"] },
    }
    expect((await accounts.pinned("child", "anthropic"))?.connection.label).toBe("Third")
    expect(notices).toHaveLength(1)
  })

  test("carries on with the default through a sign-in outage and keeps the backups", async () => {
    const { accounts, sessions, integration, notices } = harness({ broken: ["cred_home", "cred_third"] })
    integration.connections.push(third as never)
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyBackupAccounts: { anthropic: ["cred_third"] },
    }
    expect((await accounts.pinned("child", "anthropic"))?.connection.label).toBe("Work")
    expect(sessions.get("root")?.metadata).toEqual({
      sessionAccount: { anthropic: "cred_work" },
      tallyBackupAccounts: { anthropic: ["cred_third"] },
    })
    expect(notices.map((item) => item.description)).toEqual([
      'Anthropic account "Personal" couldn\'t sign in. This thread now uses the default account, "Work".',
    ])
  })

  test("skips used-up backups, and takes an API key only when no subscription is left", async () => {
    const move = async (left?: Record<string, number>) => {
      const { accounts, sessions, integration } = harness({ left })
      integration.connections.push(third as never)
      sessions.get("root")!.metadata = {
        sessionAccount: { anthropic: "cred_home" },
        tallyBackupAccounts: { anthropic: ["cred_api", "cred_third"] },
      }
      expect(await accounts.fallBack("root", "anthropic", home, "is out of usage")).toBe(true)
      return (await accounts.pinned("root", "anthropic"))?.connection.label
    }
    expect(await move()).toBe("Third")
    expect(await move({ cred_third: 50 })).toBe("Third")
    // Tally's failover threshold counts as used up.
    expect(await move({ cred_third: 9 })).toBe("API")
    expect(await move({ cred_third: 9, cred_api: 0 })).toBe("Work")
  })

  test("follows an API-key default instead of pinning the thread to it", async () => {
    const { accounts, sessions, integration } = harness({ left: { cred_work: 0 } })
    integration.connections = [api, work, home]
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyBackupAccounts: { anthropic: ["cred_work"] },
    }
    expect(await accounts.fallBack("root", "anthropic", home, "is out of usage")).toBe(true)
    // Personal still seems to have allowance, so the server would send the thread straight back to it.
    expect(sessions.get("root")?.metadata).toEqual({ tallyPreferredAccounts: { anthropic: ["cred_work"] } })
    expect(await accounts.pinned("root", "anthropic")).toBeUndefined()
    await accounts.set("root", "anthropic", null)
    expect(sessions.get("root")?.metadata).toEqual({})
  })

  test("keeps used-up accounts in order, so the thread can return to them", async () => {
    const { accounts, sessions, integration } = harness({ left: { cred_home: 2, cred_third: 3, cred_work: 50 } })
    integration.connections.push(third as never)
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyBackupAccounts: { anthropic: ["cred_third", "cred_api"] },
    }
    await accounts.fallBack("root", "anthropic", home, "is out of usage")
    expect(sessions.get("root")?.metadata).toEqual({
      sessionAccount: { anthropic: "cred_api" },
      tallyPreferredAccounts: { anthropic: ["cred_home", "cred_third"] },
    })
    await accounts.fallBack("root", "anthropic", api, "is out of credit")
    expect(sessions.get("root")?.metadata).toEqual({
      sessionAccount: { anthropic: "cred_work" },
      tallyPreferredAccounts: { anthropic: ["cred_home", "cred_third"] },
    })
  })

  test("keeps the order when it falls back to a default that is in it", async () => {
    const { accounts, sessions } = harness({ left: { cred_work: 0, cred_home: 0 } })
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyPreferredAccounts: { anthropic: ["cred_work"] },
    }
    await accounts.fallBack("root", "anthropic", home, "is out of usage")
    expect(sessions.get("root")?.metadata).toEqual({
      sessionAccount: { anthropic: "cred_work" },
      tallyBackupAccounts: { anthropic: ["cred_home"] },
    })
  })

  test("returns to a preferred account that has usage again before it takes an API key", async () => {
    const move = async (left?: Record<string, number>) => {
      const { accounts, sessions, notices } = harness({ left })
      sessions.get("root")!.metadata = {
        sessionAccount: { anthropic: "cred_home" },
        tallyBackupAccounts: { anthropic: ["cred_api"] },
        tallyPreferredAccounts: { anthropic: ["cred_work"] },
      }
      await accounts.fallBack("root", "anthropic", home, "is out of usage")
      return { notice: notices[0]?.description, ...sessions.get("root")?.metadata } as Record<string, unknown>
    }
    expect(await move({ cred_work: 100, cred_home: 0 })).toEqual({
      sessionAccount: { anthropic: "cred_work" },
      tallyBackupAccounts: { anthropic: ["cred_home", "cred_api"] },
      notice: 'Anthropic account "Personal" is out of usage. This thread now uses "Work" again.',
    })
    // Without a reading well above the threshold, the account it left is still used up.
    const onKey = { sessionAccount: { anthropic: "cred_api" }, tallyPreferredAccounts: { anthropic: ["cred_work", "cred_home"] } }
    expect(await move({ cred_work: 12, cred_home: 0 })).toMatchObject(onKey)
    expect(await move()).toMatchObject({ ...onKey, tallyPreferredAccounts: { anthropic: ["cred_work"] } })
  })

  test("uses an API key that is ahead of the account in the order", async () => {
    const { accounts, sessions } = harness({ left: { cred_work: 0, cred_home: 0 } })
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyPreferredAccounts: { anthropic: ["cred_work", "cred_api"] },
    }
    await accounts.fallBack("root", "anthropic", home, "is out of usage")
    expect(sessions.get("root")?.metadata).toEqual({
      sessionAccount: { anthropic: "cred_api" },
      tallyBackupAccounts: { anthropic: ["cred_home"] },
      tallyPreferredAccounts: { anthropic: ["cred_work"] },
    })
  })

  test("keeps a skipped API key in its place", async () => {
    const { accounts, sessions, integration } = harness({ left: { cred_home: 0, cred_third: 50 } })
    integration.connections.push(third as never)
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyBackupAccounts: { anthropic: ["cred_api", "cred_third"] },
    }
    await accounts.fallBack("root", "anthropic", home, "is out of usage")
    expect(sessions.get("root")?.metadata).toEqual({
      sessionAccount: { anthropic: "cred_third" },
      tallyPreferredAccounts: { anthropic: ["cred_home", "cred_api"] },
    })
  })

  test("lets the thread leave an API key it took when the first account was removed", async () => {
    const { accounts, sessions } = harness({ left: { cred_home: 0 } })
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_gone" },
      tallyBackupAccounts: { anthropic: ["cred_api", "cred_home"] },
    }
    expect((await accounts.pinned("root", "anthropic"))?.connection.label).toBe("API")
    // The removed account keeps its place for its next login.
    expect(sessions.get("root")?.metadata).toEqual({
      sessionAccount: { anthropic: "cred_api" },
      tallyPreferredAccounts: { anthropic: ["cred_gone"] },
      tallyBackupAccounts: { anthropic: ["cred_home"] },
    })
  })

  test("respects a pin that a person replaced while it was choosing", async () => {
    const { accounts, sessions, integration } = harness({ left: { cred_home: 0, cred_third: 50 } })
    integration.connections.push(third as never)
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyBackupAccounts: { anthropic: ["cred_third"] },
    }
    const moved = accounts.fallBack("root", "anthropic", home, "is out of usage")
    await accounts.set("root", "anthropic", "cred_home")
    expect(await moved).toBe(true)
    expect(sessions.get("root")?.metadata?.sessionAccount).toBeUndefined()
  })

  test("falls back when the default changes to a different kind of login", async () => {
    const { accounts, integration, notices } = harness({ id: "openai" })
    await accounts.set("root", "openai", "cred_home")
    integration.connections = [api, work, home]
    expect(await accounts.pinned("root", "openai")).toBeUndefined()
    expect(notices).toHaveLength(1)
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
      tallyPreferredAccounts: { anthropic: ["cred_gone"] },
    })
    expect(notices.map((item) => item.description)).toEqual([
      'Anthropic account "Personal" is out of usage. This thread now uses its backup, "Third".',
    ])
    await accounts.fallBack("root", "anthropic", third, "is out of usage")
    await accounts.fallBack("root", "anthropic", api, "is out of credit")
    expect(sessions.get("root")?.metadata).toEqual({
      other: 1,
      sessionAccount: { openai: "gpt" },
      tallyPreferredAccounts: { anthropic: ["cred_gone"] },
    })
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

describe("T3 Code delegates", () => {
  /** `root` delegated to `helper`, whose subagent `inner` delegated to `deep`. */
  const delegates = (t3: string) => {
    const result = harness({ t3 })
    for (const id of ["helper", "deep", "fork", "launched"]) result.sessions.set(id, { id })
    result.sessions.set("inner", { id: "inner", parentID: "helper" })
    result.sessions.set("native", { id: "native", parentID: "deep" })
    result.integration.connections.push(third as never)
    const uses = async (id: string) => (await result.accounts.pinned(id, "anthropic"))?.connection.label
    return { ...result, uses }
  }
  const threads: Record<string, T3Thread> = {
    parent: { sessions: ["lost", "root"] },
    helper: { sessions: ["helper"], parent: "parent" },
    inner: { sessions: ["inner"], parent: "helper" },
    deep: { sessions: ["deep"], parent: "inner" },
    fork: { sessions: ["fork"], parent: "parent", relationship: "fork" },
    launched: { sessions: ["launched"] },
  }

  test("use the nearest pin above them and follow it, in both of T3 Code's layouts", async () => {
    for (const data of ["userdata", "serve/userdata"]) {
      const { accounts, uses } = delegates(t3Code(threads, data))
      await accounts.set("root", "anthropic", "cred_home")
      const below = await Promise.all(["helper", "inner", "deep", "native"].map(uses))
      expect(below).toEqual(["Personal", "Personal", "Personal", "Personal"])
      expect(await Promise.all(["fork", "launched"].map(uses))).toEqual([undefined, undefined])
      expect((await accounts.list("deep"))[0]?.pinned).toBe("cred_home")

      await accounts.set("root", "anthropic", "cred_third")
      expect(await uses("deep")).toBe("Third")
      await accounts.set("helper", "anthropic", "cred_api")
      expect(await Promise.all(["root", "helper", "deep"].map(uses))).toEqual(["Third", "API", "API"])
      expect(await accounts.set("helper", "anthropic", null)).toBe(
        'For Anthropic, this thread uses its parent thread\'s account, "Third".',
      )
      expect(await uses("deep")).toBe("Third")
    }
  })

  test("move their parent's pin to its backup, with one notice there", async () => {
    const { accounts, sessions, notices, uses } = delegates(t3Code(threads))
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyBackupAccounts: { anthropic: ["cred_third"] },
    }
    const refused = ["deep", "helper"].map((id) => accounts.fallBack(id, "anthropic", home, "is out of usage"))
    expect(await Promise.all(refused)).toEqual([true, true])
    expect(await Promise.all(["root", "helper", "deep"].map(uses))).toEqual(["Third", "Third", "Third"])
    expect(sessions.get("deep")?.metadata).toBeUndefined()
    expect(notices.map(({ sessionID }) => sessionID)).toEqual(["root"])
  })

  test("return to their parent's pin when their own account fails without a backup", async () => {
    const { accounts, notices, uses } = delegates(t3Code(threads))
    await accounts.set("root", "anthropic", "cred_third")
    await accounts.set("helper", "anthropic", "cred_home")
    expect(await accounts.fallBack("helper", "anthropic", home, "is out of usage")).toBe(true)
    expect(await uses("helper")).toBe("Third")
    expect(notices.map((item) => [item.sessionID, item.description])).toEqual([
      ["helper", 'Anthropic account "Personal" is out of usage. This thread now uses its parent thread\'s account, "Third".'],
    ])
  })

  test("report only the parent's move when both are pinned to the refused account", async () => {
    const { accounts, sessions, notices, uses } = delegates(t3Code(threads))
    sessions.get("root")!.metadata = {
      sessionAccount: { anthropic: "cred_home" },
      tallyBackupAccounts: { anthropic: ["cred_third"] },
    }
    await accounts.set("helper", "anthropic", "cred_home")
    // The request, and its retry.
    for (let attempt = 0; attempt < 2; attempt++)
      expect(await accounts.fallBack("helper", "anthropic", home, "is out of usage")).toBe(true)
    expect(await uses("helper")).toBe("Third")
    expect(notices.map(({ sessionID }) => sessionID)).toEqual(["root"])
  })

  test("use the default when T3 Code or a parent's session is missing, its tables are different or its threads form a loop", async () => {
    const changed = t3Code(threads)
    const db = new DatabaseSync(join(changed, "userdata", "statev2.sqlite"))
    db.exec("DROP TABLE orchestration_v2_projection_threads")
    db.close()
    const deleted = t3Code({ parent: { sessions: ["gone"] }, helper: { sessions: ["helper"], parent: "parent" } })
    const loop = t3Code({ one: { sessions: ["helper"], parent: "two" }, two: { sessions: [], parent: "one" } })
    for (const t3 of [changed, deleted, loop, join(temporary, "absent")]) {
      const { accounts, notices, uses } = delegates(t3)
      await accounts.set("root", "anthropic", "cred_home")
      expect(await Promise.all(["root", "helper"].map(uses))).toEqual(["Personal", undefined])
      expect(notices).toHaveLength(0)
    }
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
