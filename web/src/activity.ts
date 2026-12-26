import type { Activity, ActivityEntry } from './api'

export const ranges = [
  { id: 'today', label: 'Today', from: 0, to: 0 },
  { id: 'yesterday', label: 'Yesterday', from: 1, to: 1 },
  { id: '7days', label: '7 days', from: 6, to: 0 },
  { id: '30days', label: '30 days', from: 29, to: 0 },
] as const
export type Range = (typeof ranges)[number]

export type Total = {
  requests: number
  input: number
  output: number
  cached: number
  tokens: number
  cost: number
  unpriced: number
}
export type ProviderTotal = Total & { provider: string }
export type ModelTotal = ProviderTotal & { model: string }

const dayLength = 86_400_000
const empty = (): Total => ({ requests: 0, input: 0, output: 0, cached: 0, tokens: 0, cost: 0, unpriced: 0 })

function add(total: Total, entry: ActivityEntry) {
  const { input, output, reasoning, cacheRead, cacheWrite } = entry.tokens
  total.requests += entry.requests
  total.input += input
  total.output += output + reasoning
  total.cached += cacheRead + cacheWrite
  total.tokens += input + output + reasoning + cacheRead + cacheWrite
  total.cost += entry.estimatedCost
  total.unpriced += entry.unpricedRequests
}

/** Whole days between a date and today, both in the machine's own time zone. */
function daysAgo(date: string, timezone: string, now: number) {
  const today = new Intl.DateTimeFormat('en-CA', { timeZone: timezone, year: 'numeric', month: '2-digit', day: '2-digit' }).format(now)
  return Math.round((Date.parse(today) - Date.parse(date)) / dayLength)
}

function* entries(activities: Activity[], now: number) {
  for (const { timezone, days } of activities)
    for (const day of days) {
      const ago = daysAgo(day.date, timezone, now)
      for (const entry of day.entries) yield { ago, entry }
    }
}

/** Sums a range over any number of machines, largest cost first. */
export function summarize(activities: Activity[], range: Range, now: number) {
  const total = empty()
  const providers = new Map<string, { total: Total; models: Map<string, Total> }>()
  for (const { ago, entry } of entries(activities, now)) {
    if (ago > range.from || ago < range.to) continue
    let provider = providers.get(entry.provider)
    if (!provider) providers.set(entry.provider, (provider = { total: empty(), models: new Map() }))
    let model = provider.models.get(entry.model)
    if (!model) provider.models.set(entry.model, (model = empty()))
    for (const target of [total, provider.total, model]) add(target, entry)
  }
  const byCost = (a: Total, b: Total) => b.cost - a.cost || b.tokens - a.tokens
  return {
    total,
    providers: [...providers].map(([provider, { total }]): ProviderTotal => ({ provider, ...total })).sort(byCost),
    models: [...providers]
      .flatMap(([provider, { models }]) => [...models].map(([model, total]): ModelTotal => ({ provider, model, ...total })))
      .sort(byCost),
  }
}

/** Thirty daily totals, oldest first, ending today. */
export function trend(activities: Activity[], now: number) {
  const days = Array.from({ length: 30 }, (_, index) => ({ ago: 29 - index, ...empty() }))
  for (const { ago, entry } of entries(activities, now)) {
    const day = days[29 - ago]
    if (day) add(day, entry)
  }
  return days
}
