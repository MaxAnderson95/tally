import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { expect, test, vi } from "vitest";
import { Accounts } from "../src/Accounts";
import { api, type Failover, type Login, type Subscription } from "../src/api";
import { accountSource, connection, failoverFor, integrations, subtitle } from "../src/connections";
import { Settings } from "../src/Settings";
import { Session } from "../src/ui";

const login = (id: string, integration: Login["integration"] = "opencode"): Login => ({
  id,
  integration,
  label: "Primary",
  active: id === "console",
  needsSignIn: false,
  notice: null,
  subscriptionId: id,
});
test("plan subtitles keep provider names once", () => {
  for (const name of ["Team Premium", "Team Standard", "Max"])
    expect(subtitle("Claude", name)).toBe(`Claude ${name}`);
  for (const name of ["Plus", "Pro 20x", "Business Premium"])
    expect(subtitle("ChatGPT", name)).toBe(`ChatGPT ${name}`);
  expect(subtitle("OpenCode Go", "Go")).toBe("OpenCode Go");
  expect(subtitle("Grok", "SuperGrok")).toBe("SuperGrok");
});
const account = (id: string, left: number): Subscription =>
  ({
    id,
    provider: "opencode-go",
    kind: "subscription",
    reading: { error: null },
    usage: { windows: [{ scope: "account", remainingPercent: left, resetPassed: false }] },
  }) as Subscription;

test("same name and Go quotas still distinguish the two integrations", () => {
  const go = login("key", "opencode-go");
  const consoleLogin = login("console");
  expect(accountSource(account("key", 55), [go])).toBe("OpenCode Go");
  expect(accountSource(account("console", 55), [consoleLogin])).toBe("OpenCode Console");
  expect(accountSource(account("both", 55), [go, consoleLogin])).toBe(
    "OpenCode Go / OpenCode Console",
  );
  expect(connection("opencode", "api_key")).toBe("OpenCode API");
});

test("Antigravity shows each account's model limits without offering login actions", () => {
  const a: Subscription = {
    ...account("a", 55),
    provider: "antigravity",
    name: "Personal",
    plan: "Pro",
    merged: [],
  };
  const window = { ...a.usage!.windows[0], scope: "model" as const, overview: true };
  a.usage!.windows = [
    { ...window, id: "gemini", label: "Gemini 5-hour" },
    { ...window, id: "claude", label: "Claude/GPT weekly", remainingPercent: 20 },
  ];
  const b = {
    ...a,
    id: "b",
    name: "Work",
    plan: null,
    usage: null,
    reading: { ...a.reading, stale: true },
  };
  const state = {
    machines: [],
    subscriptions: [a, b],
    pins: ["a"],
    schemaVersion: 2,
    generatedAt: "",
    machineId: "local",
  };
  const html = renderToStaticMarkup(
    createElement(
      Session,
      {
        value: {
          state,
          client: { id: "test", name: "Web", access: "full", createdAt: null, machineId: null },
          locked: false,
          busy: false,
          lost: false,
          now: 0,
          revision: 0,
          run: vi.fn(),
          signOut: vi.fn(),
        },
      },
      createElement(Accounts),
      createElement(Settings, { s: a, close: vi.fn() }),
    ),
  );
  expect(integrations).not.toContain("antigravity");
  expect(html).toMatch(/Personal.*Antigravity Pro.*Gemini 5-hour.*55%.*Claude\/GPT weekly.*20%/);
  expect(html).toMatch(/Work.*Antigravity<.*Stale reading/);
  expect(html).toContain("Pin to Mac menu bar");
  expect(html).not.toMatch(/Not in use|Use on|Warm-ups|Same account|banked reset|OpenCode/i);
});

test("only the sleeping integration on this machine shows the local wake time", () => {
  const until = new Date(2027, 0, 1, 11, 30);
  const now = +until - 7200000;
  const rule: Failover = {
    integration: "opencode",
    enabled: true,
    thresholdPercent: 2,
    loginIds: ["console"],
    nextLoginId: null,
    last: null,
    problem: null,
  };
  const machine = {
    failover: [
      { ...rule, integration: "opencode-go", sleepingUntil: null },
      { ...rule, sleepingUntil: until.toISOString() },
    ],
  };
  expect(failoverFor(machine, "opencode", now).sleep).toBe(
    `Failover sleeping until ${until.toLocaleTimeString(undefined, { timeStyle: "short" })}`,
  );
  expect(failoverFor(machine, "opencode-go", now).sleep).toBeUndefined();
  expect(failoverFor({ failover: [rule] }, "opencode", now).sleep).toBeUndefined();
});

test("wake posts only the machine and integration in the path and returns the new state", async () => {
  const state = { machines: [] };
  const fetch = vi.spyOn(globalThis, "fetch").mockResolvedValue(Response.json(state));
  try {
    expect(await api.wakeFailover("laptop/one", "opencode-go")).toEqual(state);
    expect(fetch).toHaveBeenCalledWith(
      "/api/v2/machines/laptop%2Fone/failover/opencode-go/wake",
      expect.objectContaining({ method: "POST", body: undefined }),
    );
  } finally {
    fetch.mockRestore();
  }
});
