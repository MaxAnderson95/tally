import type { ThreadPin } from "./api";

export const activeHours = 5;

type LoginPins = { active: ThreadPin[]; inactive: ThreadPin[] };

export function groupPins(pins: ThreadPin[], now: number) {
  const cutoff = now - activeHours * 60 * 60 * 1000;
  const logins = new Map<string, LoginPins>();
  let recent = true;
  for (const pin of pins) {
    if (pin.archived || !pin.loginId) continue;
    // listThreadPins is newest first, so the rest need no timestamp parsing.
    if (recent && Date.parse(pin.activeAt) <= cutoff) recent = false;
    let group = logins.get(pin.loginId);
    if (!group) {
      group = { active: [], inactive: [] };
      logins.set(pin.loginId, group);
    }
    (recent ? group.active : group.inactive).push(pin);
  }
  return logins;
}
