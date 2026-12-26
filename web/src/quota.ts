import type { State, Subscription, Window, Login } from "./api";

export function span(ms: number) {
  const min = Math.ceil(ms / 60000);
  if (min <= 0) return "now";
  if (min < 60) return `${min}m`;
  const h = Math.floor(min / 60);
  return h < 24
    ? `${h}h${min % 60 ? ` ${min % 60}m` : ""}`
    : `${Math.floor(h / 24)}d${h % 24 ? ` ${h % 24}h` : ""}`;
}
export function reading(w: Window, now: number) {
  const reset = w.resetsAt ? Date.parse(w.resetsAt) : Infinity;
  const passed = w.resetPassed || reset <= now;
  const left = passed ? null : w.remainingPercent;
  const forecast = !passed && left !== 0 && w.runsOutAt ? Date.parse(w.runsOutAt) : Infinity;
  const level =
    left !== null && left <= 10
      ? "low"
      : isFinite(forecast)
        ? "risk"
        : left === null
          ? "old"
          : "ok";
  const untilReset = !passed && isFinite(reset) ? `in ${span(reset - now)}` : null;
  const resetTime = untilReset ? `Resets ${untilReset}` : passed ? "Reset passed" : "Reset unknown";
  const time = isFinite(forecast)
    ? forecast <= now
      ? "may be out"
      : `out in ${span(forecast - now)}`
    : untilReset
      ? `${left === 0 ? "back" : "resets"} ${untilReset}`
      : resetTime;
  const percent = left === null ? "?" : left > 0 && left < 1 ? "<1%" : `${Math.floor(left)}%`;
  return { w, left, forecast, level, time, resetTime, percent };
}
export function quota(s: Subscription, now: number) {
  const windows = (s.usage?.windows ?? []).map((w) => reading(w, now));
  const overview = windows.filter((x) => x.w.overview || isFinite(x.forecast));
  const lowest = overview.filter((x) => x.left !== null).sort((a, b) => a.left! - b.left!)[0];
  const first = overview
    .filter((x) => isFinite(x.forecast))
    .sort((a, b) => a.forecast - b.forecast)[0];
  const resets = (x: ReturnType<typeof reading>) =>
    x.w.resetsAt ? Date.parse(x.w.resetsAt) : Infinity;
  const exhausted = overview
    .filter((x) => x.left === 0)
    .sort((a, b) => (resets(a) < resets(b) ? 1 : -1))[0];
  const limiting = exhausted ?? first ?? lowest ?? overview[0];
  const second = exhausted || lowest === limiting ? undefined : lowest;
  const floor = lowest?.left ?? -1;
  const urgent = (floor >= 0 && floor <= 10) || (!!first && first.forecast - now <= 18000000);
  const reliable =
    !s.reading.stale &&
    !s.reading.error &&
    overview.length > 0 &&
    overview.every((x) => x.left !== null);
  return {
    windows,
    limiting,
    second,
    floor,
    urgent,
    reliable,
    forecast: !!first,
  };
}
export function urgency(x: ReturnType<typeof reading>) {
  return x.left === 0 ? "empty" : Number.isFinite(x.forecast) ? x.time : `${x.percent} left`;
}

export function filledStrokes(left: number | null, count: number) {
  return left && left > 0 ? Math.max(1, Math.round((left * count) / 100)) : 0;
}
/** The state without a connection: nothing in it counts as current. */
export function old(state: State): State {
  return {
    ...state,
    subscriptions: state.subscriptions.map((s) =>
      s.kind === "api_key" ? s : { ...s, reading: { ...s.reading, stale: true } },
    ),
  };
}
/** Why a reading cannot be trusted, in the words of a row. */
export function issue(s: Subscription, l?: Login, lost = false) {
  return l?.needsSignIn
    ? "Sign in to OpenCode"
    : s.reading.error
      ? "Reading failed"
      : s.reading.stale && !lost
        ? "Stale reading"
        : undefined;
}
export function localTime(value: string, now: number, includeToday = false) {
  const date = new Date(value);
  const today = new Date(now);
  const time = date.toLocaleTimeString(undefined, { timeStyle: "short" });
  if (date.toDateString() === today.toDateString()) return includeToday ? `today at ${time}` : time;
  return `${date.toLocaleDateString(undefined, { month: "short", day: "numeric", year: date.getFullYear() === today.getFullYear() ? undefined : "numeric" })} at ${time}`;
}
export function rank(logins: Login[], subs: Subscription[], now: number) {
  return logins
    .flatMap((l) => {
      const s = subs.find((s) => s.id === l.subscriptionId);
      if (!s) return [];
      const q = quota(s, now);
      const tier =
        s.kind === "api_key"
          ? 4
          : l.needsSignIn || !q.reliable
            ? 3
            : q.floor === 0
              ? 2
              : q.forecast
                ? 1
                : 0;
      return [{ l, s, q, tier }];
    })
    .sort((a, b) => a.tier - b.tier || b.q.floor - a.q.floor || a.l.label.localeCompare(b.l.label));
}
