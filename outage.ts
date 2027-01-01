import type { Plugin } from "@opencode/plugin"
import { RETURN_MARGIN, type Accounts, type Order } from "./accounts.ts"
import { billsBeyondPlan, duration, hasRoom, subscriptionOf, thisMachine, thresholdOf, usedUp, usedUpWindows } from "./display.ts"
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
// Every delay is announced as a retry, and T3 Code ends a turn ten minutes after its first one unless a single delay is
// at least that long. A first refusal is therefore held without announcing anything, and a later one gets a long delay.
const FIRST_ATTEMPT = 2
const ANNOUNCED_MS = 11 * 60_000
// OpenCode sends a request again at most ten times a step, so the last attempt waits for the reset.
const LAST_ATTEMPT = 11
// How long to wait for an account whose reset isn't known.
const UNKNOWN_RESET_MS = 60 * 60_000
// How long after a hold a refusal still counts as the provider lagging behind its own reset.
const SETTLE_MS = 3 * 60_000
// The Tally server moves a thread to an account that is back within a minute.
const SWITCH_MS = 60_000

const clock = (time: number) =>
  new Date(time).toLocaleString("en-US", { weekday: "short", hour: "numeric", minute: "2-digit", timeZoneName: "short" })

/**
 * The subscriptions on this machine that a thread may use: its own order, the default account, and the failover list once
 * that is on. `unaided` leaves out the ones a pinned thread reaches only through another refusal.
 */
function choices(state: State, integrationID: string, { ids: own, pinned, defaultID }: Order, unaided = false) {
  const machine = thisMachine(state)
  const rule = machine?.failover.find((item) => item.integration === integrationID)
  const ids = new Set([...own, ...(pinned && unaided ? [] : [defaultID])])
  const backups = rule?.enabled && !(pinned && unaided) ? rule.loginIds : []
  return (machine?.logins ?? []).flatMap((login) => {
    const direct = ids.has(login.id)
    if (!direct && !backups.includes(login.id)) return []
    // Only the machine's failover list sleeps. A thread may still have its own pin on one of those accounts.
    const wakes = !direct && rule?.sleepingUntil ? Date.parse(rule.sleepingUntil) : 0
    const subscription = subscriptionOf(state, login)
    return subscription?.kind === "subscription" ? [{ login, subscription, wakes }] : []
  })
}

/** When the first of a thread's used-up subscriptions has usage again. */
function nextReset(state: State, integrationID: string, order: Order, unaided = false): number | undefined {
  const resets = choices(state, integrationID, order, unaided).flatMap(({ login, subscription, wakes }) => {
    if (wakes && hasRoom(state, integrationID, login.id)) return [wakes]
    const windows = login.needsSignIn ? [] : usedUpWindows(subscription, thresholdOf(state, integrationID))
    const last = Math.max(...windows.map(({ resetsAt }) => Date.parse(resetsAt ?? "")))
    return Number.isFinite(last) ? [Math.max(last, wakes)] : []
  })
  return resets.length ? Math.min(...resets) : undefined
}

/**
 * Whether every account a thread may use is nearly out. API keys don't count as room. An account that bills beyond its
 * plan is never refused, so a thread on one can keep working.
 */
function isOut(state: State, integrationID: string, order: Order): boolean {
  const all = choices(state, integrationID, order)
  const current = all.find(({ login }) => login.id === order.ids[0])
  if (!current || billsBeyondPlan(current.subscription)) return false
  return all.every(({ login, wakes }) => wakes || hasRoom(state, integrationID, login.id) === false)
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
    const key = `outage/${integrationID}/${sessionID}`
    const told = await ctx.storage.get(key)
    // A switch or a spent reset can end an outage early, and the next one deserves its own message.
    const isOver = choices(state, integrationID, order).some(({ login, wakes }) => !wakes && hasRoom(state, integrationID, login.id, RETURN_MARGIN))
    if (isOver && told !== undefined) await ctx.storage.remove(key)
    const back = isOut(state, integrationID, order) ? nextReset(state, integrationID, order) : undefined
    if (!back || back <= now()) return []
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
        // OpenCode doesn't tell a hook that its request was stopped, so an old hold can end during a newer step.
        if (steps.get(sessionID) === step) holds.set(sessionID, { from: before?.from ?? from, to: now() + delay })
        return delay
      }
      // Past the provider's lag, and not every thread at once.
      const settled = () => again(5_000 + Math.random() * 10_000)
      /** The account the thread uses now, and whether it has room. */
      const look = async (state: State | undefined) => {
        const order = await accounts.order(sessionID, integrationID).catch((): Order => ({ ids: [], pinned: false }))
        const [id] = order.ids
        return { id, room: state && id ? hasRoom(state, integrationID, id) : undefined, order }
      }

      let state = await read()
      let current = await look(state)
      // An account without a reading, such as an API key a person picked, is worth a try.
      const hasMoved = ({ id, room }: typeof current, from = loginID) => !!id && !!from && id !== from && room !== false
      if (current.room && !hasMoved(current)) {
        // Tally may not have read the account since it ran out.
        latest = { at: now(), state: tally.refresh().catch(() => undefined) }
        state = await latest.state
        current = await look(state)
      }
      if (hasMoved(current)) return 0
      if (current.room !== false || !state) return before && from - before.to < SETTLE_MS ? settled() : undefined
      // A signed-out account has no room either, but only usage comes back by itself.
      const threshold = thresholdOf(state, integrationID)
      if (!choices(state, integrationID, current.order).some(({ subscription, wakes }) => !wakes && usedUp(subscription, threshold))) return undefined
      const reset = nextReset(state, integrationID, current.order, true) ?? from + UNKNOWN_RESET_MS
      if (attempt > FIRST_ATTEMPT)
        return again(attempt < LAST_ATTEMPT ? ANNOUNCED_MS : Math.max(ANNOUNCED_MS, reset - from + SWITCH_MS))
      // The reset ends the hold even if Tally can't be read by then.
      while (!stopped && steps.get(sessionID) === step && now() < reset + SWITCH_MS) {
        state = await read()
        const next = await look(state)
        // The request is refused once more on the pinned account, which moves the thread to the default one.
        const { pinned, defaultID } = next.order
        const canFallBack = state && pinned && defaultID && hasRoom(state, integrationID, defaultID)
        if (next.room || hasMoved(next, current.id) || canFallBack) break
        await sleep()
      }
      return settled()
    },

    stop() {
      stopped = true
      for (const wake of sleeping) wake()
    },
  }
}
