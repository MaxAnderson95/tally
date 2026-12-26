import type { Plugin } from "@opencode/plugin"

type Context = Parameters<Plugin.Plugin["setup"]>[0]
export type Credential = NonNullable<Awaited<ReturnType<Context["integration"]["connection"]["resolve"]>>>

export interface Target {
  url: string
  headers: Record<string, string>
}

// Shorter values, such as a region or a flag, could match unrelated text in a URL.
const MIN_IDENTIFIER = 8

const secret = (credential: Credential) => {
  if (credential.type === "oauth") return credential.access
  if (credential.type === "key") return credential.key
}

/** Whether a request authenticates with this credential's token. */
export function carries(target: Target, credential: Credential): boolean {
  const value = secret(credential)
  return !!value && (target.url.includes(value) || Object.values(target.headers).some((header) => header.includes(value)))
}

// OpenCode reads the token for each request, but keeps the ChatGPT account it loaded a location with until its own process
// switches the default. After a switch in another process the header names an account the token doesn't belong to, and
// that account may no longer be saved, so the value is set from the account in use instead of looked up. OpenCode sends
// no header for a login without an account ID.
function matchChatGPTAccount(target: Target, to: Credential): Target {
  const name = Object.keys(target.headers).find((name) => name.toLowerCase() === "chatgpt-account-id")
  if (!name) return target
  const { [name]: _, ...headers } = target.headers
  const account = to.metadata?.accountID
  if (typeof account === "string") headers[name] = account
  return { ...target, headers }
}

/**
 * Rewrites a request built with one credential to use another, by replacing the first credential's token and saved
 * account identifiers wherever they appear. Returns undefined when the request does not carry the first credential's
 * token, which means the provider authenticates some other way (request signing, a configured key).
 */
export function swapCredential(target: Target, from: Credential | undefined, to: Credential): Target | undefined {
  const next = secret(to)
  if (!next) return undefined
  // The account is also the default, or another plugin already authenticated this request as it.
  if (carries(target, to)) return matchChatGPTAccount(target, to)
  const previous = from && secret(from)
  if (!previous || from.type !== to.type || !carries(target, from)) return undefined

  let url = target.url.replaceAll(previous, next)
  const headers = Object.fromEntries(
    Object.entries(target.headers).map(([name, value]) => [name, value.replaceAll(previous, next)]),
  )
  for (const [key, value] of Object.entries(from.metadata ?? {})) {
    if (typeof value !== "string" || value.length < MIN_IDENTIFIER) continue
    const replacement = to.metadata?.[key]
    for (const [name, header] of Object.entries(headers)) {
      if (header !== value) continue
      if (typeof replacement === "string") headers[name] = replacement
      else delete headers[name]
    }
    if (typeof replacement === "string") url = url.replaceAll(value, replacement)
  }
  return matchChatGPTAccount({ url, headers }, to)
}
