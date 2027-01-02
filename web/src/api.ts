// The wire types of api/openapi.yaml.

export type State = {
  schemaVersion: number
  generatedAt: string
  machineId: string
  machines: Machine[]
  subscriptions: Subscription[]
  pins: string[]
}

export type Fault = { code: string; message: string }

export type MachineIcon = 'laptop' | 'desktop' | 'mini' | 'workstation' | 'server' | 'cloud'

export type Machine = {
  id: string
  name: string
  /** What the machine is called when nobody chose a name. */
  defaultName: string
  icon: MachineIcon
  /** Empty, like the version, before the first contact. */
  os: string
  version: string
  connection: 'local' | 'online' | 'offline'
  lastSeenAt: string | null
  problem: Fault | null
  openCode: { readAt: string | null; error: Fault | null }
  logins: Login[]
  failover: Failover[]
}

export type Integration = 'anthropic' | 'openai' | 'opencode' | 'opencode-go' | 'xai'

export type Login = {
  id: string
  subscriptionId: string
  integration: Integration
  label: string
  active: boolean
  /** This machine holds no token for the login, or the provider refuses the one it has. */
  needsSignIn: boolean
  /** What a person must do, and on which machine, when the login needs a sign-in or will need one within days. */
  notice: string | null
}

export type ThreadPin = {
  sessionId: string
  t3ThreadId: string | null
  title: string
  integration: string
  loginId: string
  backupLoginIds: string[]
  activeAt: string
  archived: boolean
}

export type FailoverSettings = { enabled: boolean; thresholdPercent: number; loginIds: string[] }
export type Failover = FailoverSettings & {
  integration: string
  sleepingUntil?: string | null
  nextLoginId: string | null
  last: { at: string; fromLoginId: string; toLoginId: string; reason: string } | null
  problem: Fault | null
}

export type Subscription = {
  id: string
  provider: Integration | 'antigravity'
  kind: 'subscription' | 'api_key'
  name: string
  identified: boolean
  plan: string | null
  usage: Usage | null
  reading: { observedAt: string | null; nextAttemptAt: string | null; stale: boolean; error: Fault | null }
  color: number
  merged: { id: string; name: string }[]
  warmup: Warmup | null
  lastReset: ResetOperation | null
}

export type Usage = {
  windows: Window[]
  extraUsage: { enabled: boolean | null; used: Money | null; limit: Money | null } | null
  credits: { balance: string | null; unlimited: boolean } | null
  resetsAvailable: number | null
}
export type Money = { amount: string; currency: string }

export type Window = {
  id: string
  label: string
  scope: 'account' | 'model' | 'other'
  overview: boolean
  durationSeconds: number | null
  usedPercent: number | null
  remainingPercent: number | null
  resetsAt: string | null
  observedAt: string
  resetPassed: boolean
  runsOutAt: string | null
}

export type WarmupSettings = { enabled: boolean; model: string; startTime: string | null }
export type Warmup = WarmupSettings & {
  machineId: string
  nextAt: string | null
  lastAttemptAt: string | null
  message: string
  needsAttention: boolean
}

export type ResetCredit = { id: string; title: string; available: boolean; expiresAt: string | null }
export type ResetOperation = {
  id: string
  machineId: string
  subscriptionId: string
  creditId: string | null
  state: 'pending' | 'confirmed' | 'nothing_to_reset' | 'no_credit' | 'failed' | 'unknown'
  createdAt: string
  updatedAt: string
  acknowledged: boolean
  error: Fault | null
}

export type Tokens = { input: number; output: number; reasoning: number; cacheRead: number; cacheWrite: number }
export type ActivityEntry = {
  provider: string
  model: string
  requests: number
  tokens: Tokens
  estimatedCost: number
  unpricedRequests: number
}
export type Activity = {
  machineId: string
  scannedAt: string
  timezone: string
  pricesAt: string | null
  days: { date: string; entries: ActivityEntry[] }[]
}

export type Access = 'read' | 'full'
export type Client = { id: string; name: string; access: Access; createdAt: string | null; machineId: string | null }

export class ApiError extends Error {
  readonly status: number
  readonly code: string
  constructor(status: number, fault: Fault) {
    super(fault.message)
    this.status = status
    this.code = fault.code
  }
}

export async function request<T>(method: string, path: string, body?: unknown): Promise<T> {
  let response: Response
  try {
    response = await fetch(`/api/v2${path}`, {
      method,
      cache: 'no-store',
      headers: body === undefined ? {} : { 'Content-Type': 'application/json' },
      body: body === undefined ? undefined : JSON.stringify(body),
    })
  } catch {
    throw new ApiError(0, { code: 'unreachable', message: 'Tally did not answer. Check that it is running, then try again.' })
  }
  if (response.status === 204) return undefined as T
  const text = await response.text()
  if (response.ok) return JSON.parse(text)
  let fault: Fault = { code: 'unexpected', message: `Tally answered with status ${response.status}. Try again.` }
  try {
    fault = (JSON.parse(text) as { error?: Fault }).error ?? fault
  } catch {
    // A proxy in front of Tally answers with HTML.
  }
  throw new ApiError(response.status, fault)
}

const segment = encodeURIComponent
const subscriptionPath = (machineId: string, subscriptionId: string) =>
  `/machines/${segment(machineId)}/subscriptions/${segment(subscriptionId)}`
const failoverPath = (machineId: string, integration: string) =>
  `/machines/${segment(machineId)}/failover/${segment(integration)}`

export const api = {
  refresh: () => request<State>('POST', '/refresh'),
  pair: (code: string, name: string) => request<{ access: Access }>('POST', '/pair', { code, name, cookie: true }),
  signOut: () => request<void>('DELETE', '/session'),
  activate: (machineId: string, loginId: string) =>
    request<State>('POST', `/machines/${segment(machineId)}/active`, { loginId }),
  threadPins: (machineId: string) => request<{ pins: ThreadPin[] }>('GET', `/machines/${segment(machineId)}/thread-pins`),
  setMachineProfile: (machineId: string, profile: { name: string; icon: MachineIcon }) =>
    request<State>('PUT', `/machines/${segment(machineId)}/profile`, profile),
  setFailover: (machineId: string, integration: string, settings: FailoverSettings) =>
    request<State>('PUT', failoverPath(machineId, integration), settings),
  wakeFailover: (machineId: string, integration: string) =>
    request<State>('POST', `${failoverPath(machineId, integration)}/wake`),
  activity: (machineId: string) => request<Activity>('GET', `/machines/${segment(machineId)}/activity`),
  updateSubscription: (id: string, update: { color?: number; sameAs?: string }) =>
    request<State>('PATCH', `/subscriptions/${segment(id)}`, update),
  setPins: (subscriptionIds: string[]) => request<State>('PUT', '/pins', { subscriptionIds }),
  models: (machineId: string, subscriptionId: string) =>
    request<{ models: { id: string; name: string }[] }>('GET', `${subscriptionPath(machineId, subscriptionId)}/models`),
  setWarmup: (machineId: string, subscriptionId: string, settings: WarmupSettings) =>
    request<State>('PUT', `${subscriptionPath(machineId, subscriptionId)}/warmup`, settings),
  resetCredits: (machineId: string, subscriptionId: string) =>
    request<{ credits: ResetCredit[] }>('GET', `${subscriptionPath(machineId, subscriptionId)}/reset-credits`),
  useReset: (machineId: string, operationId: string, subscriptionId: string, creditId: string) =>
    request<ResetOperation>('POST', `/machines/${segment(machineId)}/resets`, { operationId, subscriptionId, creditId }),
  acknowledgeReset: (machineId: string, operationId: string) =>
    request<ResetOperation>('POST', `/machines/${segment(machineId)}/resets/${segment(operationId)}/acknowledge`),
  link: (url: string, code: string) => request<State>('POST', '/links', { url, code }),
  unlink: (machineId: string) => request<State>('DELETE', `/links/${segment(machineId)}`),
  createPairingCode: (access: Access) => request<{ code: string; expiresAt: string }>('POST', '/pairing-codes', { access }),
  session: () => request<Client>('GET', '/session'),
  clients: () => request<{ clients: Client[] }>('GET', '/clients'),
  revokeClient: (id: string) => request<void>('DELETE', `/clients/${segment(id)}`),
}
