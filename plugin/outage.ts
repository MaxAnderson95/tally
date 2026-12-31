import type { Plugin } from "@opencode/plugin"
import type { Accounts } from "./accounts.ts"
import { billsBeyondPlan, duration, hasRoom, subscriptionOf, thisMachine, thresholdOf, usedUpWindows } from "./display.ts"
import type { State, Tally } from "./tally.ts"

type Context = Pick<Parameters<Plugin.Plugin["setup"]>[0], "integration" | "provider" | "session" | "storage">

/** A message recorded before a step. The agent reads `text`, and the transcript shows `description`. */
interface Notice {
  text: string
  description: string
}

interface Refusal {
  sessionID: string
  integrationID: string
  /** The account that refused, when that is known. */
  loginID?: string
  /** OpenCode's number for the attempt that would follow. */
  attempt: number
}

/**
 * Owns what a thread does when every account it may use is out of usage. Its agent hears once that usage is nearly
 * gone. A refused request then waits in place, so no thread stops and none has to be started again.
 */
export interface Outage {
  /** What to tell a session's agent before its next step. `first` is whether that step starts new work. Never rejects. */
  notices(sessionID: string, first: boolean): Promise<Notice[]>
  /**
   * Holds a refused request while the thread's account, which may change meanwhile, is out of usage. Resolves to the
   * delay to send it again after, or undefined when waiting wouldn't help. Never rejects.
   */
  hold(refusal: Refusal): Promise<number | undefined>
  /** Ends every hold. OpenCode sends those requests again. */
  stop(): void
}

const POLL_MS = 15_000
// OpenCode sends a request again at most ten times a step. T3 Code stops a turn that stays silent for 15 minutes after
// an announced retry. So each hold ends before that, and the last attempt sleeps until the reset.
const LAST_ATTEMPT = 11
const HOLD_MS = 14 * 60_000
// Long enough for OpenCode and T3 Code to show that the thread is waiting to try again.
const ANNOUNCED_MS = 1_000
// How long after a hold a refusal still counts as the provider lagging behind its own reset.
const SETTLE_MS = 3 * 60_000
// The Tally server moves a thread to an account that is back within a minute.
const SWITCH_MS = 60_000

const clock = (time: number) =>
  new Date(time).toLocaleString("en-US", { weekday: "short", hour: "numeric", minute: "2-digit", timeZoneName: "short" })

/** The subscriptions on this machine that a thread may use: its own order, and the failover list once that is on. */
function choices(state: State, integrationID: string, order: string[]) {
  const machine = thisMachine(state)
  const rule = machine?.failover.find((item) => item.integration === integrationID)
  const ids = new Set([...order, ...(rule?.enabled ? rule.loginIds : [])])
  return (machine?.logins ?? []).flatMap((login) => {
    const subscription = ids.has(login.id) ? subscriptionOf(state, login) : undefined
    return subscription?.kind === "subscription" ? [{ login, subscription }] : []
  })
}

/** When the first of a thread's used-up subscriptions has usage again. */
function nextReset(state: State, integrationID: string, order: string[]): number | undefined {
  const resets = choices(state, integrationID, order).flatMap(({ login, subscription }) => {
    const windows = login.needsSignIn ? [] : usedUpWindows(subscription, thresholdOf(state, integrationID))
    const last = Math.max(...windows.map(({ resetsAt }) => Date.parse(resetsAt ?? "")))
    return Number.isFinite(last) ? [last] : []
  })
  return resets.length ? Math.min(...resets) : undefined
}

/**
 * Whether every account a thread may use is nearly out. API keys don't count as room. An account that bills beyond its
 * plan is never refused, so a thread on one can keep working.
 */
function isOut(state: State, integrationID: string, order: string[]): boolean {
  const all = choices(state, integrationID, order)
  const current = all.find(({ login }) => login.id === order[0])
  if (!current || billsBeyondPlan(current.subscription)) return false
  return all.every(({ login }) => hasRoom(state, integrationID, login.id) === false)
}

export function createOutage(
  ctx: Context,
  tally: Pick<Tally, "state" | "refresh">,
  accounts: Pick<Accounts, "order">,
  { now = Date.now, pollMs = POLL_MS }: { now?: () => number; pollMs?: number } = {},
): Outage {
  // The hold a session's current step has been through. `to` is when its request goes out again.
  const holds = new Map<string, { from: number; to: number }>()
  // A new step means that whatever the session still waited for was stopped.
  const steps = new Map<string, number>()
  const sleeping = new Set<() => void>()
  let stopped = false

  // Every step and every held request reads the state.
  let latest: { at: number; state: Promise<State | undefined> } | undefined
  const read = () => {
    if (!latest || now() - latest.at >= pollMs) latest = { at: now(), state: tally.state().catch(() => undefined) }
    return latest.state
  }

  const sleep = () =>
    new Promise<void>((resolve) => {
      const wake = () => {
        clearTimeout(timer)
        sleeping.delete(wake)
        resolve()
      }
      const timer = setTimeout(wake, pollMs)
      sleeping.add(wake)
    })

  /** Tells a thread once per outage that usage is nearly gone. Its subagents share the thread, so only the root hears it. */
  const warning = async (sessionID: string): Promise<Notice[]> => {
    const { parentID, model } = await ctx.session.get({ sessionID })
    if (parentID || !model) return []
    const { data: provider } = await ctx.provider.get({ providerID: model.providerID })
    const integrationID = provider.integrationID ?? model.providerID
    const state = await read()
    if (!state) return []
    const order = await accounts.order(sessionID, integrationID)
    const back = isOut(state, integrationID, order) ? nextReset(state, integrationID, order) : undefined
    if (!back || back <= now()) return []
    const key = `outage/${integrationID}/${sessionID}`
    const told = await ctx.storage.get(key)
    if (typeof told === "number" && told > now()) return []
    await ctx.storage.set(key, back)
    const { data: integration } = await ctx.integration.get({ integrationID })
    const message = `Every ${integration.name} account this thread can use is nearly out of usage. It is back at ${clock(back)}, in ${duration(back - now())}.`
    return [
      {
        text: `<usage-notice>${message} Finish the step you are on, then save your work so it can be picked up again, with what is done and what comes next. Tell the user in one sentence. Then keep working: a request that is refused waits and goes through by itself once usage is back, so don't stop for it.</usage-notice>`,
        description: message,
      },
    ]
  }

  return {
    async notices(sessionID, first) {
      const held = holds.get(sessionID)
      holds.delete(sessionID)
      steps.set(sessionID, (steps.get(sessionID) ?? 0) + 1)
      const notices = await warning(sessionID).catch(() => [])
      const length = held ? held.to - held.from : 0
      // New work comes after a person has seen the hold end.
      if (first || length < 60_000) return notices
      const message = `Usage is back. This thread waited ${duration(length)} for it.`
      return [{ text: `<usage-notice>${message} Continue where you left off.</usage-notice>`, description: message }, ...notices]
    },

    async hold({ sessionID, integrationID, loginID, attempt }) {
      const from = now()
      const step = steps.get(sessionID)
      const before = holds.get(sessionID)
      const again = (delay: number) => {
        holds.set(sessionID, { from: before?.from ?? from, to: now() + delay })
        return delay
      }
      // Past the provider's lag, and not every thread at once.
      const settled = () => again(5_000 + Math.random() * 10_000)
      /** The account the thread uses now, and whether it has room. */
      const look = async (state: State | undefined) => {
        const order = await accounts.order(sessionID, integrationID).catch(() => [])
        return { id: order[0], room: state && order[0] ? hasRoom(state, integrationID, order[0]) : undefined, order }
      }

      let state = await read()
      let current = await look(state)
      const refusedBy = (id: string | undefined) => !loginID || id === loginID
      if (current.room && refusedBy(current.id)) {
        // Tally may not have read the account since it ran out.
        state = await tally.refresh().catch(() => undefined)
        current = await look(state)
      }
      if (current.room !== false || !state) {
        if (current.room && !refusedBy(current.id)) return 0
        return before && from - before.to < SETTLE_MS ? settled() : undefined
      }
      if (attempt >= LAST_ATTEMPT) {
        const reset = nextReset(state, integrationID, current.order)
        return reset && again(Math.max(0, reset - now()) + SWITCH_MS + Math.random() * SWITCH_MS)
      }
      if (!before) return again(ANNOUNCED_MS)
      while (!stopped && steps.get(sessionID) === step && now() - from < HOLD_MS) {
        if ((await look(await read())).room) return settled()
        await sleep()
      }
      return again(ANNOUNCED_MS)
    },

    stop() {
      stopped = true
      for (const wake of sleeping) wake()
    },
  }
}
