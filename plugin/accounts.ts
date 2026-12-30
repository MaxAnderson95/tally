import type { Plugin } from "@opencode/plugin"
import { BACKUPS_KEY, canReplace, METADATA_KEY, PREFERRED_KEY, readLists, readPins, type CredentialConnection } from "./rpc.ts"
import { subscriptionOf, thisMachine, usedUp } from "./display.ts"
import { needsSignIn } from "./refresher.ts"
import type { Credential } from "./swap.ts"
import { delegators, T3_HOME } from "./t3.ts"
import type { Tally } from "./tally.ts"

export type Context = Pick<Parameters<Plugin.Plugin["setup"]>[0], "integration" | "session">

export interface Pinned {
  connection: CredentialConnection
  credential: Credential
}

interface Pin {
  account?: string
  backups: string[]
  /**
   * The used-up or signed-out accounts it left. The Tally server returns the thread to one after a reset or a new
   * sign-in, even a thread without a pin.
   */
  preferred: string[]
}

const UNPINNED: Pin = { backups: [], preferred: [] }

const readPin = (metadata: Readonly<Record<string, unknown>> | undefined, integrationID: string): Pin => ({
  account: readPins(metadata)[integrationID],
  backups: readLists(metadata, BACKUPS_KEY)[integrationID] ?? [],
  preferred: readLists(metadata, PREFERRED_KEY)[integrationID] ?? [],
})

// How far above the threshold an account must be to return to it, as in the server's returnMargin.
const RETURN_MARGIN = 5

/** An expected refusal, with a message written for the user. */
export class Refused extends Error {}

/**
 * Owns which saved account each thread uses. A thread is a root session with its subagents. One that T3 Code delegated
 * uses the pin of the thread that started it, for every integration it has no pin of its own on.
 */
export interface Accounts {
  /** Integrations with at least two saved accounts, and the account this session's thread is pinned to on each. */
  list(sessionID: string): Promise<{ id: string; name: string; accounts: CredentialConnection[]; pinned?: string }[]>
  /** Pins the thread without backups, or removes its own pin with `null`. Resolves to a sentence for the user. */
  set(sessionID: string, integrationID: string, credentialID: string | null): Promise<string>
  /** The usable account a session is pinned to, after moving the thread past any that can't be used. */
  pinned(sessionID: string, integrationID: string): Promise<Pinned | undefined>
  /** The default account, when it is a saved one. */
  active(integrationID: string): Promise<Pinned | undefined>
  /** The credentials of every saved account that can sign in. */
  saved(integrationID: string): Promise<Credential[]>
  /**
   * Moves the thread to a backup that isn't used up or signed out, or to the default account without one, unless it
   * already left the pinned one, and tells the user why. False when there is nothing to fall back to because the pinned
   * account is also the default.
   */
  fallBack(sessionID: string, integrationID: string, pinned: { id: string; label?: string }, reason: string): Promise<boolean>
}

// Every location's plugin instance shares this process and can write the same session.
let writes: Promise<unknown> = Promise.resolve()

export function createAccounts(ctx: Context, tally: Pick<Tally, "state" | "renewalRefused">, t3 = T3_HOME): Accounts {
  const root = async (sessionID: string) => {
    let session = await ctx.session.get({ sessionID })
    while (session.parentID) session = await ctx.session.get({ sessionID: session.parentID })
    return session
  }

  /** The root session whose pin a session uses: its own, else the nearest pinned one that delegated to it. */
  const holder = async (sessionID: string, integrationID: string) => {
    const own = await root(sessionID)
    if (readPins(own.metadata)[integrationID]) return own
    for (const id of await delegators(own.id, t3)) {
      const parent = await root(id).catch(() => undefined)
      if (parent && readPins(parent.metadata)[integrationID]) return parent
    }
    return own
  }

  const integration = async (integrationID: string) => {
    const { data } = await ctx.integration.get({ integrationID })
    return {
      id: data.id,
      name: data.name,
      // The host lists the default connection first.
      active: data.connections[0],
      accounts: data.connections.filter((item): item is CredentialConnection => item.type === "credential"),
    }
  }

  const label = (connection: { type: string; label?: string; name?: string } | undefined) =>
    connection?.label ?? connection?.name ?? "none"

  /** The account a thread without its own pin uses, in words. */
  const followed = async (sessionID: string, { id, active, accounts }: Awaited<ReturnType<typeof integration>>) => {
    const inherited = readPins((await holder(sessionID, id)).metadata)[id]
    return inherited
      ? `its parent thread's account, "${label(accounts.find((item) => item.id === inherited))}"`
      : `the default account, "${label(active)}"`
  }

  /**
   * Applies `change` to the thread's pin, unless it returns the pin it was given. Metadata updates replace the whole
   * object, so each one re-reads it first.
   */
  const write = (sessionID: string, integrationID: string, change: (current: Pin) => Pin) => {
    const result = writes.then(async () => {
      const session = await root(sessionID)
      const pins = readPins(session.metadata)
      const backups = readLists(session.metadata, BACKUPS_KEY)
      const preferred = readLists(session.metadata, PREFERRED_KEY)
      const current = readPin(session.metadata, integrationID)
      const pin = change(current)
      if (pin === current) return { rootID: session.id, pin, changed: false }
      delete pins[integrationID]
      delete backups[integrationID]
      delete preferred[integrationID]
      if (pin.account) pins[integrationID] = pin.account
      if (pin.backups.length) backups[integrationID] = pin.backups
      if (pin.preferred.length) preferred[integrationID] = pin.preferred
      const { [METADATA_KEY]: _pins, [BACKUPS_KEY]: _backups, [PREFERRED_KEY]: _preferred, ...metadata } = session.metadata ?? {}
      if (Object.keys(pins).length) metadata[METADATA_KEY] = pins
      if (Object.keys(backups).length) metadata[BACKUPS_KEY] = backups
      if (Object.keys(preferred).length) metadata[PREFERRED_KEY] = preferred
      await ctx.session.update({ sessionID: session.id, metadata })
      return { rootID: session.id, pin, changed: true }
    })
    writes = result.catch(() => {})
    return result
  }

  const resolve = (connection: CredentialConnection) =>
    ctx.integration.connection.resolve(connection).catch(async (error: unknown) => {
      if (needsSignIn(error)) await tally.renewalRefused(connection.id)
      return undefined
    })

  /**
   * Tells whether Tally shows an account as signed out, or as unusable because it is that or used up. The latter is
   * undefined without a reading to rely on.
   */
  const readUnusable = async (integrationID: string) => {
    const state = await tally.state().catch(() => undefined)
    const machine = state && thisMachine(state)
    const threshold = machine?.failover.find((rule) => rule.integration === integrationID)?.thresholdPercent ?? 0
    const isSignedOut = (id: string) => machine?.logins.some((item) => item.id === id && item.needsSignIn) ?? false
    const isUnusable = (id: string, margin = 0) => {
      const login = machine?.logins.find((item) => item.id === id)
      if (isSignedOut(id)) return true
      const subscription = state && login && subscriptionOf(state, login)
      if (!subscription?.usage) return undefined
      if (usedUp(subscription, threshold + margin)) return true
      // An unused account's token expires, so that error is normal. Any other one means the account may not work.
      const { error } = subscription.reading
      return error && error.code !== "credentials_expired" ? undefined : false
    }
    return { isSignedOut, isUnusable }
  }

  const fallBack: Accounts["fallBack"] = async (sessionID, integrationID, pinned, reason) => {
    const details = await integration(integrationID)
    const { name, active, accounts } = details
    const isDefault = active?.type === "credential" && active.id === pinned.id
    const pinnedSession = await holder(sessionID, integrationID)
    const before = readPin(pinnedSession.metadata, integrationID)
    const order = [...new Set([...before.preferred, pinned.id, ...before.backups])]
    const { isSignedOut, isUnusable } = await readUnusable(integrationID)
    const isKey = (item: CredentialConnection) => item.method === "key"
    const candidates = order
      .flatMap((id) => accounts.filter((item) => item.id === id && id !== pinned.id && canReplace(integrationID, item, active)))
      // The thread left its preferred subscriptions because they couldn't be used, so only a reading can bring one back.
      .filter((item) =>
        before.preferred.includes(item.id) && !isKey(item) ? isUnusable(item.id, RETURN_MARGIN) === false : !isUnusable(item.id),
      )
      // API keys come last, because they bill per token.
      .toSorted((a, b) => Number(isKey(a)) - Number(isKey(b)))
    let next: CredentialConnection | undefined
    for (const candidate of candidates) {
      if (!(await resolve(candidate))) continue
      next = candidate
      break
    }
    // A default that can't sign in can't take over, so the pin stays as it is.
    if (!next && !isDefault && active?.type === "credential" && (isSignedOut(active.id) || !(await resolve(active)))) return false
    // An account that refuses while Tally shows it as usable leaves the order, because the server would send the thread
    // straight back to it. A removed one stays, because the server puts the account's next login in its place.
    const isRemoved = (id: string) => !accounts.some((item) => item.id === id)
    const others = order.filter((id) => id !== pinned.id || isRemoved(id) || isUnusable(id))
    // Pinning the default keeps the others, which can work again after a reset or an outage. An API key is only followed:
    // it has no limit that would ever move the thread off it.
    const keepsOrder = [...others, ...before.preferred].some((id) => id !== pinned.id && !isRemoved(id))
    const account = next ?? (keepsOrder && active?.type === "credential" && !isKey(active) ? active : undefined)
    let replaced = false
    // Subagents share the pin and can fail together; only the first one reports it.
    const { rootID, pin, changed } = await write(pinnedSession.id, integrationID, (current) => {
      if (current.account !== pinned.id || (!next && isDefault)) return current
      replaced = JSON.stringify(current) !== JSON.stringify(before)
      if (replaced) return current
      const rest = others.filter((id) => id !== account?.id)
      const position = account && order.includes(account.id) ? order.indexOf(account.id) : order.length
      const isKeyID = (id: string) => accounts.some((item) => item.id === id && isKey(item))
      // A subscription skipped while Tally shows it as usable goes behind, for the same reason as above.
      const preferred = rest.filter(
        (id) => order.indexOf(id) < position && (before.preferred.includes(id) || isRemoved(id) || isUnusable(id) || isKeyID(id)),
      )
      // First in the order, a key would look like the user's choice, and the server would never leave it.
      if (next && isKey(next) && !preferred.length) return { account: next.id, backups: [], preferred: rest }
      return { account: account?.id, backups: account ? rest.filter((id) => !preferred.includes(id)) : [], preferred }
    })
    if (replaced) return fallBack(sessionID, integrationID, pinned, reason)
    if (!changed) return pin.account !== pinned.id
    // A parent's pin that names the refused account too is moved, and reported, when the retry fails.
    if (!account && readPins((await holder(rootID, integrationID)).metadata)[integrationID] === pinned.id) return true
    const left = pinned.label ? `${name} account "${pinned.label}"` : `The ${name} account this thread was using`
    const uses = next
      ? before.preferred.includes(next.id)
        ? `"${label(next)}" again`
        : `its backup, "${label(next)}"`
      : account
        ? `the default account, "${label(account)}"`
        : await followed(rootID, details)
    const message = `${left} ${reason}. This thread now uses ${uses}.`
    await ctx.session.synthetic({
      sessionID: rootID,
      text: `<account-notice>${message} Mention this to the user in one sentence in your next reply. It needs no other action.</account-notice>`,
      description: message,
      resume: false,
    })
    return true
  }

  const pinned: Accounts["pinned"] = async (sessionID, integrationID) => {
    const id = readPins((await holder(sessionID, integrationID)).metadata)[integrationID]
    if (!id) return undefined
    const { active, accounts } = await integration(integrationID)
    const connection = accounts.find((item) => item.id === id)
    // Ends because each account it leaves is used up or out of the order.
    const next = async (reason: string) =>
      (await fallBack(sessionID, integrationID, connection ?? { id }, reason)) ? pinned(sessionID, integrationID) : undefined
    if (!connection) return next("was removed")
    if (!canReplace(integrationID, connection, active)) return next("signs in differently from the new default account")
    const credential = await resolve(connection)
    return credential ? { connection, credential } : next("couldn't sign in")
  }

  return {
    async list(sessionID) {
      const { data } = await ctx.integration.list()
      const items = data.map(async ({ id, name, connections }) => {
        const accounts = connections.filter((item): item is CredentialConnection => item.type === "credential")
        if (accounts.length < 2) return []
        return [{ id, name, accounts, pinned: readPins((await holder(sessionID, id)).metadata)[id] }]
      })
      return (await Promise.all(items)).flat()
    },

    async set(sessionID, integrationID, credentialID) {
      const details = await integration(integrationID)
      const { name, active, accounts } = details
      if (credentialID === null) {
        await write(sessionID, integrationID, () => UNPINNED)
        return `For ${name}, this thread uses ${await followed(sessionID, details)}.`
      }
      const account = accounts.find((item) => item.id === credentialID)
      if (!account) throw new Refused(`That ${name} account is no longer saved.`)
      if (!canReplace(integrationID, account, active))
        throw new Refused(
          `"${account.label}" signs in a different way from the default ${name} account, "${label(active)}", so a thread can't switch to it.`,
        )
      await write(sessionID, integrationID, () => ({ ...UNPINNED, account: account.id }))
      return `This thread and the agents it starts use the ${name} account "${account.label}".`
    },

    pinned,

    async active(integrationID) {
      const connection = await ctx.integration.connection.active(integrationID).catch(() => undefined)
      const credential = connection?.type === "credential" && (await resolve(connection))
      return credential ? { connection, credential } : undefined
    },

    async saved(integrationID) {
      const { accounts } = await integration(integrationID)
      return (await Promise.all(accounts.map(resolve))).filter((credential) => credential !== undefined)
    },

    fallBack,
  }
}
