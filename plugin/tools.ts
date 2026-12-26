import type { Plugin } from "@opencode/plugin"
import { Refused, type Accounts } from "./accounts.ts"
import { statusText, subscriptionOf } from "./display.ts"
import { TallyError, type State, type Tally } from "./tally.ts"

type ToolEditor = Parameters<Parameters<Parameters<Plugin.Plugin["setup"]>[0]["tool"]["transform"]>[0]>[0]

const same = (a: string, b: string) => a.trim().toLowerCase() === b.trim().toLowerCase()

/** Makes a login its machine's default account. Resolves to a sentence for the user. */
export async function activate(tally: Tally, machineID: string, loginID: string): Promise<string> {
  const state = await tally.activate(machineID, loginID)
  const machine = state.machines.find(({ id }) => id === machineID)
  const login = machine?.logins.find(({ id }) => id === loginID)
  return `${machine?.name ?? machineID} uses the ${login?.integration ?? "chosen"} account "${login?.label ?? loginID}" by default. Threads pinned to an account are unchanged.`
}

async function switchMachine(tally: Tally, account: string, provider?: string, name?: string): Promise<string> {
  const state = await tally.state()
  const machine = state.machines.find((item) => (name ? item.id === name || same(item.name, name) : item.id === state.machineId))
  if (!machine)
    throw new Refused(`No machine is called "${name}". Machines: ${state.machines.map((item) => item.name).join(", ")}.`)
  const logins = machine.logins.filter((login) => !provider || same(login.integration, provider))
  const matches = logins.filter(
    (login) => login.id === account || [login.label, subscriptionOf(state, login)?.name].some((value) => value && same(value, account)),
  )
  if (matches.length !== 1)
    throw new Refused(
      `${matches.length ? "Several accounts match" : "No account matches"} "${account}" on ${machine.name}. Accounts there: ${accountList(logins)}.${matches.length ? " Give the provider too." : ""}`,
    )
  return activate(tally, machine.id, matches[0].id)
}

const accountList = (logins: State["machines"][number]["logins"]) =>
  logins.map((login) => `"${login.label}" (${login.integration}${login.active ? ", active" : ""}, ${login.id})`).join(", ") || "none"

async function switchThread(accounts: Accounts, sessionID: string, account: string, provider?: string): Promise<string> {
  const all = await accounts.list(sessionID)
  const scoped = provider ? all.filter((item) => same(item.id, provider) || same(item.name, provider)) : all
  if (same(account, "default")) {
    const targets = provider ? scoped : scoped.filter((item) => item.pinned)
    if (!targets.length) return "This thread already follows the default account."
    const results: string[] = []
    for (const item of targets) results.push(await accounts.set(sessionID, item.id, null))
    return results.join("\n")
  }
  const matches = scoped.flatMap((item) =>
    item.accounts.filter((entry) => entry.id === account || same(entry.label, account)).map((entry) => ({ item, entry })),
  )
  if (matches.length !== 1) {
    const listing = all
      .map(({ id, name, accounts, pinned }) => {
        const rows = accounts.map((item, index) => {
          const notes = [index === 0 && "default", item.id === pinned && "this thread"].filter(Boolean)
          return `- ${item.label}${notes.length ? ` (${notes.join(", ")})` : ""}`
        })
        return [`${name} (${id})${pinned ? "" : ", this thread follows the default"}:`, ...rows].join("\n")
      })
      .join("\n\n")
    throw new Refused(
      `${matches.length ? "Several accounts match" : "No saved account matches"} "${account}". ${listing ? `Saved accounts:\n\n${listing}` : "No provider has more than one saved account."}`,
    )
  }
  return accounts.set(sessionID, matches[0].item.id, matches[0].entry.id)
}

async function threadPins(accounts: Accounts, sessionID: string): Promise<string> {
  const pins = (await accounts.list(sessionID)).flatMap(({ id, accounts, pinned }) => {
    const account = accounts.find((item) => item.id === pinned)
    return account ? [`"${account.label}" for ${id}`] : []
  })
  return `This thread: ${pins.length ? `pinned to ${pins.join(", ")}` : "follows this machine's active accounts"}`
}

// These hand out or manage tokens, which must never reach the model.
const PRIVATE = new Set(["pairing-codes", "pair", "links", "clients"])

/** Calls the API for the model, except what only a person may do. */
export async function callApi(
  tally: Tally,
  input: { method: string; path: string; body?: unknown; userConfirmed?: boolean },
): Promise<string> {
  // Plain segments only. An encoded or relative path could name a refused endpoint in a way this check misses.
  if (!/^(\/[\w~:-][\w.~:-]*)+$/.test(input.path))
    throw new Refused('Give a plain path under /api/v2, such as "/state", without a query, encoding or trailing slash.')
  const segments = input.path.toLowerCase().split("/")
  if (segments.some((segment) => PRIVATE.has(segment)))
    throw new Refused("Pairing, links and clients are managed in Tally's own apps and command line, not here.")
  if (segments.includes("events")) throw new Refused("The event stream never ends. Read /state instead.")
  if (segments.includes("resets") && input.userConfirmed !== true)
    throw new Refused(
      "This spends or acknowledges a banked reset. Ask the user about this specific one, and set userConfirmed only after they agree.",
    )
  const result = await tally.request(input.method, input.path, input.body)
  if (result === undefined) return "Done."
  return typeof result === "string" ? result : JSON.stringify(result)
}

const API_DESCRIPTION = [
  "Call the Tally API for anything the other Tally tools don't cover, such as failover rules, warm-ups, pins, colors, recorded activity, or POST /refresh to read usage now.",
  "GET /openapi.yaml describes every endpoint and body, and GET /state holds the machine, subscription and login IDs that paths need.",
  "Change settings only when the user asks.",
  "Spending a banked reset (POST /machines/{machineId}/resets) is irreversible. That call and .../resets/{operationId}/acknowledge are refused unless userConfirmed is true.",
  "Set userConfirmed only after the user has specifically asked for that one reset or acknowledgement in this conversation. Each further one needs its own request, and low usage is never a reason by itself.",
  "Pairing codes, links and clients are not available.",
].join(" ")

const text = (description: string) => ({ type: "string", description }) as const

export function addTools(tools: ToolEditor, tally: Tally, accounts: Accounts) {
  // A thrown error from a Promise tool becomes a defect, so expected failures return as content.
  const answer = async (run: () => Promise<string>, failed: string) => {
    try {
      return { content: await run() }
    } catch (error) {
      if (error instanceof Refused || error instanceof TallyError) return { content: `${failed} ${error.message}` }
      throw error
    }
  }

  tools.add({
    name: "tally_status",
    description:
      "Show the user's AI subscription accounts: usage left in each window, when it resets, and which account is active on each machine and in this thread.",
    input: { type: "object", properties: {}, additionalProperties: false },
    options: { codemode: { pinned: true } },
    execute: (_, call) =>
      answer(
        async () => `${statusText(await tally.state(), Date.now())}\n\n${await threadPins(accounts, call.sessionID)}`,
        "Usage is not available.",
      ),
  })

  tools.add({
    name: "tally_switch_account",
    description: [
      "Switch to another saved account of a provider, such as from a work to a personal Anthropic account. Call it only when the user asks.",
      'Scope "thread" pins only this thread and its subagents, starting with the next model request, until it is changed; account "default" unpins it.',
      'Scope "machine" changes the default account for every thread on a machine that isn\'t pinned.',
    ].join(" "),
    input: {
      type: "object",
      properties: {
        account: text('Account label as saved, or "default" to unpin this thread.'),
        scope: { type: "string", enum: ["thread", "machine"] },
        provider: text("Provider ID, such as anthropic. Needed only when the label exists on several providers."),
        machine: text('Machine name, for scope "machine". Defaults to this machine.'),
      },
      required: ["account", "scope"],
      additionalProperties: false,
    },
    options: { codemode: { pinned: true } },
    execute(input, call) {
      const { account, scope, provider, machine } = input as {
        account: string
        scope: "thread" | "machine"
        provider?: string
        machine?: string
      }
      return answer(
        () =>
          scope === "thread"
            ? switchThread(accounts, call.sessionID, account, provider)
            : switchMachine(tally, account, provider, machine),
        "Not switched.",
      )
    },
  })

  tools.add({
    name: "tally_api",
    description: API_DESCRIPTION,
    input: {
      type: "object",
      properties: {
        method: { type: "string", enum: ["GET", "POST", "PUT", "PATCH", "DELETE"] },
        path: text('Path under /api/v2, such as "/state".'),
        body: { type: "object", description: "JSON body." },
        userConfirmed: {
          type: "boolean",
          description: "True only when the user specifically asked for this one reset or acknowledgement.",
        },
      },
      required: ["method", "path"],
      additionalProperties: false,
    },
    execute: (input) => answer(() => callApi(tally, input as Parameters<typeof callApi>[1]), "Refused or failed."),
  })
}
