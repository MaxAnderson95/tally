import { expect, test } from 'vitest'
import { ranges, summarize, trend } from '../src/activity'
import type { Activity, ActivityEntry } from '../src/api'

const entry = (provider: string, model: string, cost: number, unpricedRequests = 0): ActivityEntry => ({
  provider, model, requests: 2, estimatedCost: cost, unpricedRequests,
  tokens: { input: 100, output: 10, reasoning: 5, cacheRead: 1000, cacheWrite: 50 },
})
const machine = (machineId: string, timezone: string, days: [string, ...ActivityEntry[]][]): Activity => ({
  machineId, timezone, scannedAt: '', pricesAt: null, days: days.map(([date, ...entries]) => ({ date, entries })),
})
const now = Date.parse('2026-12-25T03:00:00Z')
const [today, yesterday, week, month] = ranges

const utc = machine('a', 'UTC', [
  ['2026-12-25', entry('anthropic', 'opus', 1)],
  ['2026-12-24', entry('anthropic', 'opus', 2), entry('openai', 'gpt', 9)],
  ['2026-12-19', entry('anthropic', 'haiku', 4)],
  ['2026-12-18', entry('anthropic', 'haiku', 8)],
  ['2026-11-26', entry('xai', 'grok', 16)],
  ['2026-11-25', entry('xai', 'grok', 32)],
])

test('ranges include exactly their own days', () => {
  const cost = (range: (typeof ranges)[number]) => summarize([utc], range, now).total.cost
  expect([today, yesterday, week, month].map(cost)).toEqual([1, 11, 16, 40])
})

test('each machine counts days in its own time zone', () => {
  // It is still the 24th in New York.
  const newYork = machine('b', 'America/New_York', [['2026-12-24', entry('anthropic', 'opus', 5)]])
  const { total, providers, models } = summarize([utc, newYork], today, now)
  expect(total.cost).toBe(6)
  expect(providers).toHaveLength(1)
  expect(models).toMatchObject([{ model: 'opus', requests: 4, cost: 6 }])
})

test('tokens are split without counting any twice', () => {
  expect(summarize([utc], today, now).total).toMatchObject({ input: 100, output: 15, cached: 1050, tokens: 1165 })
})

test('providers are ordered by cost and unpriced requests are kept', () => {
  const activity = machine('a', 'UTC', [['2026-12-25', entry('xai', 'grok', 0, 2), entry('openai', 'gpt', 3)]])
  const { total, providers } = summarize([activity], today, now)
  expect(providers.map(({ provider }) => provider)).toEqual(['openai', 'xai'])
  expect(total.unpriced).toBe(2)
})

test('models are ordered by cost across providers', () => {
  const day = [entry('anthropic', 'opus', 9), entry('anthropic', 'haiku', 1), entry('openai', 'gpt', 5), entry('xai', 'grok', 0, 2)]
  const { models } = summarize([machine('a', 'UTC', [['2026-12-25', ...day]])], today, now)
  expect(models.map(({ model }) => model)).toEqual(['opus', 'gpt', 'haiku', 'grok'])
})

test('the trend has thirty days ending today', () => {
  const days = trend([utc], now)
  expect(days).toHaveLength(30)
  expect([days[29]!.cost, days[28]!.cost, days[0]!.cost]).toEqual([1, 11, 16])
})
