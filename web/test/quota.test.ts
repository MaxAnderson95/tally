import { test, expect } from "vitest";
import { issue, old, quota, reading, rank, localTime, urgency, filledStrokes } from "../src/quota";
import type { State, Window, Subscription, Login } from "../src/api";
const at = (min: number) => new Date(min * 60000).toISOString();
const w = (remainingPercent: number | null, out?: number) =>
  ({
    remainingPercent,
    runsOutAt: out ? at(out) : null,
    resetsAt: at(130),
    overview: true,
  }) as Window;
const sub = (id: string, ...windows: Window[]) =>
  ({ id, kind: "subscription", reading: { stale: false }, usage: { windows } }) as Subscription;
test("earliest shortfall leads and the lowest stays visible", () => {
  const s = sub("x", w(12), w(35, 10), w(72, 5));
  const q = quota(s, 0);
  expect(quota(sub("same", w(3, 5), w(40)), 0).second).toBeUndefined();
  expect([q.limiting.percent, q.second?.percent, q.urgent]).toEqual(["72%", "12%", true]);
  expect(quota(sub("x", w(82), w(54)), 0).limiting.percent).toBe("54%");
});
test("urgent offers describe the limiting window and meters use whole strokes", () => {
  expect([w(3, 5), w(3), w(0), w(0.1)].map((x) => urgency(reading(x, 0)))).toEqual([
    "out in 5m",
    "3% left",
    "empty",
    "<1% left",
  ]);
  expect([null, 0, 0.1, 3, 88, 100].map((x) => filledStrokes(x, 40))).toEqual([0, 0, 1, 1, 35, 40]);
});
test("an exhausted limit leads over any forecast, and the last one back leads the others", () => {
  const q = quota(sub("x", w(0), w(68, 60)), 0);
  expect([q.limiting.percent, q.limiting.time, q.second]).toEqual([
    "0%",
    "back in 2h 10m",
    undefined,
  ]);
  const later = { ...w(0), resetsAt: at(4200) };
  expect(quota(sub("x", w(0), later), 0).limiting.time).toBe("back in 2d 22h");
});
test("passed limits cannot look fresh and dates use local calendar years", () => {
  const expired = reading(w(90), 130 * 60000);
  expect([expired.left, expired.level, expired.percent]).toEqual([null, "old", "?"]);
  const now = new Date(2026, 11, 25, 10);
  expect(localTime(now.toISOString(), +now, true)).toMatch(/^today at /);
  expect(localTime(now.toISOString(), +now)).toBe(
    now.toLocaleTimeString(undefined, { timeStyle: "short" }),
  );
  expect(localTime(new Date(2026, 11, 26).toISOString(), +now)).not.toContain("2026");
  expect(localTime(new Date(2027, 0, 1).toISOString(), +now)).toContain("2027");
});
test("nothing counts as current without a connection, except keys, which have no reading", () => {
  const state = { subscriptions: [sub("a", w(3, 5)), { ...sub("k"), kind: "api_key" }] } as State;
  expect(old(state).subscriptions.map((s) => issue(s))).toEqual(["Stale reading", undefined]);
  const stale = old(state).subscriptions[0];
  expect(issue(stale, undefined, true)).toBeUndefined();
  expect(issue(stale, { needsSignIn: true } as Login, true)).toBe("Sign in to OpenCode");
  stale.reading.error = { code: "failed", message: "Read failed" };
  expect(issue(stale, undefined, true)).toBe("Reading failed");
  expect(state.subscriptions.map((s) => issue(s))).toEqual([undefined, undefined]);
});
test("each window keeps its reset alongside the limiting condition", () => {
  const model = { ...w(35, 10), overview: false };
  const q = quota(sub("x", w(0), model, { ...model, runsOutAt: null }), 0);
  expect(q.windows.map((x) => x.resetTime)).toEqual(Array(3).fill("Resets in 2h 10m"));
  expect(q.windows[1].time).toBe("out in 10m");
  expect(reading({ ...model, resetsAt: null }, 0).resetTime).toBe("Reset unknown");
  expect(
    [w(3, 5), w(0), w(23), { ...w(61), resetsAt: at(4200) }].map((x) => reading(x, 0).time),
  ).toEqual(["out in 5m", "back in 2h 10m", "resets in 2h 10m", "resets in 2d 22h"]);
  expect(reading(w(36, 10), 0).level).toBe("risk");
  expect(reading(w(10), 0).level).toBe("low");
  expect(reading(w(0), 130 * 60000).time).toBe("Reset passed");
  expect(quota(sub("a", w(11, 301)), 0).urgent).toBe(false);
  expect(quota(sub("a", w(11, 300)), 0).urgent).toBe(true);
});
test("rank by weakest window within forecast class, uncertain and exhausted after usable, keys last", () => {
  const subs = [
    sub("low", w(99), w(14)),
    sub("high", w(37)),
    sub("risk", w(91, 8)),
    sub("empty", w(0)),
    sub("unknown", w(null)),
    { ...sub("key"), kind: "api_key" as const },
  ];
  const logins = subs.map((s) => ({ subscriptionId: s.id, label: s.id }) as Login);
  expect(rank(logins, subs, 0).map((x) => x.s.id)).toEqual([
    "high",
    "low",
    "risk",
    "empty",
    "unknown",
    "key",
  ]);
  logins[1].needsSignIn = true;
  expect(rank(logins, subs, 0)[0].s.id).toBe("low");
});
