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
  const world = { now: NOW, order: ["mac_work"], refreshes: 0, state: state as State | undefined }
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
    storage: { get: async (key: string) => stored.get(key), set: async (key: string, value: unknown) => void stored.set(key, value) },
  }
  const tally = {
    state: async () => {
      if (!world.state) throw new Error("Tally is not running")
      return world.state
    },
    refresh: async () => {
      world.refreshes++
      return state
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
  return { world, state, machine, show, outage, create, refuse, pass }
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

test("says nothing while a thread can go on without paying", async () => {
  const quiet = async (change: (world: ReturnType<typeof harness>) => void) => {
    const world = harness({ work: 1, home: 1 })
    change(world)
    return world.outage.notices("root", false)
  }
  expect(await quiet(({ show }) => show({ home: 3 }))).toEqual([])
  // Paid extra usage keeps requests going, and overage-guard asks about it.
  expect(await quiet(({ state }) => void (state.subscriptions[0]!.usage!.extraUsage = { enabled: true } as never))).toEqual([])
  expect(await quiet(({ world }) => void (world.order = ["mac_key"]))).toEqual([])
  expect(await quiet(({ world }) => void (world.state = undefined))).toEqual([])
  // An account the thread may not use, and a key, are no room.
  const alone = ({ machine, show }: ReturnType<typeof harness>) => {
    machine.failover[0]!.enabled = false
    show({ home: 100 })
  }
  expect(await quiet(alone)).toHaveLength(1)
  expect(await quiet(({ machine }) => void machine.failover[0]!.loginIds.push("mac_key"))).toHaveLength(1)
})

test("holds a refused request until its account has usage, then says how long that took", async () => {
  const { outage, refuse, pass, show } = harness({ work: 0, home: 0 })
  // The first refusal goes straight back, so OpenCode and T3 Code show that the thread is retrying.
  expect(await refuse(2)).toBe(1_000)
  const held = refuse(3)
  expect(await settled(held)).toBe(false)
  pass(10 * 60_000)
  show({ work: 100 })
  expect(await held).toBeWithin(5_000, 15_000)
  const [notice] = await outage.notices("root", false)
  expect(notice!.description).toBe("Usage is back. This thread waited 10m for it.")
  expect(await outage.notices("root", false)).toEqual([])
})

test("lets go within T3 Code's 15 minutes, and sleeps until the reset on the last attempt", async () => {
  const { refuse, pass } = harness({ work: 0, home: 0 })
  await refuse(2)
  const held = refuse(3)
  expect(await settled(held)).toBe(false)
  pass(14 * 60_000)
  expect(await held).toBe(1_000)
  const minutes = 2.5 * 60 - 14
  expect(await refuse(11)).toBeWithin((minutes + 1) * 60_000, (minutes + 2) * 60_000)
})

test("goes on with the account the server moves the thread to", async () => {
  const { refuse, show, world } = harness({ work: 0, home: 0 })
  await refuse(2)
  const held = refuse(3)
  show({ home: 100 })
  expect(await settled(held)).toBe(false)
  world.order = ["mac_home"]
  expect(await held).toBeWithin(5_000, 15_000)
  // Refused just before the move.
  expect(await refuse(2, "child")).toBe(0)
})

test("leaves a refusal alone when its account isn't out of usage", async () => {
  const { refuse, world } = harness({ work: 40, home: 0 })
  expect(await refuse(2)).toBeUndefined()
  // Tally may just not have read the account since it ran out.
  expect(world.refreshes).toBe(1)
  world.order = ["mac_key"]
  expect(await refuse(2)).toBeUndefined()
  world.state = undefined
  expect(await refuse(2)).toBeUndefined()
})

test("tries again when the provider lags behind its own reset", async () => {
  const { refuse, show, pass } = harness({ work: 0, home: 0 })
  await refuse(2)
  show({ work: 100 })
  pass(1_000)
  expect(await refuse(3)).toBeWithin(5_000, 15_000)
  pass(5 * 60_000)
  expect(await refuse(4)).toBeUndefined()
})

test("ends the hold of a thread that has moved on, and every hold when the plugin stops", async () => {
  const { outage, refuse } = harness({ work: 0, home: 0 })
  await refuse(2)
  const abandoned = refuse(3)
  expect(await settled(abandoned)).toBe(false)
  await outage.notices("root", true)
  expect(await settled(abandoned)).toBe(true)

  await refuse(2, "child")
  const stopped = refuse(3, "child")
  expect(await settled(stopped)).toBe(false)
  outage.stop()
  expect(await settled(stopped)).toBe(true)
})
