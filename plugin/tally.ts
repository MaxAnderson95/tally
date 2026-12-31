import { readFile } from "node:fs/promises"
import { homedir } from "node:os"
import { join } from "node:path"
import type { components } from "./openapi.ts"

type Schemas = components["schemas"]
export type State = Schemas["State"]
export type Machine = Schemas["Machine"]
export type Login = Schemas["Login"]
export type Subscription = Schemas["Subscription"]
export type ThreadPin = Schemas["ThreadPin"]
export type Window = Schemas["Window"]
export type ObservedWindow = Schemas["Observation"]["windows"][number]

/** A failed call, with a message written for the user. */
export class TallyError extends Error {
  constructor(
    message: string,
    /** Tally's fault code, when Tally answered. */
    readonly code?: string,
  ) {
    super(message)
  }
}

/** The Tally server this OpenCode process talks to. */
export interface Tally {
  state(): Promise<State>
  /** The state after reading usage from the providers now. */
  refresh(): Promise<State>
  /** Calls a path under /api/v2. Resolves to parsed JSON, other text, or undefined without a body. */
  request(method: string, path: string, body?: unknown): Promise<unknown>
  /** Makes a login its machine's default account. */
  activate(machineID: string, loginID: string): Promise<State>
  /** The pinned threads on a machine, most recently used first. */
  threadPins(machineID: string): Promise<ThreadPin[]>
  /** Pins a thread, named by an OpenCode session or T3 Code thread ID. */
  pinThread(machineID: string, threadID: string, integration: string, loginID: string, backups: string[]): Promise<void>
  unpinThread(machineID: string, threadID: string, integration: string): Promise<void>
  /** Reports usage seen in a provider's response. Never rejects. */
  observe(loginID: string, windows: ObservedWindow[]): Promise<void>
  /** Reports that a provider refused to renew a login's token. Never rejects. */
  renewalRefused(loginID: string): Promise<void>
}

// A refresh waits for every provider.
const TIMEOUT_MS = 60_000

export function createTally(env: Record<string, string | undefined> = process.env): Tally {
  const base = (env.TALLY_URL || "http://127.0.0.1:7484").replace(/\/+$/, "")
  const file = join(
    env.TALLY_STATE_DIR || join(env.XDG_STATE_HOME || join(homedir(), ".local", "state"), "tally"),
    "token",
  )

  // Read on every call, because the server creates the file on its first start.
  const token = async () => {
    const value = env.TALLY_TOKEN || (await readFile(file, "utf8").catch(() => "")).trim()
    if (!value) throw new TallyError(`No Tally token at ${file}. Start the Tally server first, or set TALLY_TOKEN.`)
    return value
  }

  const request: Tally["request"] = async (method, path, body) => {
    const headers: Record<string, string> = { authorization: `Bearer ${await token()}` }
    if (body !== undefined) headers["content-type"] = "application/json"
    const signal = AbortSignal.timeout(TIMEOUT_MS)
    const { response, text } = await fetch(`${base}/api/v2${path}`, {
      method,
      headers,
      body: body === undefined ? undefined : JSON.stringify(body),
      // A redirect could lead to a path the caller has refused.
      redirect: "manual",
      signal,
    })
      .then(async (response) => ({ response, text: await response.text() }))
      .catch(() => {
        throw new TallyError(signal.aborted ? `Tally at ${base} did not answer in time.` : `Tally is not running at ${base}.`)
      })
    const json = response.headers.get("content-type")?.includes("json") ? parse(text) : undefined
    if (!response.ok) {
      const fault = (json as Schemas["ErrorResponse"] | undefined)?.error
      throw new TallyError(fault?.message ?? `Tally answered ${response.status}.`, fault?.code)
    }
    return json ?? (text || undefined)
  }

  const state = async () => (await request("GET", "/state")) as State
  const pinPath = (...[machine, thread, integration]: [string, string, string]) =>
    `/machines/${encodeURIComponent(machine)}/threads/${encodeURIComponent(thread)}/pins/${encodeURIComponent(integration)}`
  let machineID: string | undefined
  const report = async (observation: Schemas["Observation"]) => {
    try {
      machineID ??= (await state()).machineId
      await request("POST", `/machines/${encodeURIComponent(machineID)}/observations`, observation)
    } catch {
      machineID = undefined
    }
  }

  return {
    state,
    refresh: async () => (await request("POST", "/refresh")) as State,
    request,
    activate: async (machineID, loginID) =>
      (await request("POST", `/machines/${encodeURIComponent(machineID)}/active`, { loginId: loginID })) as State,
    threadPins: async (machineID) =>
      ((await request("GET", `/machines/${encodeURIComponent(machineID)}/thread-pins`)) as Schemas["ThreadPins"]).pins,
    async pinThread(machineID, threadID, integration, loginID, backups) {
      await request("PUT", pinPath(machineID, threadID, integration), { loginId: loginID, backupLoginIds: backups })
    },
    async unpinThread(machineID, threadID, integration) {
      await request("DELETE", pinPath(machineID, threadID, integration))
    },
    observe: (loginID, windows) => report({ loginId: loginID, windows }),
    renewalRefused: (loginID) => report({ loginId: loginID, windows: [], renewalRefused: true }),
  }
}

function parse(text: string): unknown {
  try {
    return JSON.parse(text)
  } catch {
    return undefined
  }
}
