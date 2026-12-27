import type { ConnectionInfo } from "@opencode/client"
import type { Rpc } from "@opencode/plugin/rpc"

/** Session metadata key holding a thread's pins: `{ [integrationID]: credentialID }`, on the root session. */
export const METADATA_KEY = "sessionAccount"

/** Where a thread goes when its pinned account is used up, best first: `{ [integrationID]: credentialID[] }`. */
export const BACKUPS_KEY = "tallyBackupAccounts"

/** The used-up accounts a thread left and returns to after a reset, best first, in the same shape. */
export const PREFERRED_KEY = "tallyPreferredAccounts"

export type CredentialConnection = Extract<ConnectionInfo, { type: "credential" }>

export interface SetInput {
  sessionID: string
  integrationID: string
  /** `null` removes the thread's own pin. */
  credentialID: string | null
}

export interface ConnectionInput {
  sessionID: string
  integrationID: string
}

const text = { type: "string" } as const

/** Other plugins, such as opencode-claude-auth and overage-guard, call this by its ID, so it stays fixed. */
export const SessionAccountRpc = {
  id: "session-account",
  methods: {
    /** Pins or unpins a thread. Returns the sentence to show the user. */
    set: {
      input: {
        type: "object",
        properties: {
          sessionID: text,
          integrationID: text,
          credentialID: { anyOf: [text, { type: "null" }] },
        },
        required: ["sessionID", "integrationID", "credentialID"],
        additionalProperties: false,
      },
      output: text,
      errors: { refused: { type: "object" } },
    },
    /**
     * The connection a session's requests use when its thread is pinned, or null when it follows the default.
     * For plugins that would otherwise read the active connection.
     */
    connection: {
      input: {
        type: "object",
        properties: { sessionID: text, integrationID: text },
        required: ["sessionID", "integrationID"],
        additionalProperties: false,
      },
      output: { anyOf: [{ type: "object" }, { type: "null" }] },
    },
  },
  events: {},
} as const satisfies Rpc.PortableDefinition

export interface ActivateInput {
  machineID: string
  loginID: string
}

/** What the TUI half needs from the Tally server, which only the OpenCode server's machine may be able to reach. */
export const TallyRpc = {
  id: "tally",
  methods: {
    /** Tally's State, or null when Tally can't be reached. */
    state: {
      input: { type: "object", additionalProperties: false },
      output: { anyOf: [{ type: "object" }, { type: "null" }] },
    },
    /** Changes a machine's default account. Returns the sentence to show the user. */
    activate: {
      input: {
        type: "object",
        properties: { machineID: text, loginID: text },
        required: ["machineID", "loginID"],
        additionalProperties: false,
      },
      output: text,
      errors: { refused: { type: "object" } },
    },
  },
  events: {},
} as const satisfies Rpc.PortableDefinition

// Integrations with a plugin that sends each request in the format its thread's account needs. opencode-claude-auth does
// this for Anthropic, where a subscription and an API key differ in more than the token.
const MIXED_LOGINS = new Set(["anthropic"])

/** Whether a thread can use `account` while OpenCode builds its requests for `active`, the default connection. */
export function canReplace(
  integrationID: string,
  account: CredentialConnection,
  active: ConnectionInfo | undefined,
): boolean {
  if (account.method === (active?.type === "credential" ? active.method : "key")) return true
  return MIXED_LOGINS.has(integrationID) && account.method !== "external"
}

const entries = (metadata: Readonly<Record<string, unknown>> | undefined, key: string): [string, unknown][] =>
  Object.entries(metadata?.[key] ?? {})

export function readPins(metadata: Readonly<Record<string, unknown>> | undefined): Record<string, string> {
  return Object.fromEntries(
    entries(metadata, METADATA_KEY).filter((entry): entry is [string, string] => typeof entry[1] === "string"),
  )
}

export function readLists(
  metadata: Readonly<Record<string, unknown>> | undefined,
  key: typeof BACKUPS_KEY | typeof PREFERRED_KEY,
): Record<string, string[]> {
  return Object.fromEntries(
    entries(metadata, key).filter((entry): entry is [string, string[]] => Array.isArray(entry[1])),
  )
}
