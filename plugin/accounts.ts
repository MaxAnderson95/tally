import type { Plugin } from "@opencode/plugin"
import { BACKUPS_KEY, canReplace, METADATA_KEY, readBackups, readPins, type CredentialConnection } from "./rpc.ts"
import { billsBeyondPlan, subscriptionOf, thisMachine, usedUp } from "./display.ts"
import type { Credential } from "./swap.ts"
import type { Tally } from "./tally.ts"

export type Context = Pick<Parameters<Plugin.Plugin["setup"]>[0], "integration" | "session">

export interface Pinned {
  connection: CredentialConnection
  credential: Credential
}

/** A pinned account that can't be used now and has no backup to take over, with the reason written for the user. */
export interface Unusable {
  connection: CredentialConnection
  problem: string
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
  /**
   * The account a session is pinned to, after moving the thread to a backup if it can't be used. A request must not be
   * sent for an unusable one: any other account is one the thread wasn't given.
   */
  pinned(sessionID: string, integrationID: string): Promise<Pinned | Unusable | undefined>
  /** The default account, when it is a saved one. */
  active(integrationID: string): Promise<Pinned | undefined>
  /** The credentials of every saved account that can sign in. */
  saved(integrationID: string): Promise<Credential[]>
  /**
   * Moves the thread to a backup that isn't used up and can sign in, or to the default account if it has no backups,
   * unless it already left the pinned one, and tells the user why. False when it stays: the pinned account is also the
   * default, or none of its backups can take over now. They may later, so the thread keeps them.
   */
  fallBack(sessionID: string, integrationID: string, pinned: { id: string; label?: string }, reason: string): Promise<boolean>
}

// Every location's plugin instance shares this process and can write the same session.
let writes: Promise<unknown> = Promise.resolve()

// A request waits for this, and without an answer the backups are taken in order.
const USAGE_TIMEOUT_MS = 2_000

export function createAccounts(ctx: Context, tally: Pick<Tally, "state">): Accounts {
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
  const describe = (name: string, account?: { label?: string }) =>
    account?.label ? `${name} account "${account.label}"` : `The ${name} account this thread was using`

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

  /**
   * The backups Tally doesn't show as used up. Those that can or might bill beyond a plan count only when no other is
   * left, and those without a plan, which bill every request, only after that.
   */
  const withAllowance = async (integrationID: string, backups: CredentialConnection[]) => {
    const state = backups.length ? await tally.state(USAGE_TIMEOUT_MS).catch(() => undefined) : undefined
    const machine = state && thisMachine(state)
    if (!machine) return backups
    const threshold = machine.failover.find((rule) => rule.integration === integrationID)?.thresholdPercent ?? 0
    const subscription = ({ id }: CredentialConnection) => {
      const login = machine.logins.find((login) => login.id === id)
      return login && subscriptionOf(state, login)
    }
    const usable = backups.filter((backup) => {
      const found = subscription(backup)
      return !found || !usedUp(found, threshold)
    })
    const plans = usable.filter((backup) => subscription(backup)?.kind === "subscription")
    const free = plans.filter((backup) => {
      const found = subscription(backup)
      return !!found?.usage && !billsBeyondPlan(found) && found.usage.extraUsage?.enabled !== null
    })
    return [free, plans].find((group) => group.length) ?? usable
  }

  const fallBack: Accounts["fallBack"] = async (sessionID, integrationID, pinned, reason) => {
    const { name, active, accounts } = await integration(integrationID)
    const isDefault = active?.type === "credential" && active.id === pinned.id
    const listed = readBackups((await root(sessionID)).metadata)[integrationID] ?? []
    const saved = listed.flatMap((id) =>
      accounts.filter((item) => item.id === id && id !== pinned.id && canReplace(integrationID, item, active)),
    )
    let backup: CredentialConnection | undefined
    for (const candidate of await withAllowance(integrationID, saved)) {
      if (!(await resolve(candidate))) continue
      backup = candidate
      break
    }
    // Counts backups that sign in differently from the default too, because the default can change back.
    const hasBackups = listed.some((id) => id !== pinned.id && accounts.some((item) => item.id === id))
    const stays = !backup && (isDefault || hasBackups)
    // Subagents share the pin and can fail together; only the first one reports it.
    const { rootID, pin, changed } = await write(sessionID, integrationID, (current) => {
      // Someone may have changed the backups since they were read.
      if (current.account !== pinned.id || stays || String(current.backups) !== String(listed)) return current
      // The account it leaves isn't kept, so accounts that all refuse can't pass a request around forever.
      const backups = backup ? current.backups.filter((id) => id !== backup.id && saved.some((item) => item.id === id)) : []
      return { account: backup?.id, backups }
    })
    if (!changed) return pin.account !== pinned.id
    const next = backup ? `its backup, "${label(backup)}"` : `the default account, "${label(active)}"`
    const message = `${describe(name, pinned)} ${reason}. This thread now uses ${next}.`
    await ctx.session.synthetic({
      sessionID: rootID,
      text: `<account-notice>${message} Mention this to the user in one sentence in your next reply. It needs no other action.</account-notice>`,
      description: message,
      resume: false,
    })
    return true
  }

  const pinned: Accounts["pinned"] = async (sessionID, integrationID) => {
    const id = readPins((await root(sessionID)).metadata)[integrationID]
    if (!id) return undefined
    const { name, active, accounts } = await integration(integrationID)
    const connection = accounts.find((item) => item.id === id)
    // Ends because each move uses up a backup.
    const next = async (reason: string) => {
      if (await fallBack(sessionID, integrationID, connection ?? { id }, reason)) return pinned(sessionID, integrationID)
      if (active?.type === "credential" && active.id === id) return undefined
      return {
        connection: connection ?? ({ type: "credential", id, label: id, method: "key" } as const),
        problem: `${describe(name, connection)} ${reason}, and no backup can take over now. This thread keeps its accounts. Try again later, pin it to another account, or return it to the default.`,
      }
    }
    if (!connection) return next("was removed")
    if (!canReplace(integrationID, connection, active)) return next("signs in differently from the new default account")
    const credential = await resolve(connection)
    return credential ? { connection, credential } : next("couldn't sign in")
  }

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
