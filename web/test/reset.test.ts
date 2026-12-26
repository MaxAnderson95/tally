import { beforeEach, expect, test, vi } from 'vitest'
import { ApiError, type ResetOperation } from '../src/api'
import { spend, unanswered, uuid, type Attempt } from '../src/reset'

const saved = new Map<string, string>()
const storage = {
  getItem: (key: string) => saved.get(key) ?? null,
  setItem: (key: string, value: string) => void saved.set(key, value),
  removeItem: (key: string) => void saved.delete(key),
} as Storage
const attempt: Attempt = { operationId: uuid(), machineId: 'mac', creditId: 'credit' }
const done = { id: attempt.operationId, state: 'confirmed' } as ResetOperation

beforeEach(() => saved.clear())

test('operation IDs are version 4 UUIDs', () => {
  expect(uuid()).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)
  expect(uuid()).not.toBe(uuid())
})

test('a request without an answer is repeated with the same ID on the same machine', async () => {
  const send = vi.fn()
    .mockRejectedValueOnce(new ApiError(0, { code: 'unreachable', message: '' }))
    .mockRejectedValueOnce(new ApiError(502, { code: 'unexpected', message: '' }))
    .mockResolvedValueOnce(done)
  await expect(spend('sub', attempt, send, storage)).rejects.toThrow()
  await expect(spend('sub', unanswered('sub', storage)!, send, storage)).rejects.toThrow()
  await expect(spend('sub', unanswered('sub', storage)!, send, storage)).resolves.toBe(done)
  for (const call of send.mock.calls) expect(call).toEqual(['mac', attempt.operationId, 'sub', 'credit'])
  expect(unanswered('sub', storage)).toBeNull()
})

test('the ID is saved before the request leaves', async () => {
  await spend('sub', attempt, async () => {
    expect(unanswered('sub', storage)).toEqual(attempt)
    return done
  }, storage)
})

const failing = (status: number, code: string) => vi.fn().mockRejectedValue(new ApiError(status, { code, message: '' }))

test('a refused first request ends the attempt', async () => {
  for (const [status, code] of [[401, 'unauthorized'], [409, 'reset_blocked'], [503, 'machine_offline']] as const) {
    await expect(spend('sub', attempt, failing(status, code), storage)).rejects.toThrow()
    expect(unanswered('sub', storage)).toBeNull()
  }
})

test('an error that proves nothing keeps the attempt', async () => {
  for (const [status, code] of [[408, 'unexpected'], [502, 'machine_no_answer']] as const) {
    saved.clear()
    await expect(spend('sub', attempt, failing(status, code), storage)).rejects.toThrow()
    expect(unanswered('sub', storage)).toEqual(attempt)
  }
})

test('refusing a retry does not forget the request that got no answer', async () => {
  await expect(spend('sub', attempt, failing(0, 'unreachable'), storage)).rejects.toThrow()
  for (const [status, code] of [[401, 'unauthorized'], [403, 'forbidden'], [503, 'machine_offline']] as const) {
    await expect(spend('sub', attempt, failing(status, code), storage)).rejects.toThrow()
    expect(unanswered('sub', storage)).toEqual(attempt)
  }
  await expect(spend('sub', attempt, failing(409, 'reset_blocked'), storage)).rejects.toThrow()
  expect(unanswered('sub', storage)).toBeNull()
})
