import type { Login, Machine, State, Subscription, Window } from "./tally.ts"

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

export const subscriptionOf = (state: State, login: Login): Subscription | undefined =>
  state.subscriptions.find(({ id, merged }) => id === login.subscriptionId || merged.some((other) => other.id === login.subscriptionId))

/** What is left of the account-wide window closest to its limit, such as "42% left, resets in 2h 10m". */
export function tightest(subscription: Subscription | undefined, now: number): string | undefined {
  if (subscription?.kind === "api_key") return "API key"
  let least: Window | undefined
  for (const window of subscription?.usage?.windows ?? []) {
    if (window.scope !== "account" || window.resetPassed || window.remainingPercent === null) continue
    if (!least || window.remainingPercent < (least.remainingPercent ?? 100)) least = window
  }
  return least && [remaining(least), reset(least, now)].filter(Boolean).join(", ")
}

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
  return [login.label, tightest(subscriptionOf(state, login), now)].filter(Boolean).join(" · ")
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
      `  on ${signedIn.join(", ") || "no machine"}`,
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
      const targets = failover.loginIds.map((id) => machine.logins.find((login) => login.id === id)?.label ?? id)
      facts.push(`${failover.integration} fails over at ${failover.thresholdPercent}% to ${targets.join(", ") || "nothing"}`)
      if (failover.problem) facts.push(failover.problem.message)
    }
    return `- ${machine.name}: ${facts.join("; ")}`
  })

  return ["Accounts:", ...(subscriptions.length ? subscriptions : ["- none"]), "", "Machines:", ...machines].join("\n")
}
