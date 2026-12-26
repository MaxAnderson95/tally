import { afterEach, beforeEach, expect, test, vi } from 'vitest'
import type { State } from '../src/api'
import { followState, type Connection } from '../src/stream'

class FakeSource {
  static all: FakeSource[] = []
  readyState = 0
  onerror: (() => void) | null = null
  listener: (event: { data: string }) => void = () => {}
  constructor() { FakeSource.all.push(this) }
  addEventListener(_: string, listener: (event: { data: string }) => void) { this.listener = listener }
  close() { this.readyState = 2 }
}

const seen: Connection[] = []
const states: State[] = []
const latest = () => FakeSource.all.at(-1)!
const follow = (status = 200) => followState({
  onState: state => states.push(state),
  onConnection: connection => seen.push(connection),
  source: () => new FakeSource() as unknown as EventSource,
  fetch: async () => ({ status }),
})

beforeEach(() => {
  vi.useFakeTimers()
  vi.stubGlobal('EventSource', { CLOSED: 2 })
  FakeSource.all = []
  seen.length = states.length = 0
})
afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals() })

test('every event replaces the state and marks the connection live', () => {
  follow()
  latest().listener({ data: '{"machineId":"a"}' })
  latest().listener({ data: '{"machineId":"b"}' })
  expect(states.map(state => state.machineId)).toEqual(['a', 'b'])
  expect(seen.at(-1)).toBe('live')
})

test('a dropped stream is lost but left to the browser to reopen', async () => {
  follow()
  latest().onerror!()
  await vi.advanceTimersByTimeAsync(60_000)
  expect(seen).toEqual(['lost'])
  expect(FakeSource.all).toHaveLength(1)
})

test('a stream the browser gave up on is opened again', async () => {
  follow(502)
  latest().close()
  latest().onerror!()
  await vi.advanceTimersByTimeAsync(3000)
  expect(FakeSource.all).toHaveLength(2)
})

test('a 401 asks for a sign-in instead of retrying', async () => {
  follow(401)
  latest().close()
  latest().onerror!()
  await vi.advanceTimersByTimeAsync(60_000)
  expect(seen).toEqual(['lost', 'signed-out'])
  expect(FakeSource.all).toHaveLength(1)
})

test('nothing reopens after stopping', async () => {
  const stream = follow(502)
  latest().close()
  latest().onerror!()
  stream.stop()
  await vi.advanceTimersByTimeAsync(60_000)
  expect(FakeSource.all).toHaveLength(1)
})
