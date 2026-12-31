import type { Login, State, Subscription, Window } from "./tally.ts"

/** The time every fixture is relative to. */
export const NOW = Date.parse("2026-12-25T12:00:00Z")
const at = (hours: number) => new Date(NOW + hours * 3_600_000).toISOString()

const window = (id: string, label: string, remainingPercent: number, hours: number): Window => ({
  id,
  label,
  scope: "account",
  overview: true,
  durationSeconds: null,
  usedPercent: 100 - remainingPercent,
  remainingPercent,
  resetsAt: at(hours),
  observedAt: at(0),
  resetPassed: false,
  runsOutAt: null,
})

const subscription = (id: string, name: string, windows: Window[]): Subscription => ({
  id,
  provider: "anthropic",
  kind: "subscription",
  name,
  identified: true,
  plan: "Max",
  usage: { windows, extraUsage: null, credits: null, resetsAvailable: null },
  reading: { observedAt: at(0), nextAttemptAt: null, stale: false, error: null },
  color: 0,
  merged: [],
  warmup: null,
  lastReset: null,
})

const login = (id: string, subscriptionId: string, label: string, active = false): Login => ({
  id,
  subscriptionId,
  integration: "anthropic",
  label,
  active,
  needsSignIn: false,
  notice: null,
})

/** Two linked machines signed in to the same two subscriptions, and an API key on one of them. */
export function fixture(): State {
  return {
    schemaVersion: 1,
    generatedAt: at(0),
    machineId: "machine_mac",
    machines: [
      {
        id: "machine_box",
        name: "devbox",
        defaultName: "guhost01",
        icon: "server",
        os: "linux",
        version: "2.0.0",
        connection: "online",
        lastSeenAt: at(0),
        problem: null,
        openCode: { readAt: at(0), error: null },
        logins: [login("box_work", "sub_work", "Work"), login("box_home", "sub_home", "Personal", true)],
        failover: [],
      },
      {
        id: "machine_mac",
        name: "mac",
        defaultName: "mac",
        icon: "laptop",
        os: "darwin",
        version: "2.0.0",
        connection: "local",
        lastSeenAt: null,
        problem: null,
        openCode: { readAt: at(0), error: null },
        logins: [
          login("mac_work", "sub_work", "Work", true),
          login("mac_home", "sub_home", "Personal"),
          login("mac_key", "sub_key", "Key"),
        ],
        failover: [],
      },
    ],
    subscriptions: [
      subscription("sub_work", "work@example.com", [
        window("session", "5-hour", 42.4, 2.5),
        window("weekly_all", "Weekly", 80, 50),
        { ...window("weekly_scoped:opus", "Opus", 3, 50), scope: "model", overview: false },
      ]),
      subscription("sub_home", "home@example.com", [window("session", "5-hour", 100, 5)]),
      { ...subscription("sub_key", "API key", []), kind: "api_key", plan: null, usage: null },
    ],
    pins: [],
  }
}
