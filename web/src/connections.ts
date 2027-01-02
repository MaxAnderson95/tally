import type { Integration, Login, Machine, Subscription } from "./api";
import { localTime } from "./quota";

export const provider: Record<Integration, string> = {
  anthropic: "Claude",
  openai: "ChatGPT",
  "opencode-go": "OpenCode Go",
  opencode: "OpenCode",
  xai: "Grok",
};
export const integrations = Object.keys(provider) as Integration[];
export const quotaOnly = (p: Subscription["provider"]) => p === "antigravity";

export function failoverFor(m: Pick<Machine, "failover">, p: Integration, now: number) {
  const saved = m.failover.find((f) => f.integration === p);
  const sleep =
    saved?.enabled && saved.sleepingUntil
      ? `Failover sleeping until ${localTime(saved.sleepingUntil, now)}`
      : undefined;
  return { saved, sleep };
}

// Console subscriptions and Go keys report the same provider. Switching and
// failover operate on the login integration, even when the quota is shared.
export function connection(p: Integration, kind?: Subscription["kind"]) {
  if (p === "opencode" && kind === "subscription") return "OpenCode Console";
  return provider[p] + (kind === "api_key" ? " API" : "");
}
export function accountSource(s: Subscription, logins: Login[]) {
  if (quotaOnly(s.provider)) return "Antigravity";
  const names = new Set(logins.map((l) => connection(l.integration, s.kind)));
  return [...names].join(" / ") || connection(s.provider, s.kind);
}

export function subtitle(source: string, plan: string | null) {
  if (!plan || source.endsWith(plan)) return source;
  if (plan.includes(source)) return plan;
  return `${source} ${plan}`;
}
