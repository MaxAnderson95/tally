import { expect, test } from "vitest";
import type { Login, Subscription } from "../src/api";
import { accountSource, connection, subtitle } from "../src/connections";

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
