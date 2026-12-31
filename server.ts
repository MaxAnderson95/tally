/**
 * Tally's OpenCode plugin: pins threads to accounts, reports usage from provider responses to the Tally server, keeps
 * every saved login's token fresh, and gives the model Tally's tools.
 *
 * OpenCode resolves credentials per provider with no session input, so a pinned thread's requests are rewritten on
 * their way out (swap.ts). accounts.ts owns the pins, outage.ts what a thread does without usage, usage.ts what
 * responses say, refresh.ts the tokens, and tools.ts the tools; this file is wiring.
 */
import { Plugin } from "@opencode/plugin"
import { createAccounts, Refused } from "./accounts.ts"
import { createOutage } from "./outage.ts"
import {
  SessionAccountRpc,
  TallyRpc,
  type ActivateInput,
  type ConnectionInput,
  type CredentialConnection,
  type SetInput,
} from "./rpc.ts"
import { keepFresh } from "./refresh.ts"
import { carries, swapCredential, type Credential, type Target } from "./swap.ts"
import { createTally, TallyError, type ObservedWindow } from "./tally.ts"
import { activate, addTools } from "./tools.ts"
import { createReporter, readFrame, readHeaders, REPORTS_USAGE } from "./usage.ts"

type Setup = Plugin.Plugin["setup"]
type RequestScope = { sessionID: string; model: { providerID: string }; kind: string }

interface Sent {
  integrationID: string
  /** The account the request was rewritten for. Unset when it went out with the default account. */
  pinned?: CredentialConnection
  /** The login whose token the request carries, when that is known. */
  loginID?: string
}

// Host error types that mean the account itself was refused, as opposed to the request or the service.
const REFUSED = new Set([
  "provider.auth",
  "provider.quota",
  "provider.chatgpt-limit",
  "provider.chatgpt-workspace-limit",
  "provider.free-limit",
  "provider.budget-limit",
  "provider.model-budget-limit",
  "provider.go-limit",
  "provider.go-access",
])
// Refusals that a reset doesn't end.
const STANDING = new Set(["provider.auth", "provider.go-access"])
// Per-minute limits clear within a minute. A longer wait is a used-up plan window.
const LONGEST_RATE_LIMIT_MS = 60_000

// Anthropic reports an API key without credit as an ordinary invalid request.
const OUT_OF_CREDIT = /credit balance is too low/i

/** Whether a failure means the account can't serve requests, as opposed to some other failure. */
export function isRefusal(error: { type: string; message?: string; retryAfterMs?: number }): boolean {
  if (REFUSED.has(error.type) || OUT_OF_CREDIT.test(error.message ?? "")) return true
  return error.type === "provider.rate-limit" && (error.retryAfterMs ?? 0) > LONGEST_RATE_LIMIT_MS
}

function isRefusedResponse(response: Response): boolean {
  if (response.status === 401 || response.status === 402) return true
  if (response.status !== 429) return false
  return isRefusal({
    type: "provider.rate-limit",
    retryAfterMs: Number(response.headers.get("retry-after") ?? 0) * 1000,
  })
}

// Every location's plugin instance shares this process, so one reporter keeps the pace per login.
const tally = createTally()
const report = createReporter(tally)

const setup: Setup = async (ctx) => {
  const accounts = createAccounts(ctx, tally)
  const outage = createOutage(ctx, tally, accounts)

  // What each session last sent a request with. Requests that share a pin can fail together, and by the time the second
  // failure arrives the first one has already cleared the pin.
  const sent = new Map<string, Sent>()
  // Titles and side questions run alongside the agent loop; compaction runs within it.
  const isSideRequest = (kind: string) => kind === "title" || kind === "generate"
  const sentKey = (sessionID: string, kind: string) => (isSideRequest(kind) ? `${sessionID}/${kind}` : sessionID)

  /** The request rewritten for the account it should use, or undefined when it should go out unchanged. */
  const authenticate = async (scope: RequestScope, target: Target) => {
    const key = sentKey(scope.sessionID, scope.kind)
    sent.delete(key)
    const { data: provider } = await ctx.provider.get({ providerID: scope.model.providerID })
    const integrationID = provider.integrationID ?? scope.model.providerID
    const pinned = await accounts.pinned(scope.sessionID, integrationID)
    const active = await accounts.active(integrationID)
    if (pinned) {
      const swap = (from?: Credential) => swapCredential(target, from, pinned.credential)
      // The default can change after OpenCode built the request, which then carries another saved account's token.
      const swapped =
        swap(active?.credential) ?? (await accounts.saved(integrationID)).map(swap).find((result) => result !== undefined)
      if (swapped) {
        sent.set(key, { integrationID, pinned: pinned.connection, loginID: pinned.connection.id })
        return swapped
      }
      await accounts.fallBack(scope.sessionID, integrationID, pinned.connection.id)
    }
    const isDefault = !!active && carries(target, active.credential)
    sent.set(key, { integrationID, loginID: isDefault ? active.connection.id : undefined })
    return isDefault ? swapCredential(target, active.credential, active.credential) : undefined
  }

  /** Whether a refused request should be sent again because its thread has moved off the account that refused it. */
  const movedOff = async (sessionID: string, key: string) => {
    const request = sent.get(key)
    return !!request?.pinned && accounts.fallBack(sessionID, request.integrationID, request.pinned.id)
  }

  const observe = (scope: RequestScope, windows: ObservedWindow[]) => {
    if (!windows.length) return
    const request = sent.get(sentKey(scope.sessionID, scope.kind))
    if (request?.loginID && REPORTS_USAGE.has(request.integrationID)) report(request.loginID, windows)
  }

  await ctx.session.hook("http.request", async (evt) => {
    const headers = Object.fromEntries(evt.request.headers)
    const swapped = await authenticate(evt, { url: evt.request.url, headers })
    if (!swapped) return
    // Edit in place when possible: other plugins and the host track the Request object by identity.
    for (const name of Object.keys(headers)) if (!(name in swapped.headers)) evt.request.headers.delete(name)
    for (const [name, value] of Object.entries(swapped.headers))
      if (headers[name] !== value) evt.request.headers.set(name, value)
    if (swapped.url !== evt.request.url) evt.request = new Request(swapped.url, evt.request)
  })

  await ctx.session.hook("experimental.ws.handshake", async (evt) => {
    const swapped = await authenticate(evt, evt)
    if (!swapped) return
    evt.url = swapped.url
    evt.headers = swapped.headers
  })

  await ctx.session.hook("experimental.ws.receive", (evt) => observe(evt, readFrame(evt.frame)), { providerID: "openai" })

  // Failures of replies and compaction reach this hook already classified, over HTTP and WebSocket alike.
  await ctx.session.hook("retry", async (evt) => {
    if (!isRefusal(evt.error)) return
    const { sessionID, attempt } = evt
    const request = sent.get(sessionID)
    if (await movedOff(sessionID, sessionID)) evt.decision = { retry: true, delay: 0 }
    else if (request && !STANDING.has(evt.error.type)) {
      const delay = await outage.hold({ sessionID, attempt, integrationID: request.integrationID, loginID: request.loginID })
      if (delay !== undefined) evt.decision = { retry: true, delay }
    }
  })

  await ctx.session.hook("experimental.step", async (evt) => {
    evt.messages.push(...(await outage.notices(evt.sessionID, evt.first)))
  })

  // Side requests never reach the retry hook. Marking the refusal retryable lets the host send them again.
  await ctx.session.hook("http.response", async (evt) => {
    observe(evt, readHeaders(evt.response.headers))
    if (!isSideRequest(evt.kind)) return
    if (!isRefusedResponse(evt.response) || !(await movedOff(evt.sessionID, sentKey(evt.sessionID, evt.kind)))) return
    const headers = new Headers(evt.response.headers)
    headers.delete("retry-after")
    headers.set("x-should-retry", "true")
    evt.response = new Response(evt.response.body, { status: evt.response.status, headers })
  })

  await ctx.rpc.register(SessionAccountRpc, {
    set: async (input, call) => {
      const { sessionID, integrationID, credentialID } = input as SetInput
      try {
        return await accounts.set(sessionID, integrationID, credentialID)
      } catch (error) {
        if (error instanceof Refused) return call.error("refused", error.message, {})
        throw error
      }
    },
    connection: async (input) => {
      const { sessionID, integrationID } = input as ConnectionInput
      return (await accounts.pinned(sessionID, integrationID))?.connection ?? null
    },
  })

  await ctx.rpc.register(TallyRpc, {
    state: () => tally.state().catch(() => null),
    activate: async (input, call) => {
      const { machineID, loginID } = input as ActivateInput
      try {
        return await activate(tally, machineID, loginID)
      } catch (error) {
        if (error instanceof TallyError) return call.error("refused", error.message, {})
        throw error
      }
    },
  })

  await ctx.tool.transform((tools) => addTools(tools, tally, accounts))

  const stop = keepFresh(ctx)
  return () => {
    outage.stop()
    stop()
  }
}

export default Plugin.define({ id: "tally", setup })
