/** @jsxImportSource @opentui/solid */
import type { IntegrationInfo } from "@opencode/client"
import { Plugin } from "@opencode/plugin/tui"
import { createEffect, createMemo, createSignal, For, Show } from "solid-js"
import { signInNotices, subscriptionOf, tightest, usageLine } from "./display.ts"
import {
  canReplace,
  readPins,
  SessionAccountRpc,
  TallyRpc,
  type ActivateInput,
  type CredentialConnection,
  type SetInput,
} from "./rpc.ts"
import type { State } from "./tally.ts"

const REFRESH_MS = 15_000
// How long after a person picks an account its change can arrive. The pick has its own toast.
const PICKED_MS = 5_000

interface Choice<Target> {
  title: string
  value: string
  category: string
  description?: string
  footer?: string
  disabled?: boolean
  target: Target
}

/**
 * Picker rows for every provider with at least two accounts a thread can use, the current model's provider first.
 */
export function threadChoices(
  integrations: readonly Pick<IntegrationInfo, "id" | "name" | "connections">[],
  pins: Readonly<Record<string, string>>,
  currentIntegration?: string,
): Choice<Omit<SetInput, "sessionID">>[] {
  return integrations
    .toSorted((a, b) => Number(b.id === currentIntegration) - Number(a.id === currentIntegration))
    .flatMap((integration) => {
      // The host lists the default connection first.
      const active = integration.connections[0]
      const accounts = integration.connections.filter(
        (item): item is CredentialConnection => item.type === "credential" && canReplace(integration.id, item, active),
      )
      if (accounts.length < 2) return []
      const pinned = accounts.find((item) => item.id === pins[integration.id])
      const row = (credentialID: string | null) => ({
        value: `${integration.id}/${credentialID ?? "default"}`,
        category: integration.name,
        target: { integrationID: integration.id, credentialID },
        ...(credentialID === (pinned?.id ?? null) ? { footer: "this thread" } : {}),
      })
      return [
        {
          ...row(null),
          title: "Follow default",
          description: active.type === "credential" ? active.label : active.name,
        },
        ...accounts.map((item) => ({ ...row(item.id), title: item.label })),
      ]
    })
}

/** Picker rows for every machine's providers with at least two accounts, this machine first. */
export function machineChoices(state: State, now: number): Choice<ActivateInput>[] {
  return state.machines
    .toSorted((a, b) => Number(b.id === state.machineId) - Number(a.id === state.machineId))
    .flatMap((machine) =>
      [...Map.groupBy(machine.logins, (login) => login.integration)].flatMap(([integration, logins]) =>
        logins.length < 2
          ? []
          : logins.map((login) => ({
              title: login.label,
              value: `${machine.id}/${login.id}`,
              category: `${machine.name} · ${integration}${machine.connection === "offline" ? " (offline)" : ""}`,
              description: login.needsSignIn ? "needs sign-in" : tightest(subscriptionOf(state, login), now),
              disabled: login.needsSignIn || machine.connection === "offline",
              target: { machineID: machine.id, loginID: login.id },
              ...(login.active ? { footer: "active" } : {}),
            })),
      ),
    )
}

interface Used {
  integration: Pick<IntegrationInfo, "id" | "name">
  account: CredentialConnection
  pinned: boolean
  /** Whether the provider has another account. */
  hasOthers: boolean
}

/** The account a thread uses for every provider with a saved one. */
export function accountsUsed(
  integrations: readonly Pick<IntegrationInfo, "id" | "name" | "connections">[],
  pins: Readonly<Record<string, string>>,
): Used[] {
  return integrations.flatMap(({ id, name, connections }) => {
    const accounts = connections.filter((item) => item.type === "credential")
    const pinned = accounts.find((item) => item.id === pins[id])
    // The host lists the default connection first.
    const account = pinned ?? accounts[0]
    return account ? [{ integration: { id, name }, account, pinned: !!pinned, hasOthers: accounts.length > 1 }] : []
  })
}

/** Sidebar lines naming those accounts, where there is a choice. */
export const accountLines = (used: Used[]): string[] =>
  used.filter(({ hasOthers }) => hasOthers).map(({ integration, account, pinned }) => `${integration.name} · ${account.label}${pinned ? " (this thread)" : ""}`)

/** A sentence for every provider whose account changed. A new sign-in to the same account keeps its label. */
export const switches = (before: Used[], after: Used[]): string[] =>
  after.flatMap(({ integration, account }) => {
    const old = before.find((item) => item.integration.id === integration.id)?.account
    return old && old.id !== account.id && old.label !== account.label ? [`Switched from ${old.label} to ${account.label}`] : []
  })

function reason(error: unknown): string {
  // RPC failures arrive as plain `{ type, message }` objects.
  if (error && typeof error === "object" && "message" in error) return String(error.message)
  return String(error)
}

const locationOf = (context: Plugin.Context) => context.location ?? context.data.location.default()

/** The integration that signs in the prompt's selected model. */
function currentIntegration(context: Plugin.Context): string | undefined {
  const providerID = context.ui.model.current()?.providerID
  const provider = context.data.location.provider.list(locationOf(context))?.find((item) => item.id === providerID)
  return provider?.integrationID ?? providerID
}

const readState = async (context: Plugin.Context) =>
  (await context.client.rpc(TallyRpc).state({}, { location: locationOf(context) })) as State | null

async function pickThreadAccount(context: Plugin.Context) {
  const route = context.ui.router.current()
  const shown = route.type === "session" ? route.sessionID : undefined
  if (shown) await context.data.session.sync(shown)
  const root = shown && context.data.session.root(shown)
  if (root && root !== shown) await context.data.session.sync(root)
  const session = root ? context.data.session.get(root) : undefined
  const location = session?.location ?? locationOf(context)

  context.data.location.integration.invalidate(location)
  await context.data.location.integration.sync(location)
  const options = threadChoices(
    context.data.location.integration.list(location) ?? [],
    readPins(session?.metadata),
    currentIntegration(context),
  )
  if (!options.length) {
    context.ui.toast.show({ message: "No provider has another saved account to switch to.", variant: "info" })
    return
  }

  const value = await context.ui.dialog.select({
    title: root ? "Account for this thread" : "Account for a new thread",
    options,
    current: options.find((item) => item.footer)?.value,
  })
  const target = options.find((item) => item.value === value)?.target
  if (!target) return

  // From the home screen, start the thread now so its first message already uses the chosen account.
  const model = context.ui.model.current()
  const sessionID =
    root ??
    (
      await context.client.session.create({
        location: { directory: location.directory },
        ...(model ? { model: { id: model.modelID, providerID: model.providerID, variant: model.variant } } : {}),
      })
    ).id
  const message = await context.client.rpc(SessionAccountRpc).set({ sessionID, ...target }, { location })
  if (!root) context.ui.router.navigate({ type: "session", sessionID })
  context.ui.toast.show({ message: String(message), variant: "success" })
}

async function pickMachineAccount(context: Plugin.Context) {
  const state = await readState(context)
  if (!state) throw new Error("Tally is not running on the OpenCode server's machine.")
  const options = machineChoices(state, Date.now())
  if (!options.length) {
    context.ui.toast.show({ message: "No machine has another account to switch to.", variant: "info" })
    return
  }
  const integration = currentIntegration(context)
  const active = state.machines
    .find((item) => item.id === state.machineId)
    ?.logins.find((item) => item.active && item.integration === integration)
  const value = await context.ui.dialog.select({
    title: "Default account for a machine",
    options,
    current: active && `${state.machineId}/${active.id}`,
  })
  const target = options.find((item) => item.value === value)?.target
  if (!target) return
  const message = await context.client.rpc(TallyRpc).activate(target, { location: locationOf(context) })
  context.ui.toast.show({ message: String(message), variant: "success" })
}

export default Plugin.define({
  id: "tally",
  setup(context) {
    const [state, setState] = createSignal<State | null>(null)
    const refresh = () =>
      readState(context)
        .catch(() => null)
        .then(setState)
    void refresh()
    const timer = setInterval(refresh, REFRESH_MS)
    const location = locationOf(context)
    // The host's list is not reactive to its own sync.
    const [synced, setSynced] = createSignal(0)
    const syncAccounts = async () => {
      context.data.location.integration.invalidate(location)
      await context.data.location.integration.sync(location)
      setSynced((count) => count + 1)
    }
    void syncAccounts()
    const stop = context.data.listen(({ details }) => {
      if (details.type !== "credential.updated" && details.type !== "credential.switched") return
      void syncAccounts()
      void refresh()
    })

    // When a person last picked an account. Infinity while they are picking, because the change can arrive first.
    let picked = 0
    const run = (pick: (context: Plugin.Context) => Promise<void>) => () => {
      picked = Infinity
      return pick(context)
        .finally(() => void (picked = Date.now()))
        .then(refresh)
        .then(() => {})
        .catch((error) =>
          context.ui.toast.show({ title: "Account not switched", message: reason(error), variant: "error" }),
        )
    }

    const pinsOf = (sessionID: string | undefined) =>
      readPins(sessionID ? context.data.session.get(context.data.session.root(sessionID))?.metadata : undefined)

    const usedBy = (sessionID: string | undefined) => {
      synced()
      return accountsUsed(context.data.location.integration.list(location) ?? [], pinsOf(sessionID))
    }

    context.ui.slot({
      append: "app",
      render() {
        // Tells a person about a switch they didn't pick in the thread they are looking at.
        createEffect<{ sessionID?: string; used: Used[] }>(
          (before) => {
            const route = context.ui.router.current()
            const sessionID = route.type === "session" ? route.sessionID : undefined
            // Until the thread is loaded, its pin is unknown.
            if (!sessionID || !context.data.session.get(context.data.session.root(sessionID))) return { used: [] }
            const used = usedBy(sessionID)
            if (sessionID === before.sessionID && Date.now() - picked > PICKED_MS)
              for (const message of switches(before.used, used)) context.ui.toast.show({ message, variant: "info" })
            return { sessionID, used }
          },
          { used: [] },
        )
        context.keymap.layer(() => ({
          mode: "global",
          commands: [
            {
              id: "tally.thread-account",
              title: "Switch account for this thread",
              group: "Session",
              palette: true,
              slash: { name: "account" },
              run: run(pickThreadAccount),
            },
            {
              id: "tally.machine-account",
              title: "Switch a machine's default account",
              group: "Tally",
              palette: true,
              slash: { name: "machine-account" },
              run: run(pickMachineAccount),
            },
          ],
        }))
        return null
      },
    })

    context.ui.slot({
      prepend: "sidebar.content",
      render(input) {
        const lines = createMemo(() => accountLines(usedBy(input.sessionID)))
        const notices = createMemo(() => {
          const current = state()
          return current ? signInNotices(current) : []
        })
        return (
          <Show when={lines().length || notices().length}>
            <box flexDirection="column">
              <text fg={context.theme.text.base}>
                <b>Accounts</b>
              </text>
              <For each={lines()}>{(line) => <text fg={context.theme.text.muted}>{line}</text>}</For>
              <For each={notices()}>{(notice) => <text fg={context.theme.text.feedback.warning.base}>{notice}</text>}</For>
            </box>
          </Show>
        )
      },
    })

    context.ui.slot({
      append: "prompt.footer.status",
      render(input) {
        const line = createMemo(() => {
          const current = state()
          const integration = currentIntegration(context)
          if (!current || !integration) return undefined
          return usageLine(current, integration, pinsOf(input.sessionID)[integration], Date.now())
        })
        return (
          <Show when={line()}>
            <text fg={context.theme.text.muted} wrapMode="none" truncate flexShrink={1}>
              {line()}
            </text>
          </Show>
        )
      },
    })

    return () => {
      clearInterval(timer)
      stop()
    }
  },
})
