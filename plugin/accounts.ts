import type { Plugin } from "@opencode/plugin"
import { BACKUPS_KEY, canReplace, METADATA_KEY, readBackups, readPins, type CredentialConnection } from "./rpc.ts"
import type { Credential } from "./swap.ts"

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

/** Owns which saved account each thread uses. A thread is a root session with its subagents. */
export interface Accounts {
  /** Integrations with at least two saved accounts, and the account this session's thread is pinned to on each. */
  list(sessionID: string): Promise<{ id: string; name: string; accounts: CredentialConnection[]; pinned?: string }[]>
  /** Pins the thread without backups, or returns it to the default with `null`. Resolves to a sentence for the user. */
  set(sessionID: string, integrationID: string, credentialID: string | null): Promise<string>
  /** The usable account a session is pinned to. An account that can't be used falls back first. */
  pinned(sessionID: string, integrationID: string): Promise<Pinned | undefined>
  /** The default account, when it is a saved one. */
  active(integrationID: string): Promise<Pinned | undefined>
  /**
   * Every saved account that can sign in, as first seen by this process. Identifiers saved with a login never change,
   * but its token does: `fresh` reads the current ones.
   */
  saved(integrationID: string, options?: { fresh: boolean }): Promise<Credential[]>
  /**
   * Moves the thread to its next backup, or to the default account without one, unless it already left the pinned one,
   * and tells the user why. False when there is nothing to fall back to because the pinned account is also the default.
   */
  fallBack(sessionID: string, integrationID: string, pinned: { id: string; label?: string }, reason: string): Promise<boolean>
}

// Every location's plugin instance shares this process and can write the same session.
let writes: Promise<unknown> = Promise.resolve()
// Failures are kept too, so a signed-out account can't slow every request down with another attempt to refresh it.
const seen = new Map<string, Promise<Credential | undefined>>()

export function createAccounts(ctx: Context): Accounts {
  const root = async (sessionID: string) => {
    let session = await ctx.session.get({ sessionID })
    while (session.parentID) session = await ctx.session.get({ sessionID: session.parentID })
    return session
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

  const fallBack: Accounts["fallBack"] = async (sessionID, integrationID, pinned, reason) => {
    const { name, active, accounts } = await integration(integrationID)
    const isDefault = active?.type === "credential" && active.id === pinned.id
    // Subagents share the pin and can fail together; only the first one reports it.
    const { rootID, pin, changed } = await write(sessionID, integrationID, (current) => {
      if (current.account !== pinned.id) return current
      // Each backup is tried once, so accounts that all refuse can't pass a request around forever.
      const [account, ...backups] = current.backups.filter(
        (id) => id !== pinned.id && accounts.some((item) => item.id === id && canReplace(integrationID, item, active)),
      )
      return !account && isDefault ? current : { account, backups }
    })
    if (!changed) return pin.account !== pinned.id
    const account = pinned.label ? `${name} account "${pinned.label}"` : `The ${name} account this thread was using`
    const next = pin.account
      ? `its backup, "${label(accounts.find((item) => item.id === pin.account))}"`
      : `the default account, "${label(active)}"`
    const message = `${account} ${reason}. This thread now uses ${next}.`
    await ctx.session.synthetic({
      sessionID: rootID,
      text: `<account-notice>${message} Mention this to the user in one sentence in your next reply. It needs no other action.</account-notice>`,
      description: message,
      resume: false,
    })
    return true
  }

  const resolve = (connection: CredentialConnection) =>
    ctx.integration.connection.resolve(connection).catch(() => undefined)

  return {
    async list(sessionID) {
      const pins = readPins((await root(sessionID)).metadata)
      const { data } = await ctx.integration.list()
      return data.flatMap((item) => {
        const accounts = item.connections.filter(
          (connection): connection is CredentialConnection => connection.type === "credential",
        )
        return accounts.length < 2 ? [] : [{ id: item.id, name: item.name, accounts, pinned: pins[item.id] }]
      })
    },

    async set(sessionID, integrationID, credentialID) {
      const { name, active, accounts } = await integration(integrationID)
      if (credentialID === null) {
        await write(sessionID, integrationID, () => ({ backups: [] }))
        return `This thread follows the default ${name} account, "${label(active)}".`
      }
      const account = accounts.find((item) => item.id === credentialID)
      if (!account) throw new Refused(`That ${name} account is no longer saved.`)
      if (!canReplace(integrationID, account, active))
        throw new Refused(
          `"${account.label}" signs in a different way from the default ${name} account, "${label(active)}", so a thread can't switch to it.`,
        )
      await write(sessionID, integrationID, () => ({ account: account.id, backups: [] }))
      return `This thread uses the ${name} account "${account.label}". Other threads are unchanged.`
    },

    async pinned(sessionID, integrationID) {
      const id = readPins((await root(sessionID)).metadata)[integrationID]
      if (!id) return undefined
      const { active, accounts } = await integration(integrationID)
      const connection = accounts.find((item) => item.id === id)
      if (!connection) {
        await fallBack(sessionID, integrationID, { id }, "was removed")
        return undefined
      }
      if (!canReplace(integrationID, connection, active)) {
        await fallBack(sessionID, integrationID, connection, "signs in differently from the new default account")
        return undefined
      }
      const credential = await resolve(connection)
      if (!credential) {
        await fallBack(sessionID, integrationID, connection, "couldn't sign in")
        return undefined
      }
      return { connection, credential }
    },

    async active(integrationID) {
      const connection = await ctx.integration.connection.active(integrationID).catch(() => undefined)
      const credential = connection?.type === "credential" && (await resolve(connection))
      return credential ? { connection, credential } : undefined
    },

    async saved(integrationID, { fresh } = { fresh: false }) {
      const { accounts } = await integration(integrationID)
      const credentials = accounts.map((connection) => {
        const known = !fresh && seen.get(connection.id)
        if (known) return known
        const credential = resolve(connection)
        if (!seen.has(connection.id)) seen.set(connection.id, credential)
        return credential
      })
      return (await Promise.all(credentials)).filter((credential) => credential !== undefined)
    },

    fallBack,
  }
}
