import type { Plugin } from "@opencode/plugin"
import { appendFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"
import { createLoop } from "./loop.ts"
import { Refresher } from "./refresher.ts"
import { createTally } from "./tally.ts"

type Context = Pick<Parameters<Plugin.Plugin["setup"]>[0], "integration">

// OpenCode refreshes a login when under five minutes remain, so a look every two minutes keeps every token valid.
const TICK_MS = 2 * 60_000
// Every OpenCode server process runs this loop against the same database. Jitter spreads their looks apart, so one
// process almost always refreshes a due login before the others see it.
const JITTER_MS = 60_000

const LOG = join(process.env.XDG_DATA_HOME ?? join(homedir(), ".local/share"), "opencode/token-refresh.log")

const log = (line: string) => {
  try {
    appendFileSync(LOG, `${new Date().toISOString()} pid=${process.pid} ${line}\n`)
  } catch {}
}

const tally = createTally()
const refresher = new Refresher({ now: Date.now, log, refused: (id) => void tally.renewalRefused(id) })

const loop = createLoop<Context>({
  tick: (ctx) =>
    refresher.tick({
      list: async () => (await ctx.integration.list()).data,
      resolve: (connection) => ctx.integration.connection.resolve(connection),
    }),
  tickMs: TICK_MS,
  jitterMs: JITTER_MS,
  random: Math.random,
  timer: { set: setTimeout, clear: (handle) => clearTimeout(handle as ReturnType<typeof setTimeout>) },
  log,
})

/** Keeps every saved login's token fresh, the unused ones included. Returns the function that stops it. */
export const keepFresh = (ctx: Context): (() => void) => loop.attach(ctx)
