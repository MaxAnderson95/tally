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

/**
 * Rewrites a request to authenticate as `to`, by replacing the token of whichever of the `others` it carries, and every
 * account identifier saved with the others wherever it appears. The identifiers can belong to a different account than
 * the token: OpenCode reads the token for each request, but keeps the ChatGPT account header it loaded a location with
 * when another OpenCode process switches the default. Returns undefined when the request carries none of the tokens,
 * which means the provider authenticates some other way (request signing, a configured key).
 */
export function swapCredential(target: Target, others: Credential[], to: Credential): Target | undefined {
  const next = secret(to)
  const sender = [to, ...others].find((credential) => credential.type === to.type && carries(target, credential))
  const previous = sender && secret(sender)
  if (!next || !previous) return undefined

  let url = target.url.replaceAll(previous, next)
  const headers = Object.fromEntries(
    Object.entries(target.headers).map(([name, value]) => [name, value.replaceAll(previous, next)]),
  )
  const own = new Set(Object.values(to.metadata ?? {}))
  for (const [key, value] of others.flatMap((credential) => Object.entries(credential.metadata ?? {}))) {
    if (typeof value !== "string" || value.length < MIN_IDENTIFIER || own.has(value)) continue
    const replacement = to.metadata?.[key]
    for (const [name, header] of Object.entries(headers)) {
      if (header !== value) continue
      if (typeof replacement === "string") headers[name] = replacement
      else delete headers[name]
    }
    if (typeof replacement === "string") url = url.replaceAll(value, replacement)
  }
  return { url, headers }
}
