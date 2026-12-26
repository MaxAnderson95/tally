import { api, ApiError, type ResetOperation } from './api'

// The machine that spends a credit is the one that remembers the operation, so
// an attempt is only ever repeated there.
export type Attempt = { operationId: string; machineId: string; creditId: string }

// crypto.randomUUID exists only on HTTPS and localhost, and Tally is often
// opened over plain HTTP on a private network.
export function uuid() {
  const bytes = crypto.getRandomValues(new Uint8Array(16))
  bytes[6] = (bytes[6]! & 0x0f) | 0x40
  bytes[8] = (bytes[8]! & 0x3f) | 0x80
  const hex = Array.from(bytes, byte => byte.toString(16).padStart(2, '0')).join('')
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join('-')
}

const key = (subscriptionId: string) => `tally.reset.${subscriptionId}`

/** A request that got no answer, kept across reloads so it is only ever repeated under its first ID. */
export function unanswered(subscriptionId: string, storage: Storage = localStorage): Attempt | null {
  const saved = storage.getItem(key(subscriptionId))
  return saved ? JSON.parse(saved) : null
}

export function forget(subscriptionId: string, storage: Storage = localStorage) {
  storage.removeItem(key(subscriptionId))
}

/** Whether an error proves that no request with this ID spent a credit. */
function refused(error: unknown, retry: boolean) {
  if (!(error instanceof ApiError)) return false
  // The machine looks the ID up before it answers with one of these, so the
  // earlier request never arrived. not_found means the machine is gone.
  if (retry) return ['reset_blocked', 'reset_conflict', 'credentials_expired', 'not_found'].includes(error.code)
  // A proxy's error proves nothing.
  return error.code === 'machine_offline' || (error.status >= 400 && error.status < 500 && error.code !== 'unexpected')
}

/** Spends the attempt's credit. After a failure without an answer the attempt stays saved for a retry. */
export async function spend(
  subscriptionId: string,
  attempt: Attempt,
  send = api.useReset,
  storage: Storage = localStorage,
): Promise<ResetOperation> {
  const retry = unanswered(subscriptionId, storage)?.operationId === attempt.operationId
  storage.setItem(key(subscriptionId), JSON.stringify(attempt))
  try {
    const operation = await send(attempt.machineId, attempt.operationId, subscriptionId, attempt.creditId)
    forget(subscriptionId, storage)
    return operation
  } catch (error) {
    if (refused(error, retry)) forget(subscriptionId, storage)
    throw error
  }
}

export function resetResult(operation: ResetOperation) {
  switch (operation.state) {
    case 'pending': return 'The reset is on its way.'
    case 'confirmed': return 'Reset done. One credit was spent.'
    case 'nothing_to_reset': return 'There was nothing to reset. No credit was spent.'
    case 'no_credit': return 'There was no credit left to spend.'
    case 'failed': return operation.error?.message ?? 'The reset failed. No credit was spent.'
    case 'unknown': return operation.acknowledged
      ? 'The provider never confirmed this reset. It may have spent a credit.'
      : 'The provider did not confirm this reset. It may have spent a credit.'
  }
}
