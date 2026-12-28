import { expect, test } from "vitest";
import type { ThreadPin } from "../src/api";
import { groupPins } from "../src/threadPins";

const now = Date.parse("2026-12-27T19:00:00Z");
const hour = 60 * 60 * 1000;
function pin(sessionId: string, age: number, loginId = "personal"): ThreadPin {
  return {
    sessionId,
    t3ThreadId: null,
    title: sessionId,
    integration: "anthropic",
    loginId,
    backupLoginIds: ["backup"],
    activeAt: new Date(now - age).toISOString(),
    archived: false,
  };
}

test("only recent, unarchived threads count for their current login", () => {
  const work = pin("work", hour, "work");
  const recent = pin("recent", 5 * hour - 1);
  const boundary = pin("boundary", 5 * hour);
  const old = pin("old", 24 * hour);
  const groups = groupPins([
    { ...pin("archived", 0), archived: true },
    pin("following default", 0, ""),
    work,
    recent,
    boundary,
    old,
    { ...pin("archived too", 48 * hour), archived: true },
  ], now);
  expect([...groups.keys()]).toEqual(["work", "personal"]);
  expect(groups.get("work")).toEqual({ active: [work], inactive: [] });
  expect(groups.get("personal")).toEqual({ active: [recent], inactive: [boundary, old] });
});

test("a thread ages out and counts again on its next message without changing the pin", () => {
  const thread = pin("resume", 4 * hour);
  expect(groupPins([thread], now).get("personal")?.active).toEqual([thread]);
  expect(groupPins([thread], now + hour).get("personal")).toEqual({
    active: [],
    inactive: [thread],
  });
  const resumed = { ...thread, activeAt: new Date(now + hour).toISOString() };
  expect(groupPins([resumed], now + hour).get("personal")).toEqual({
    active: [resumed],
    inactive: [],
  });
  expect(resumed.backupLoginIds).toEqual(["backup"]);
});
