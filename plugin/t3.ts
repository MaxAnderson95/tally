import { readdir } from "node:fs/promises"
import { homedir } from "node:os"
import { join } from "node:path"
import { DatabaseSync } from "node:sqlite"

/** Where T3 Code keeps its databases: one in this directory, or one in each directory inside it. */
export const T3_HOME = join(homedir(), ".t3")

// T3 Code names a fork's source as its parent too, so only "subagent" is a delegation. A thread that lost its session
// has several, and the newest is the one it uses. The depth limit ends a loop in damaged data.
const PARENTS = `
WITH RECURSIVE line(thread_id, depth) AS (
  SELECT thread_id, 0 FROM orchestration_v2_projection_provider_threads
  WHERE provider = 'opencode' AND json_extract(payload_json, '$.nativeThreadRef.nativeId') = ?
  UNION
  SELECT json_extract(payload_json, '$.lineage.parentThreadId'), depth + 1
  FROM orchestration_v2_projection_threads JOIN line USING (thread_id)
  WHERE json_extract(payload_json, '$.lineage.relationshipToParent') = 'subagent' AND depth < 50)
SELECT json_extract(payload_json, '$.nativeThreadRef.nativeId') AS session, max(json_extract(payload_json, '$.updatedAt'))
FROM line JOIN orchestration_v2_projection_provider_threads USING (thread_id)
WHERE depth > 0 AND provider = 'opencode' AND session IS NOT NULL
GROUP BY depth ORDER BY depth`

/**
 * The OpenCode sessions of the T3 Code threads that delegated to a session, nearest first. OpenCode itself sees a
 * delegate as an unrelated root session. T3 Code records the link before it sends a delegate's first prompt. Its tables
 * are its own, so without T3 Code, or with a layout this doesn't know, a session has no parents.
 */
export async function delegators(sessionID: string, home: string): Promise<string[]> {
  const nested = await readdir(home).catch(() => [])
  for (const directory of [home, ...nested.map((name) => join(home, name))]) {
    try {
      const db = new DatabaseSync(join(directory, "userdata", "statev2.sqlite"), { readOnly: true })
      try {
        const sessions = db.prepare(PARENTS).all(sessionID).map(({ session }) => String(session))
        if (sessions.length) return sessions
      } finally {
        db.close()
      }
    } catch {
      continue
    }
  }
  return []
}
