import type { ObservedWindow, Tally } from "./tally.ts"

/** Integrations whose responses say how much of the plan is used. */
export const REPORTS_USAGE: ReadonlySet<string> = new Set(["anthropic", "openai"])

const THROTTLE_MS = 10_000
// Failover compares the remaining allowance with a small threshold, so the last few percent can't wait.
const LOW_USED_PERCENT = 95

const number = (value: string | null) => (value?.trim() && Number.isFinite(Number(value)) ? Number(value) : undefined)

function observed(id: string, usedPercent: number, resetSeconds: number | undefined): ObservedWindow {
  const reset = new Date((resetSeconds || NaN) * 1000)
  // toISOString throws on an invalid date, and an error here would break the model request.
  return { id, usedPercent, resetsAt: Number.isNaN(reset.getTime()) ? null : reset.toISOString() }
}

/** Account-wide windows from the response headers of an Anthropic or ChatGPT subscription. */
export function readHeaders(headers: Headers): ObservedWindow[] {
  const windows: ObservedWindow[] = []
  for (const [id, name] of [
    ["session", "5h"],
    ["weekly_all", "7d"],
  ] as const) {
    const prefix = `anthropic-ratelimit-unified-${name}`
    const fraction = number(headers.get(`${prefix}-utilization`))
    if (fraction === undefined) continue
    windows.push(observed(id, Math.round(fraction * 10_000) / 100, number(headers.get(`${prefix}-reset`))))
  }
  for (const slot of ["primary", "secondary"] as const) {
    const prefix = `x-codex-${slot}`
    const used = number(headers.get(`${prefix}-used-percent`))
    const reset = number(headers.get(`${prefix}-reset-at`))
    // Codex sends zeros for a window the plan doesn't have.
    if (used === undefined || (!used && !reset && !number(headers.get(`${prefix}-window-minutes`)))) continue
    windows.push(observed(`rate_limit:${slot}`, used, reset))
  }
  return windows
}

interface RateLimitFrame {
  type?: string
  metered_limit_name?: string | null
  limit_name?: string | null
  rate_limits?: Partial<Record<"primary" | "secondary", { used_percent?: number; reset_at?: number | null } | null>> | null
}

/** The same windows from ChatGPT's WebSocket, which OpenCode uses by default and which carries no response headers. */
export function readFrame(frame: string): ObservedWindow[] {
  // Every streamed token passes through here, so most frames must be dismissed without parsing.
  if (!frame.includes("codex.rate_limits")) return []
  let event: RateLimitFrame | null
  try {
    event = JSON.parse(frame) as RateLimitFrame | null
  } catch {
    return []
  }
  // Other limit names are for one model, not the whole account.
  if (event?.type !== "codex.rate_limits" || (event.metered_limit_name ?? event.limit_name ?? "codex") !== "codex") return []
  const { rate_limits: limits } = event
  return (["primary", "secondary"] as const).flatMap((slot) => {
    const window = limits?.[slot]
    return typeof window?.used_percent === "number"
      ? [observed(`rate_limit:${slot}`, window.used_percent, window.reset_at ?? undefined)]
      : []
  })
}

export type Report = (loginID: string, windows: ObservedWindow[]) => void

/** Sends usage to Tally without making the caller wait: every 10 seconds per login, and at once when a low window changes. */
export function createReporter(tally: Pick<Tally, "observe">, now: () => number = Date.now): Report {
  const last = new Map<string, { at: number; windows: ObservedWindow[] }>()
  return (loginID, windows) => {
    if (!windows.length) return
    const previous = last.get(loginID)
    const low = windows.some(
      ({ id, usedPercent }) =>
        usedPercent >= LOW_USED_PERCENT && previous?.windows.find((item) => item.id === id)?.usedPercent !== usedPercent,
    )
    if (previous && !low && now() - previous.at < THROTTLE_MS) return
    last.set(loginID, { at: now(), windows })
    void tally.observe(loginID, windows)
  }
}
