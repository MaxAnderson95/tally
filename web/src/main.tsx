import { useState, useEffect, useRef, useLayoutEffect } from "react";
import { createRoot } from "react-dom/client";
import { createPortal } from "react-dom";
import { api, ApiError, type Client, type State } from "./api";
import { followState, type Connection } from "./stream";
import icon from "./icons/favicon.svg";
import { Icon, Modal, Session, usable, type Undo } from "./ui";
import { PullToReload } from "./PullToReload";
import "./style.css";
import { old } from "./quota";
import { Accounts } from "./Accounts";
import { Machines } from "./Machines";
import { Activity } from "./ActivityView";

const code = new URLSearchParams(location.hash.slice(1)).get("code");
if (code !== null) history.replaceState(null, "", location.pathname + location.search);
const pages = { Accounts, Activity, Machines };
const themes = ["system", "dark", "light"] as const;
function Theme() {
  const [index, set] = useState(() =>
    Math.max(
      0,
      themes.findIndex((x) => x === document.documentElement.dataset.theme),
    ),
  );
  const next = (index + 1) % 3;
  const label = `Appearance: ${themes[index]}. Switch to ${themes[next]}`;
  return (
    <button
      className="icon"
      aria-label={label}
      title={label}
      onClick={() => {
        document.documentElement.dataset.theme = themes[next];
        set(next);
        try {
          localStorage.setItem("tally.theme", themes[next]);
        } catch {}
      }}
    >
      <Icon name={themes[index] === "system" ? "desktop" : themes[index]} />
    </button>
  );
}
function App() {
  const [client, setClient] = useState<Client | null>();
  const [state, set] = useState<State>();
  const [connection, connect] = useState<Connection>("connecting");
  const [page, change] = useState<keyof typeof pages>("Accounts");
  const [host, setHost] = useState<Element>(document.body);
  useLayoutEffect(() => {
    const locate = () =>
      setHost(Array.from(document.querySelectorAll("dialog[open]")).at(-1) ?? document.body);
    const observer = new MutationObserver(locate);
    observer.observe(document.body, { subtree: true, childList: true, attributeFilter: ["open"] });
    return () => observer.disconnect();
  }, []);
  useLayoutEffect(() => {
    document.title = `${page} | Tally`;
    const title = document.querySelector("h1");
    if (title) {
      title.tabIndex = -1;
      title.focus({ preventScroll: true });
    }
  }, [page]);
  const [busy, pending] = useState(false);
  const [asking, ask] = useState(false);
  const [refreshing, refresh] = useState(false);
  const [revision, bump] = useState(0);
  const [notice, notify] = useState<{ message: string; undo?: Undo; error?: boolean }>();
  const [now, tick] = useState(Date.now);
  const [error, fail] = useState("");
  const guard = useRef(false);
  const [input, edit] = useState("");
  async function login(value?: string) {
    if (guard.current) return;
    guard.current = true;
    pending(true);
    fail("");
    try {
      if (value !== undefined) await api.pair(value.trim(), "Tally web");
      setClient(await api.session());
    } catch (e) {
      if (value !== undefined || !(e instanceof ApiError && e.status === 401))
        fail((e as Error).message);
      setClient(null);
    } finally {
      pending(false);
      guard.current = false;
    }
  }
  useEffect(() => {
    void login(code ?? undefined);
  }, []);
  useEffect(() => {
    if (!client) return;
    const stream = followState({
      onState: (s) => {
        set(s);
        tick(Date.now());
      },
      onConnection: (c) => {
        connect(c);
        if (c === "signed-out") location.reload();
      },
    });
    const timer = setInterval(() => tick(Date.now()), 15000);
    // A phone suspends the app and can drop its stream without saying so.
    const visible = () => {
      if (!document.hidden) stream.reopen();
    };
    document.addEventListener("visibilitychange", visible);
    return () => {
      document.removeEventListener("visibilitychange", visible);
      clearInterval(timer);
      stream.stop();
    };
  }, [client]);
  useEffect(() => {
    if (!notice || notice.error) return;
    let remaining = notice.undo ? 10000 : 4000;
    let last = performance.now();
    const t = setInterval(() => {
      const now = performance.now();
      if (
        !document.hidden &&
        !document.querySelector(".toast:focus-within") &&
        !(matchMedia("(hover:hover)").matches && document.querySelector(".toast:hover"))
      )
        remaining -= Math.min(200, now - last);
      if (remaining <= 0) notify(undefined);
      last = now;
    }, 100);
    return () => clearInterval(t);
  }, [notice]);
  const lost = connection === "lost";
  const readonly = client?.access === "read";
  const locked = connection !== "live" || readonly || busy;
  async function run(work: () => Promise<State | void>, message?: string, undo?: Undo) {
    if (guard.current || connection !== "live") return false;
    guard.current = true;
    pending(true);
    notify(undefined);
    try {
      const result = await work();
      if (result)
        set((current) =>
          !current || Date.parse(result.generatedAt) >= Date.parse(current.generatedAt)
            ? result
            : current,
        );
      if (message) notify({ message, undo });
      return true;
    } catch (e) {
      if (e instanceof ApiError && e.status === 401) location.reload();
      else notify({ message: (e as Error).message, error: true });
      return false;
    } finally {
      guard.current = false;
      pending(false);
    }
  }
  const logo = (
    <div className="brand">
      <img src={icon} alt="" width="32" height="32" />
      Tally
    </div>
  );
  if (client === null)
    return (
      <main className="signin">
        <div className="panel pad stack">
          {logo}
          <form
            className="stack"
            onSubmit={(e) => {
              e.preventDefault();
              void login(input);
            }}
          >
            <h1>Sign in</h1>
            <p>
              Run <code>tally pair</code> on the computer running Tally. Enter the 8-character code
              here.
            </p>
            <label>
              Pairing code
              <input
                name="code"
                autoComplete="one-time-code"
                autoCapitalize="characters"
                spellCheck={false}
                value={input}
                onChange={(e) => {
                  edit(e.target.value);
                  fail("");
                }}
                placeholder="ABCD-2345"
                required
              />
            </label>
            {error && (
              <p role="alert" className="warning">
                {error}
              </p>
            )}
            <button className="primary" disabled={busy}>
              {busy ? "Signing in…" : "Sign in"}
            </button>
            {error && (
              <button type="button" onClick={() => void login()}>
                Check session
              </button>
            )}
          </form>
        </div>
      </main>
    );
  if (!client || !state)
    return (
      <div className="loading" role="status">
        {lost ? "Connection lost. Reconnecting…" : "Connecting…"}
      </div>
    );
  const View = pages[page];
  const undo = notice?.undo;
  const m = state.machines.find((x) => x.id === undo?.machine);
  const previous = m?.logins.find((l) => l.id === undo?.previous);
  const canUndo =
    m &&
    previous &&
    usable(m, previous) &&
    m.logins.some(
      (l) => l.id === undo?.current && l.active && l.integration === previous.integration,
    ) &&
    state.subscriptions.some((s) => s.id === previous.subscriptionId && s.kind === "subscription");
  const signOut = () =>
    void run(async () => {
      await api.signOut();
      location.reload();
    });
  return (
    <Session
      value={{
        state: lost ? old(state) : state,
        client,
        locked,
        busy,
        lost,
        run,
        now,
        signOut,
        revision,
      }}
    >
      <a className="skip" href="#main">
        Skip to content
      </a>
      <header>
        <div className="wrap line">
          {logo}
          <nav>
            {(Object.keys(pages) as (keyof typeof pages)[]).map((k) => (
              <button
                key={k}
                aria-current={page === k ? "page" : undefined}
                onClick={() => {
                  change(k);
                  scrollTo(0, 0);
                }}
              >
                <Icon name={k} />
                {k}
              </button>
            ))}
          </nav>
          <div className="tools">
            {readonly && <small>Read-only</small>}
            <button
              className="icon"
              title="Refresh usage"
              aria-label="Refresh usage"
              aria-busy={refreshing}
              disabled={locked && !readonly}
              onClick={() => ask(true)}
            >
              <Icon name="refresh" />
            </button>
            <Theme />
          </div>
        </div>
      </header>
      <main id="main" className="wrap" key={page}>
        {lost && (
          <p role="alert" className="warning">
            Connection lost. Showing old readings while Tally reconnects.
          </p>
        )}
        <View />
      </main>
      {asking && readonly && (
        <Modal title="This device is read-only" close={() => ask(false)}>
          <p>
            It can’t ask providers for fresh usage. Pair it again with full access from the Machines
            page of a device that has it, or run <code>tally pair</code>.
          </p>
          <div className="actions">
            <button onClick={() => ask(false)}>Close</button>
          </div>
        </Modal>
      )}
      {asking && !readonly && (
        <Modal title="Ask providers for fresh usage?" close={() => ask(false)}>
          <div className="stack">
            <p>
              Tally checks every two minutes on its own. This asks now. Accounts read in the last 15
              seconds, or waiting after a failure, are skipped.
            </p>
            <p>Pulling down or reloading the page only shows Tally’s saved readings.</p>
          </div>
          <div className="actions">
            <button onClick={() => ask(false)}>Cancel</button>
            <button
              className="primary"
              disabled={locked}
              onClick={() => {
                ask(false);
                refresh(true);
                void run(async () => {
                  const s = await api.refresh();
                  bump((n) => n + 1);
                  return s;
                }, "Usage refreshed").finally(() => refresh(false));
              }}
            >
              Refresh usage
            </button>
          </div>
        </Modal>
      )}
      {notice &&
        createPortal(
          <div className="toast" role={notice.error ? "alert" : "status"}>
            {notice.message}
            {canUndo && (
              <button
                disabled={locked}
                onClick={() =>
                  void run(
                    () => api.activate(m.id, previous.id),
                    `${previous.label} restored on ${m.name}`,
                  )
                }
              >
                Undo
              </button>
            )}
            <button className="icon" aria-label="Dismiss" onClick={() => notify(undefined)}>
              <Icon name="close" />
            </button>
          </div>,
          notice.undo ? document.body : host,
        )}
    </Session>
  );
}
createRoot(document.getElementById("root")!).render(
  <>
    <PullToReload />
    <App />
  </>,
);
