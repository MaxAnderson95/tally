import { readFile } from "node:fs/promises"
import { homedir } from "node:os"
import { join } from "node:path"
import type { components } from "./openapi.ts"

type Schemas = components["schemas"]
export type State = Schemas["State"]
export type Machine = Schemas["Machine"]
export type Login = Schemas["Login"]
export type Subscription = Schemas["Subscription"]
export type Window = Schemas["Window"]
export type ObservedWindow = Schemas["Observation"]["windows"][number]

/** A failed call, with a message written for the user. */
export class TallyError extends Error {}

/** The Tally server this OpenCode process talks to. */
export interface Tally {
  state(): Promise<State>
  /** Calls a path under /api/v2. Resolves to parsed JSON, other text, or undefined without a body. */
  request(method: string, path: string, body?: unknown): Promise<unknown>
  /** Makes a login its machine's default account. */
  activate(machineID: string, loginID: string): Promise<State>
  /** Reports usage seen in a provider's response. Never rejects. */
  observe(loginID: string, windows: ObservedWindow[]): Promise<void>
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
    if (!response.ok)
      throw new TallyError((json as Schemas["ErrorResponse"] | undefined)?.error?.message ?? `Tally answered ${response.status}.`)
    return json ?? (text || undefined)
  }

  const state = async () => (await request("GET", "/state")) as State
  let machineID: string | undefined

  return {
    state,
    request,
    activate: async (machineID, loginID) =>
      (await request("POST", `/machines/${encodeURIComponent(machineID)}/active`, { loginId: loginID })) as State,
    async observe(loginID, windows) {
      try {
        machineID ??= (await state()).machineId
        await request("POST", `/machines/${encodeURIComponent(machineID)}/observations`, { loginId: loginID, windows })
      } catch {
        machineID = undefined
      }
    },
  }
}

function parse(text: string): unknown {
  try {
    return JSON.parse(text)
  } catch {
    return undefined
  }
}
