import { afterEach, expect, test } from "bun:test"
import { fixture, NOW } from "./fixture.ts"
import { createOutage } from "./outage.ts"
import type { State } from "./tally.ts"

const HOUR = 3_600_000
const stops: (() => void)[] = []
afterEach(() => {
  for (const stop of stops.splice(0)) stop()
})

/**
 * A root thread with a subagent on a machine whose failover list is Work, then Personal. `left` is what Tally shows as
 * remaining for each. Work resets in 2.5 hours and Personal in 5.
 */
function harness(left: { work: number; home: number }) {
  const state = fixture()
  const machine = state.machines.find(({ id }) => id === state.machineId)!
  const follow = (id: string, pinned = false) => ({ ids: [id], pinned, defaultID: pinned ? "mac_work" : id })
  const world = { now: NOW, order: follow("mac_work"), refreshes: 0, state: state as State | undefined }
  machine.failover = [
    { integration: "anthropic", enabled: true, thresholdPercent: 2, loginIds: ["mac_work", "mac_home"] } as (typeof machine.failover)[number],
  ]
  const show = (percent: Partial<typeof left>) => {
    for (const [name, value] of Object.entries(percent))
      state.subscriptions.find(({ id }) => id === `sub_${name}`)!.usage!.windows[0]!.remainingPercent = value
  }
  show(left)
  const stored = new Map<string, unknown>()
  const ctx = {
    session: {
      get: async ({ sessionID }: { sessionID: string }) => ({
        id: sessionID,
        parentID: sessionID === "child" ? "root" : undefined,
        model: { providerID: "anthropic", id: "opus" },
      }),
    },
    provider: { get: async () => ({ data: { id: "anthropic" } }) },
    integration: { get: async () => ({ data: { id: "anthropic", name: "Anthropic" } }) },
    storage: { get: async (key: string) => stored.get(key), set: async (key: string, value: unknown) => void stored.set(key, value), remove: async (key: string) => void stored.delete(key) },
  }
  const tally = {
    state: async () => {
      if (!world.state) throw new Error("Tally is not running")
      return structuredClone(world.state)
    },
    refresh: async () => {
      world.refreshes++
      return structuredClone(state)
    },
  }
  const create = () => {
    const outage = createOutage(ctx as never, tally, { order: async () => world.order }, { now: () => world.now, pollMs: 1 })
    stops.push(outage.stop)
    return outage
  }
  const outage = create()
  const refuse = (attempt: number, sessionID = "root") =>
    outage.hold({ sessionID, integrationID: "anthropic", loginID: "mac_work", attempt })
  const pass = (ms: number) => void (world.now += ms)
  return { world, follow, state, machine, show, outage, create, refuse, pass }
}

const settled = async (promise: Promise<unknown>) => (await Promise.race([promise.then(() => "done"), Bun.sleep(20)])) === "done"

test("tells a thread once per outage when usage is back, and never its subagents", async () => {
  const { outage, create, state, show, pass } = harness({ work: 2, home: 1 })
  expect(await outage.notices("child", false)).toEqual([])
  const [notice, ...others] = await outage.notices("root", false)
  expect(others).toEqual([])
  expect(notice!.description).toStartWith("Every Anthropic account this thread can use is nearly out of usage. It is back at ")
  expect(notice!.description).toEndWith(", in 2h 30m.")
  expect(notice!.text).toContain("save your work")

  // The next step, and a restarted OpenCode.
  expect(await outage.notices("root", false)).toEqual([])
  expect(await create().notices("root", true)).toEqual([])

  pass(2.5 * HOUR)
  show({ work: 100 })
  expect(await outage.notices("root", false)).toEqual([])
  // Work runs out again, an hour before Personal's reset.
  pass(1.5 * HOUR)
  show({ work: 0 })
  state.subscriptions[0]!.usage!.windows[0]!.resetsAt = new Date(NOW + 7.5 * HOUR).toISOString()
  expect((await outage.notices("root", false))[0]!.description).toEndWith(", in 1h.")
})

test("tells it again when usage came back early and ran out again", async () => {
  const { outage, show, pass } = harness({ work: 0, home: 0 })
  const count = async (work: number) => {
    show({ work })
    pass(1)
    return (await outage.notices("root", false)).length
  }
  expect(await count(0)).toBe(1)
  // Two readings of one limit can differ by a fraction of a percent.
  expect(await count(3)).toBe(0)
  expect(await count(0)).toBe(0)
  expect(await count(100)).toBe(0)
  expect(await count(0)).toBe(1)
})

test("says nothing while a thread can go on without paying", async () => {
  const quiet = async (change: (world: ReturnType<typeof harness>) => void) => {
    const world = harness({ work: 1, home: 1 })
    change(world)
    return world.outage.notices("root", false)
  }
  expect(await quiet(({ show }) => show({ home: 3 }))).toEqual([])
  // Paid extra usage keeps requests going, and overage-guard asks about it.
  expect(await quiet(({ state }) => void (state.subscriptions[0]!.usage!.extraUsage = { enabled: true } as never))).toEqual([])
  expect(await quiet(({ world, follow }) => void (world.order = follow("mac_key")))).toEqual([])
  expect(await quiet(({ world }) => void (world.state = undefined))).toEqual([])
  // An account the thread may not use, and a key, are no room.
  const alone = ({ machine, show }: ReturnType<typeof harness>) => {
    machine.failover[0]!.enabled = false
    show({ home: 100 })
  }
  expect(await quiet(alone)).toHaveLength(1)
  expect(await quiet(({ machine }) => void machine.failover[0]!.loginIds.push("mac_key"))).toHaveLength(1)
})

test("a sleeping failover account is available at wake time, or immediately as a pin backup", async () => {
  const { machine, outage, refuse, world, pass } = harness({ work: 0, home: 100 })
  machine.failover[0]!.sleepingUntil = new Date(NOW + 2 * HOUR).toISOString()
  expect((await outage.notices("root", false))[0]!.description).toEndWith(", in 2h.")
  expect(await refuse(11)).toBe(2 * HOUR + 60_000)
  world.order = { ids: ["mac_work", "mac_home"], defaultID: "mac_work", pinned: true }
  pass(1)
  expect(await outage.notices("pinned", false)).toEqual([])
})

test("holds a refused request until its account has usage, then says how long that took", async () => {
  const { outage, refuse, pass, show } = harness({ work: 0, home: 0 })
  // Nothing is announced meanwhile, because that would start T3 Code's ten minutes.
  const held = refuse(2)
  expect(await settled(held)).toBe(false)
  pass(2 * HOUR)
  expect(await settled(held)).toBe(false)
  show({ work: 100 })
  pass(1)
  expect(await held).toBeWithin(5_000, 15_000)
  const [notice] = await outage.notices("root", false)
  expect(notice!.description).toBe("Usage is back. This thread waited 2h for it.")
  expect(await outage.notices("root", false)).toEqual([])
})

test("holds a request that is refused right after a reading with usage left", async () => {
  const { outage, refuse, show } = harness({ work: 5, home: 0 })
  await outage.notices("root", false)
  show({ work: 0 })
  expect(await settled(refuse(2))).toBe(false)
})

test("tries again after the reset when Tally has stopped", async () => {
  const { refuse, pass, world } = harness({ work: 0, home: 0 })
  const held = refuse(2)
  expect(await settled(held)).toBe(false)
  world.state = undefined
  pass(2.5 * HOUR)
  expect(await settled(held)).toBe(false)
  pass(60_000)
  expect(await held).toBeWithin(5_000, 15_000)
})

test("announces waits past T3 Code's ten minutes once a retry was announced, the last one until the reset", async () => {
  const { refuse } = harness({ work: 0, home: 0 })
  expect(await refuse(3)).toBe(11 * 60_000)
  expect(await refuse(10)).toBe(11 * 60_000)
  expect(await refuse(11)).toBe(2.5 * HOUR + 60_000)
})

test("goes on with the account the server moves the thread to", async () => {
  const { refuse, show, pass, world, follow } = harness({ work: 0, home: 0 })
  const held = refuse(2)
  show({ home: 100 })
  pass(1)
  expect(await settled(held)).toBe(false)
  world.order = follow("mac_home")
  expect(await held).toBeWithin(5_000, 15_000)
  // Refused just before the move.
  expect(await refuse(2, "child")).toBe(0)
})

test("goes on when a pinned thread can fall back to a default account that changed", async () => {
  const { refuse, show, pass, world } = harness({ work: 0, home: 0 })
  world.order = { ids: ["mac_home"], pinned: true, defaultID: "mac_home" }
  const held = refuse(2)
  // Work has usage again before the Tally server makes it the default.
  show({ work: 100 })
  pass(1)
  expect(await settled(held)).toBe(false)
  world.order = { ...world.order, defaultID: "mac_work" }
  expect(await held).toBeWithin(5_000, 15_000)
})

test("goes on with an API key that a person picks meanwhile", async () => {
  const { refuse, world, follow } = harness({ work: 0, home: 0 })
  const held = refuse(2)
  expect(await settled(held)).toBe(false)
  world.order = follow("mac_key")
  expect(await held).toBeWithin(5_000, 15_000)
})

test("doesn't count on an account a pinned thread can't reach on its last attempt", async () => {
  const { refuse, world, follow } = harness({ work: 0, home: 0 })
  // Pinned to Personal, while Work is the default and in the failover list, and resets first.
  world.order = follow("mac_home", true)
  expect(await refuse(11)).toBe(5 * HOUR + 60_000)
})

test("leaves a refusal alone when its account isn't out of usage", async () => {
  const { refuse, world } = harness({ work: 40, home: 0 })
  expect(await refuse(2)).toBeUndefined()
  // Tally may just not have read the account since it ran out.
  expect(world.refreshes).toBe(1)
  world.state = undefined
  expect(await refuse(2)).toBeUndefined()

  // Signed out, with usage left everywhere.
  const signedOut = harness({ work: 40, home: 40 })
  signedOut.machine.logins[0]!.needsSignIn = true
  expect(await signedOut.refuse(2)).toBeUndefined()
})

test("tries again when the provider lags behind its own reset", async () => {
  const { refuse, show, pass } = harness({ work: 0, home: 0 })
  const held = refuse(2)
  expect(await settled(held)).toBe(false)
  show({ work: 100 })
  pass(1_000)
  await held
  pass(15_000)
  expect(await refuse(3)).toBeWithin(5_000, 15_000)
  pass(5 * 60_000)
  expect(await refuse(4)).toBeUndefined()
})

test("ends the hold of a thread that has moved on, and every hold when the plugin stops", async () => {
  const { outage, refuse, show, pass } = harness({ work: 0, home: 0 })
  const abandoned = refuse(2)
  expect(await settled(abandoned)).toBe(false)
  await outage.notices("root", true)
  expect(await settled(abandoned)).toBe(true)
  // It left nothing behind for the new step, whose own outage starts afresh.
  show({ work: 100 })
  pass(1)
  expect(await refuse(2)).toBeUndefined()
  show({ work: 0 })
  pass(1)

  const stopped = refuse(2, "child")
  expect(await settled(stopped)).toBe(false)
  outage.stop()
  expect(await settled(stopped)).toBe(true)
})
