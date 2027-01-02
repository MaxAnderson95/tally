import type { Plugin } from "@opencode/plugin"
import { Refused, type Accounts } from "./accounts.ts"
import { pinsText, quotaOnly, sleepSummary, statusText, subscriptionOf } from "./display.ts"
import { TallyError, type Login, type Machine, type State, type Tally } from "./tally.ts"

type ToolEditor = Parameters<Parameters<Parameters<Plugin.Plugin["setup"]>[0]["tool"]["transform"]>[0]>[0]

const same = (a: string, b: string) => a.trim().toLowerCase() === b.trim().toLowerCase()

/** Makes a login its machine's default account. Resolves to a sentence for the user. */
export async function activate(tally: Tally, machineID: string, loginID: string): Promise<string> {
  const state = await tally.activate(machineID, loginID)
  const machine = state.machines.find(({ id }) => id === machineID)
  const login = machine?.logins.find(({ id }) => id === loginID)
  const until = machine?.failover.find((rule) => rule.integration === login?.integration)?.sleepingUntil
  const note = until ? ` ${sleepSummary(until)}.` : ""
  return `${machine?.name ?? machineID} uses the ${login?.integration ?? "chosen"} account "${login?.label ?? loginID}" by default.${note} Threads pinned to an account are unchanged.`
}

const list = (logins: Login[]) =>
  logins.map((login) => `"${login.label}" (${login.integration}${login.active ? ", active" : ""}, ${login.id})`).join(", ") || "none"

/** The logins on a machine that a label, subscription name or ID stands for. */
const matching = (state: State, machine: Machine, account: string, provider?: string) =>
  machine.logins.filter(
    (login) =>
      (!provider || same(login.integration, provider)) &&
      (login.id === account || [login.label, subscriptionOf(state, login)?.name].some((value) => value && same(value, account))),
  )

function theLogin(state: State, machine: Machine, account: string, provider?: string): Login {
  const matches = matching(state, machine, account, provider)
  // A T3 Code account can share its name with a saved login.
  if (state.subscriptions.some((sub) => quotaOnly(sub) && (provider ? same(sub.provider, provider) : same(sub.name, account)))) {
    const hint = matches.length ? " Give the provider or login ID to choose the other account." : ""
    throw new Refused(`Tally can only show quotas for Antigravity accounts.${hint}`)
  }
  if (matches.length === 1) return matches[0]
  throw new Refused(
    `${matches.length ? "Several accounts match" : "No account matches"} "${account}" on ${machine.name}. Accounts there: ${list(machine.logins)}.${matches.length ? " Give the provider, or the account's ID." : ""}`,
  )
}

/** The named machine, or every machine with this one first. */
function machines(state: State, name?: string): Machine[] {
  if (!name) return state.machines.toSorted((a, b) => Number(b.id === state.machineId) - Number(a.id === state.machineId))
  const matches = state.machines.filter((item) => item.id === name || same(item.name, name) || same(item.defaultName, name))
  if (matches.length === 1) return matches
  throw new Refused(
    `${matches.length ? "Several machines are" : "No machine is"} called "${name}". Machines: ${state.machines.map((item) => `${item.name} (${item.id})`).join(", ")}.`,
  )
}

async function setDefault(tally: Tally, account: string, provider?: string, name?: string): Promise<string> {
  const state = await tally.state()
  const [machine] = machines(state, name)
  return activate(tally, machine.id, theLogin(state, machine, account, provider).id)
}

async function listPins(tally: Tally, filter: { account?: string; provider?: string; machine?: string; archived?: boolean }): Promise<string> {
  const state = await tally.state()
  const sections = machines(state, filter.machine).map(async (machine) => {
    if (machine.connection === "offline") return `${machine.name}: offline, so its pins are unknown.`
    const wanted = filter.account && new Set(matching(state, machine, filter.account).map(({ id }) => id))
    try {
      const pins = (await tally.threadPins(machine.id)).filter(
        (pin) =>
          (filter.archived || !pin.archived) &&
          (!filter.provider || same(pin.integration, filter.provider)) &&
          (!wanted || wanted.has(pin.loginId) || pin.loginId === filter.account),
      )
      return pinsText(state, machine, pins, Date.now())
    } catch (error) {
      if (!(error instanceof TallyError)) throw error
      return `${machine.name}: its pins could not be read. ${error.message}`
    }
  })
  return (await Promise.all(sections)).join("\n\n")
}

/** Changes each thread on whichever machine has it. Resolves to one line per thread; a failure doesn't stop the rest. */
async function eachThread(
  tally: Tally,
  threads: string[],
  name: string | undefined,
  change: (state: State, machine: Machine, thread: string) => Promise<string>,
): Promise<string> {
  const state = await tally.state()
  const lines: string[] = []
  for (const thread of new Set(threads)) {
    let problem: string | undefined
    let done: string | undefined
    for (const machine of machines(state, name)) {
      try {
        done = await change(state, machine, thread)
        break
      } catch (error) {
        if (!(error instanceof Refused || error instanceof TallyError)) throw error
        if (!(error instanceof TallyError && error.code === "thread_not_found")) problem ??= `${machine.name}: ${error.message}`
      }
    }
    lines.push(`- ${thread}: ${done ?? `not changed. ${problem ?? "No machine has this thread."}`}`)
  }
  return lines.join("\n")
}

const pin = (tally: Tally, input: { threads: string[]; account: string; backups?: string[]; provider?: string; machine?: string }) =>
  eachThread(tally, input.threads, input.machine, async (state, machine, thread) => {
    const login = theLogin(state, machine, input.account, input.provider)
    const backups = (input.backups ?? []).map((account) => theLogin(state, machine, account, login.integration))
    await tally.pinThread(machine.id, thread, login.integration, login.id, backups.map(({ id }) => id))
    const then = backups.length ? `, then ${backups.map(({ label }) => `"${label}"`).join(", ")}` : ""
    return `uses the ${login.integration} account "${login.label}"${then} on ${machine.name}, from its next model request.${backups.length ? "" : " It has no backups to move to when that account is used up."}`
  })

const unpin = (tally: Tally, input: { threads: string[]; provider?: string; machine?: string }) =>
  eachThread(tally, input.threads, input.machine, async (_, machine, thread) => {
    const integrations = new Set(machine.logins.map(({ integration }) => integration))
    const chosen = [...integrations].filter((integration) => !input.provider || same(integration, input.provider))
    if (!chosen.length) throw new Refused(`This machine has no ${input.provider ?? "saved"} account.`)
    for (const integration of chosen) await tally.unpinThread(machine.id, thread, integration)
    return `has no pin of its own ${input.provider ? `for ${chosen[0]} ` : ""}on ${machine.name}. It uses the active account, or as a T3 Code delegate its parent thread's pin.`
  })

async function ownPins(accounts: Accounts, sessionID: string): Promise<string> {
  const pins = (await accounts.list(sessionID)).flatMap(({ id, accounts, pinned }) => {
    const account = accounts.find((item) => item.id === pinned)
    return account ? [`"${account.label}" for ${id}`] : []
  })
  return `This thread: ${pins.length ? `uses ${pins.join(", ")}` : "follows this machine's active accounts"}`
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

const PERMISSION = "Call it when the user asks, or when their instructions already allow it."

const API_DESCRIPTION = [
  "Call the Tally API for anything the other Tally tools don't cover, such as failover rules, warm-ups, colors, the menu bar's accounts, recorded activity, or POST /refresh to read usage now.",
  "GET /openapi.yaml describes every endpoint and body, and GET /state holds the machine, subscription and login IDs that paths need.",
  "Change settings only when the user asks or has given standing permission.",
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

  const pinned = { codemode: { pinned: true } }
  const provider = text("Provider ID, such as anthropic. Needed only when the account name exists on several providers.")
  const account = text("Account label as saved, subscription name, or login ID.")
  const threads = {
    type: "array",
    items: { type: "string" },
    minItems: 1,
    description: "T3 Code thread IDs or OpenCode session IDs, on any linked machine. Defaults to this thread.",
  } as const

  tools.add({
    name: "tally_usage",
    description:
      "Show each account's remaining usage, resets and extra usage, including Antigravity quotas cached by T3 Code. For saved logins, show which account is active on each machine and in this thread.",
    input: { type: "object", properties: {}, additionalProperties: false },
    options: pinned,
    execute: (_, call) =>
      answer(
        async () => `${statusText(await tally.state(), Date.now())}\n\n${await ownPins(accounts, call.sessionID)}`,
        "Usage is not available.",
      ),
  })

  tools.add({
    name: "tally_set_default_account",
    description: `Change a machine's default account for a provider, which every thread there without a pin uses. A change puts that provider's failover to sleep for two hours on that machine. ${PERMISSION}`,
    input: {
      type: "object",
      properties: { account, provider, machine: text("Machine name. Defaults to this machine.") },
      required: ["account"],
      additionalProperties: false,
    },
    options: pinned,
    execute(input) {
      const { account, provider, machine } = input as { account: string; provider?: string; machine?: string }
      return answer(() => setDefault(tally, account, provider, machine), "Not switched.")
    },
  })

  tools.add({
    name: "tally_list_pins",
    description:
      "List the threads pinned to an account on every machine, most recently active first: session ID and T3 thread ID, the account, its tightest limit, whether extra usage is on, backups, and what needs attention. Either ID works in tally_pin_threads, which changes a pin without unpinning first, and tally_unpin_threads. Subagents and T3 Code delegates use their parent thread's pin and are not listed, except a delegate with a pin of its own.",
    input: {
      type: "object",
      properties: {
        account: text("Only threads pinned to this account."),
        provider: text("Only this provider, such as anthropic."),
        machine: text("Only this machine."),
        archived: { type: "boolean", description: "Include archived threads." },
      },
      additionalProperties: false,
    },
    options: pinned,
    execute: (input) => answer(() => listPins(tally, input as Parameters<typeof listPins>[1]), "Pins are not available."),
  })

  tools.add({
    name: "tally_pin_threads",
    description: [
      "Make threads and their subagents use one account, whichever is the default, starting with the next model request. Replaces their earlier pin for that provider, backups included.",
      "T3 Code delegates on the same machine use it too, unless they have their own pin.",
      "Backups are tried in order when the account is used up, and the thread returns to a better one after its reset. A thread leaves an account with extra usage on before it bills, for the default account when no backup has usage left.",
      PERMISSION,
    ].join(" "),
    input: {
      type: "object",
      properties: {
        account,
        backups: { type: "array", items: { type: "string" }, description: "Accounts to use next, best first." },
        threads,
        provider,
        machine: text("Machine the threads are on. Found by itself when left out."),
      },
      required: ["account"],
      additionalProperties: false,
    },
    options: pinned,
    execute: (input, call) =>
      answer(
        () => pin(tally, { threads: [call.sessionID], ...(input as Omit<Parameters<typeof pin>[1], "threads">) }),
        "Not pinned.",
      ),
  })

  tools.add({
    name: "tally_unpin_threads",
    description: `Remove threads' own pins. They return to their machine's default account, or a T3 Code delegate to its parent thread's pin. ${PERMISSION}`,
    input: {
      type: "object",
      properties: {
        threads,
        provider: text("Only this provider's pin, such as anthropic. Defaults to all of them."),
        machine: text("Machine the threads are on. Found by itself when left out."),
      },
      additionalProperties: false,
    },
    options: pinned,
    execute: (input, call) =>
      answer(
        () => unpin(tally, { threads: [call.sessionID], ...(input as Omit<Parameters<typeof unpin>[1], "threads">) }),
        "Not unpinned.",
      ),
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
