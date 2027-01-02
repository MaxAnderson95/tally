import type { Login, Machine, State, Subscription, ThreadPin, Window } from "./tally.ts"

/** A length of time in its two largest units. */
export function duration(ms: number): string {
  const minutes = Math.floor(ms / 60_000)
  if (minutes < 1) return "under 1m"
  const parts = [
    [Math.floor(minutes / 1440), "d"],
    [Math.floor(minutes / 60) % 24, "h"],
    [minutes % 60, "m"],
  ] as const
  const first = parts.findIndex(([value]) => value > 0)
  return parts
    .slice(first, first + 2)
    .filter(([value]) => value > 0)
    .map(([value, unit]) => `${value}${unit}`)
    .join(" ")
}

const reset = (window: Window, now: number) =>
  window.resetsAt && !window.resetPassed ? `resets in ${duration(Date.parse(window.resetsAt) - now)}` : undefined

const remaining = (window: Window) => {
  if (window.resetPassed) return "reset, not read since"
  return window.remainingPercent === null ? "unknown" : `${Math.round(window.remainingPercent)}% left`
}

export const thisMachine = (state: State): Machine | undefined => state.machines.find(({ id }) => id === state.machineId)

export const sleepSummary = (until: string) =>
  `Failover sleeping until ${new Date(until).toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit", timeZoneName: "short" })}`

export const subscriptionOf = (state: State, login: Login): Subscription | undefined =>
  state.subscriptions.find(({ id, merged }) => id === login.subscriptionId || merged.some((other) => other.id === login.subscriptionId))

export const quotaOnly = (subscription: Subscription) => subscription.provider === "antigravity"

/** Whether passing the plan's limits costs money: extra usage is on, or there are credits to spend. */
export function billsBeyondPlan({ usage }: Subscription): boolean {
  return !!usage && (!!usage.extraUsage?.enabled || !!usage.credits?.unlimited || Number(usage.credits?.balance) > 0)
}

/**
 * What is left of the account-wide window closest to its limit, such as "42% left, resets in 2h 10m". Where passing a
 * single model's limit costs money, those windows count too.
 */
export function tightest(subscription: Subscription | undefined, now: number): string | undefined {
  if (subscription?.kind === "api_key") return "API key"
  const paid = subscription && billsBeyondPlan(subscription)
  let least: Window | undefined
  for (const window of subscription?.usage?.windows ?? []) {
    if ((window.scope !== "account" && !paid) || window.resetPassed || window.remainingPercent === null) continue
    if (!least || window.remainingPercent < (least.remainingPercent ?? 100)) least = window
  }
  if (!least) return undefined
  const model = least.scope === "account" ? "" : ` for ${least.label}`
  return [`${remaining(least)}${model}`, reset(least, now)].filter(Boolean).join(", ")
}

/** The limits that matter at or below `percent` remaining. A single model's counts only where passing it costs money. */
export function usedUpWindows(subscription: Subscription, percent: number): Window[] {
  const paid = billsBeyondPlan(subscription)
  return (subscription.usage?.windows ?? []).filter(
    ({ scope, resetPassed, remainingPercent }) =>
      (scope === "account" || paid) && !resetPassed && (remainingPercent ?? 100) <= percent,
  )
}

export const usedUp = (subscription: Subscription, percent: number): boolean => usedUpWindows(subscription, percent).length > 0

/** The remaining percentage at which an account counts as used up on this machine. */
export const thresholdOf = (state: State, integrationID: string): number =>
  thisMachine(state)?.failover.find((rule) => rule.integration === integrationID)?.thresholdPercent ?? 0

/**
 * Whether a login on this machine has more than the threshold and `margin` left. False when it is used up or signed out,
 * undefined without a reading to rely on, as for an API key.
 */
export function hasRoom(state: State, integrationID: string, loginID: string, margin = 0): boolean | undefined {
  const login = thisMachine(state)?.logins.find((item) => item.id === loginID)
  if (!login) return undefined
  if (login.needsSignIn) return false
  const subscription = subscriptionOf(state, login)
  if (!subscription?.usage) return undefined
  if (usedUp(subscription, thresholdOf(state, integrationID) + margin)) return false
  // An unused account's token expires, so that error is normal. Any other one means the account may not work.
  const { error } = subscription.reading
  return error && error.code !== "credentials_expired" ? undefined : true
}

/** What a person must do about sign-ins that have ended or soon will, on every machine. */
export const signInNotices = (state: State): string[] =>
  state.machines.flatMap((machine) => machine.logins.flatMap((login) => login.notice ?? []))

/** One line for the account a session uses: its pinned login, else the machine's active one. */
export function usageLine(
  state: State,
  integrationID: string,
  pinnedLoginID: string | undefined,
  now: number,
): string | undefined {
  const logins = thisMachine(state)?.logins.filter(({ integration }) => integration === integrationID) ?? []
  const login = logins.find(({ id }) => id === pinnedLoginID) ?? logins.find(({ active }) => active)
  if (!login) return undefined
  if (login.needsSignIn) return `${login.label} · needs sign-in`
  return [login.label, tightest(subscriptionOf(state, login), now)].filter(Boolean).join(" · ")
}

// The remaining allowance that every Tally client shows as low.
const LOW_PERCENT = 10
const EXTRA_USAGE = "extra usage is on, so it bills beyond the plan"

/** The threads pinned on a machine as compact text for the model, one line each. */
export function pinsText(state: State, machine: Machine, pins: ThreadPin[], now: number): string {
  const name = (id: string) => machine.logins.find((login) => login.id === id)?.label ?? `removed account ${id}`
  const names = (ids: string[]) => ids.map((id) => `"${name(id)}"`).join(", ")
  const lines = pins.map((pin) => {
    const login = machine.logins.find(({ id }) => id === pin.loginId)
    const subscription = login && subscriptionOf(state, login)
    const low = subscription && usedUp(subscription, LOW_PERCENT)
    const follows = !pin.loginId
    const attention = follows ? undefined : !login ? "account removed" : login.needsSignIn ? (login.notice ?? "needs sign-in") : low && "low"
    const facts = [
      attention && `NEEDS ATTENTION: ${attention}`,
      pin.archived && "archived",
      !follows && (tightest(subscription, now) ?? "usage unknown"),
      subscription?.usage?.extraUsage?.enabled && EXTRA_USAGE,
      pin.preferredLoginIds?.length && `returns to ${names(pin.preferredLoginIds)} after a reset`,
      !follows && (pin.backupLoginIds.length ? `backups ${names(pin.backupLoginIds)}` : "no backups"),
      `last active ${duration(now - Date.parse(pin.activeAt))} ago`,
    ].filter(Boolean)
    return `- ${pin.sessionId}${pin.t3ThreadId ? ` (T3 thread ${pin.t3ThreadId})` : ""} "${pin.title}": ${pin.integration} ${follows ? "follows the default account" : `"${name(pin.loginId)}"`}; ${facts.join("; ")}`
  })
  return [`${machine.name}:`, ...(lines.length ? lines : ["- none"])].join("\n")
}

/** Every account and machine as compact text for the model. */
export function statusText(state: State, now: number): string {
  const subscriptions = state.subscriptions.map((subscription) => {
    const { name, kind, plan, usage, reading } = subscription
    const windows = (usage?.windows ?? [])
      .filter(({ overview }) => overview)
      .map((window) => {
        const runsOut = window.runsOutAt && `runs out in ${duration(Date.parse(window.runsOutAt) - now)} at this pace`
        return [`${window.label} ${remaining(window)}`, reset(window, now), runsOut].filter(Boolean).join(", ")
      })
    const facts = kind === "api_key" ? ["no usage limits, billed per token"] : windows.length ? windows : ["usage unknown"]
    if (usage?.resetsAvailable) facts.push(`${usage.resetsAvailable} banked reset${usage.resetsAvailable === 1 ? "" : "s"}`)
    if (usage?.extraUsage?.enabled) facts.push(EXTRA_USAGE)
    if (reading.error) facts.push(`last read failed: ${reading.error.message}`)
    else if (reading.stale && reading.observedAt) facts.push(`read ${duration(now - Date.parse(reading.observedAt))} ago`)

    const signedIn = state.machines.flatMap((machine) =>
      machine.logins
        .filter((login) => subscriptionOf(state, login) === subscription)
        .map((login) => {
          const notes = [login.active && "active", login.needsSignIn && "needs sign-in"].filter(Boolean)
          return `${machine.name} as "${login.label}"${notes.length ? ` (${notes.join(", ")})` : ""}`
        }),
    )
    return [
      `- ${subscription.provider}: ${name}${kind === "api_key" ? " (API key)" : plan ? ` (${plan})` : ""}`,
      `  ${facts.join("; ")}`,
      quotaOnly(subscription) ? "  quota only, cached by T3 Code" : `  on ${signedIn.join(", ") || "no machine"}`,
    ].join("\n")
  })

  const machines = state.machines.map((machine) => {
    const facts: string[] = [machine.id === state.machineId ? "this machine" : machine.connection]
    if (machine.connection === "offline" && machine.lastSeenAt)
      facts.push(`last seen ${duration(now - Date.parse(machine.lastSeenAt))} ago`)
    if (machine.problem) facts.push(machine.problem.message)
    if (machine.openCode.error) facts.push(machine.openCode.error.message)
    for (const failover of machine.failover) {
      if (!failover.enabled) continue
      if (failover.sleepingUntil) {
        facts.push(`${failover.integration}: ${sleepSummary(failover.sleepingUntil)}`)
        continue
      }
      const targets = failover.loginIds.map((id) => machine.logins.find((login) => login.id === id)?.label ?? id)
      facts.push(`${failover.integration} fails over at ${failover.thresholdPercent}% to ${targets.join(", ") || "nothing"}`)
      if (failover.problem) facts.push(failover.problem.message)
    }
    return `- ${machine.name}: ${facts.join("; ")}`
  })

  const notices = signInNotices(state).map((notice) => `- ${notice}`)
  return [
    ...(notices.length ? ["Needs attention:", ...notices, ""] : []),
    "Accounts:",
    ...(subscriptions.length ? subscriptions : ["- none"]),
    "",
    "Machines:",
    ...machines,
  ].join("\n")
}
