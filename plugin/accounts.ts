import type { Plugin } from "@opencode/plugin"
import { BACKUPS_KEY, canReplace, METADATA_KEY, readBackups, readPins, type CredentialConnection } from "./rpc.ts"
import { subscriptionOf, thisMachine, usedUp } from "./display.ts"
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
}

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
   * Moves the thread to a backup that isn't used up and can sign in, or to the default account without one, unless it
   * already left the pinned one, and tells the user why. False when there is nothing to fall back to because the pinned
   * account is also the default.
   */
  fallBack(sessionID: string, integrationID: string, pinned: { id: string; label?: string }, reason: string): Promise<boolean>
}

// Every location's plugin instance shares this process and can write the same session.
let writes: Promise<unknown> = Promise.resolve()

export function createAccounts(ctx: Context, tally: Pick<Tally, "state">, t3 = T3_HOME): Accounts {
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
      const backups = readBackups(session.metadata)
      const current: Pin = { account: pins[integrationID], backups: backups[integrationID] ?? [] }
      const pin = change(current)
      if (pin === current) return { rootID: session.id, pin, changed: false }
      delete pins[integrationID]
      delete backups[integrationID]
      if (pin.account) pins[integrationID] = pin.account
      if (pin.backups.length) backups[integrationID] = pin.backups
      const { [METADATA_KEY]: _pins, [BACKUPS_KEY]: _backups, ...metadata } = session.metadata ?? {}
      if (Object.keys(pins).length) metadata[METADATA_KEY] = pins
      if (Object.keys(backups).length) metadata[BACKUPS_KEY] = backups
      await ctx.session.update({ sessionID: session.id, metadata })
      return { rootID: session.id, pin, changed: true }
    })
    writes = result.catch(() => {})
    return result
  }

  const resolve = (connection: CredentialConnection) =>
    ctx.integration.connection.resolve(connection).catch(() => undefined)

  /** The backups Tally doesn't show as used up, or all of them when it doesn't answer. API keys come last. */
  const withAllowance = async (integrationID: string, backups: CredentialConnection[]) => {
    const isKey = (backup: CredentialConnection) => Number(backup.method === "key")
    const ordered = backups.toSorted((a, b) => isKey(a) - isKey(b))
    const state = backups.length ? await tally.state().catch(() => undefined) : undefined
    const machine = state && thisMachine(state)
    if (!machine) return ordered
    const threshold = machine.failover.find((rule) => rule.integration === integrationID)?.thresholdPercent ?? 0
    return ordered.filter((backup) => {
      const login = machine.logins.find(({ id }) => id === backup.id)
      const subscription = login && subscriptionOf(state, login)
      return !subscription || !usedUp(subscription, threshold)
    })
  }

  const fallBack: Accounts["fallBack"] = async (sessionID, integrationID, pinned, reason) => {
    const details = await integration(integrationID)
    const { name, active, accounts } = details
    const isDefault = active?.type === "credential" && active.id === pinned.id
    const pinnedSession = await holder(sessionID, integrationID)
    const saved = (readBackups(pinnedSession.metadata)[integrationID] ?? []).flatMap((id) =>
      accounts.filter((item) => item.id === id && id !== pinned.id && canReplace(integrationID, item, active)),
    )
    let backup: CredentialConnection | undefined
    for (const candidate of await withAllowance(integrationID, saved)) {
      if (!(await resolve(candidate))) continue
      backup = candidate
      break
    }
    // Pinning the default keeps the backups, which can work again after a reset or an outage. An API key is only followed:
    // it has no limit that would ever move the thread off it.
    const keepsBackups = saved.length > 0 && active?.type === "credential" && active.method !== "key"
    const account = backup ?? (keepsBackups ? active : undefined)
    // Subagents share the pin and can fail together; only the first one reports it.
    const { rootID, pin, changed } = await write(pinnedSession.id, integrationID, (current) => {
      if (current.account !== pinned.id || (!backup && isDefault)) return current
      // The account it leaves isn't kept, so accounts that all refuse can't pass a request around forever.
      const backups = current.backups.filter((id) => id !== account?.id && saved.some((item) => item.id === id))
      return account ? { account: account.id, backups } : { backups: [] }
    })
    if (!changed) return pin.account !== pinned.id
    // A parent's pin that names the refused account too is moved, and reported, when the retry fails.
    if (!account && readPins((await holder(rootID, integrationID)).metadata)[integrationID] === pinned.id) return true
    const left = pinned.label ? `${name} account "${pinned.label}"` : `The ${name} account this thread was using`
    const next = backup
      ? `its backup, "${label(backup)}"`
      : account
        ? `the default account, "${label(account)}"`
        : await followed(rootID, details)
    const message = `${left} ${reason}. This thread now uses ${next}.`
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
    // Ends because each move uses up a backup.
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
        await write(sessionID, integrationID, () => ({ backups: [] }))
        return `For ${name}, this thread uses ${await followed(sessionID, details)}.`
      }
      const account = accounts.find((item) => item.id === credentialID)
      if (!account) throw new Refused(`That ${name} account is no longer saved.`)
      if (!canReplace(integrationID, account, active))
        throw new Refused(
          `"${account.label}" signs in a different way from the default ${name} account, "${label(active)}", so a thread can't switch to it.`,
        )
      await write(sessionID, integrationID, () => ({ account: account.id, backups: [] }))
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
