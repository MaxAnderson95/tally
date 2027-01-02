import { useEffect, useMemo, useState, useRef, useLayoutEffect, type ReactNode } from "react";
import {
  api,
  type Machine,
  type Login,
  type Subscription,
  type Integration,
  type State,
} from "./api";
import { Age, Icon, Modal, canReachOpenCode, logins, money, usable, useSession } from "./ui";
import {
  accountSource,
  connection,
  failoverFor,
  integrations,
  quotaOnly,
  subtitle,
} from "./connections";
import { activeHours, groupPins } from "./threadPins";
import {
  issue as issueOf,
  quota,
  rank,
  localTime,
  urgency,
  filledStrokes,
  type reading,
} from "./quota";
import { Settings } from "./Settings";
import "./accounts.css";
import logos from "./logos.json";

type Account = { s: Subscription };
type Reading = ReturnType<typeof reading>;
export function Mark({
  s,
  integration,
}: {
  s: Pick<Subscription, "provider" | "color">;
  integration?: Integration;
}) {
  const logo = logos[integration ?? s.provider];
  return (
    <span className="mark" data-color={s.color}>
      <svg viewBox={logo.viewBox} fill="currentColor" aria-hidden="true">
        <path d={logo.d} />
      </svg>
    </span>
  );
}
export function Name({ text }: { text: string }) {
  const ref = useRef<HTMLElement>(null);
  useLayoutEffect(() => {
    const el = ref.current!;
    if (!text.includes("@")) {
      el.textContent = text;
      return;
    }
    const chars = Array.from(text);
    const fit = () => {
      el.textContent = text;
      if (el.scrollWidth <= el.clientWidth) return;
      let lo = 0,
        hi = chars.length;
      const cut = (n: number) =>
        chars.slice(0, Math.ceil(n / 2)).join("") +
        "…" +
        chars.slice(chars.length - Math.floor(n / 2)).join("");
      while (lo + 1 < hi) {
        const n = Math.floor((lo + hi) / 2);
        el.textContent = cut(n);
        if (el.scrollWidth > el.clientWidth) hi = n;
        else lo = n;
      }
      el.textContent = cut(lo);
    };
    const observer = new ResizeObserver(fit);
    observer.observe(el);
    fit();
    return () => observer.disconnect();
  }, [text]);
  return <b className="name" aria-label={text} title={text} ref={ref} />;
}
function Meter({ x }: { x: Reading }) {
  const ref = useRef<HTMLSpanElement>(null);
  const [count, setCount] = useState(30);
  useLayoutEffect(() => {
    const el = ref.current!;
    const fit = () => setCount(Math.max(1, Math.round(el.clientWidth / 30)) * 5);
    const observer = new ResizeObserver(fit);
    observer.observe(el);
    fit();
    return () => observer.disconnect();
  }, []);
  const filled = filledStrokes(x.left, count);
  return (
    <span ref={ref} className="strokes" aria-hidden="true">
      {Array.from({ length: count }, (_, i) => (
        <i key={i}>{i < filled && <u />}</i>
      ))}
    </span>
  );
}
function Windows({
  s,
  detail = false,
  needsSignIn = false,
}: Account & { detail?: boolean; needsSignIn?: boolean }) {
  const { now } = useSession();
  const q = quota(s, now);
  if (s.kind === "api_key") return <small>Billed per token</small>;
  if (!q.windows.length) return needsSignIn || issueOf(s) ? null : <Issue text="No reading" />;
  return (
    <span className={detail ? "limits detailed" : "limits"}>
      {q.windows.map((x) => {
        const exact = detail && x.w.resetsAt ? `, ${localTime(x.w.resetsAt, now, true)}` : "";
        const empty = x.left === 0;
        return (
          <span
            key={x.w.id}
            className="limit"
            data-level={needsSignIn || s.reading.error || s.reading.stale ? "old" : x.level}
          >
            <span className={quotaOnly(s.provider) || x.w.label.length > 14 ? "long-window" : undefined}>
              {x.w.label}
            </span>
            <Meter x={x} />
            <strong>
              {x.percent}
              <span className="sr"> left</span>
            </strong>
            <small className="timing">
              {!empty && (
                <span>
                  {x.resetTime}
                  {exact}
                </span>
              )}
              {(empty || Number.isFinite(x.forecast)) && (
                <b>
                  {x.time[0].toUpperCase() + x.time.slice(1)}
                  {empty && exact}
                </b>
              )}
            </small>
          </span>
        );
      })}
    </span>
  );
}
function Facts({ s, home = false }: Account & { home?: boolean }) {
  const { now } = useSession();
  const u = s.usage;
  const at = s.reading.observedAt;
  const extra = u?.extraUsage;
  return (
    <span className="facts">
      {/* The login's own notice covers a rejected one, and says where to sign in. */}
      {!home && s.reading.error && s.reading.error.code !== "credentials_rejected" && (
        <span className="warning">{s.reading.error.message}</span>
      )}
      {extra && extra.enabled !== false && (extra.used || extra.enabled || extra.limit) && (
        <span>
          Extra usage{" "}
          <b>
            {extra.used ? money(extra.used) : extra.limit ? "limit" : "on"}
            {extra.limit && `${extra.used ? " of" : ""} ${money(extra.limit)}`}
          </b>
        </span>
      )}
      {u?.credits && (u.credits.unlimited || u.credits.balance) && (
        <span>
          Credits <b>{u.credits.unlimited ? "Unlimited" : u.credits.balance}</b>
        </span>
      )}
      {home && u?.resetsAvailable != null && (
        <span>
          Banked resets <b>{u.resetsAvailable}</b>
        </span>
      )}
      {home && at && now - Date.parse(at) >= 300000 && (
        <span>
          Read <Age at={at} />
        </span>
      )}
    </span>
  );
}
type MachinePins = Map<string, ReturnType<typeof groupPins>>;
function usePinned() {
  const { state, lost, revision } = useSession();
  const [pinned, set] = useState<MachinePins>(() => new Map());
  const reachable = lost
    ? ""
    : state.machines
        .filter((m) => m.connection !== "offline")
        .map((m) => m.id)
        .join();
  useEffect(() => {
    if (!reachable) return;
    let stopped = false;
    const load = async () => {
      const ids = reachable.split(",");
      const results = await Promise.all(
        ids.map((id) => api.threadPins(id).catch(() => ({ pins: [] }))),
      );
      if (stopped) return;
      const now = Date.now();
      set(new Map(results.map(({ pins }, i) => [ids[i], groupPins(pins, now)])));
    };
    void load();
    const timer = setInterval(() => void load(), 60000);
    return () => {
      stopped = true;
      clearInterval(timer);
    };
  }, [reachable, revision]);
  return pinned;
}
function Use({ active, pinned }: { active: boolean; pinned: number }) {
  return active ? (
    <span className="use-tag" data-use="active">
      <Icon name="check" size={13} />
      In use
    </span>
  ) : pinned ? (
    <span className="use-tag" data-use="pinned" title={`Active in the last ${activeHours} hours`}>
      {pinned} active {pinned === 1 ? "pin" : "pins"}
    </span>
  ) : (
    <span className="use-tag">Not in use</span>
  );
}
function Identity({
  s,
  label = s.name,
  entries,
  use,
}: Account & { label?: string; entries: Login[]; use: ReactNode }) {
  const caption = subtitle(accountSource(s, entries), s.plan);
  return (
    <span className="identity">
      <Mark s={s} integration={entries[0]?.integration} />
      <span>
        <span className="name-line">
          <Name text={label} />
          {use}
        </span>
        {label !== caption && <small>{caption}</small>}
      </span>
    </span>
  );
}
/** An old reading only waits for the next one. The others may need a person. */
function Issue({ text }: { text: string }) {
  return <small className={/^(Sign|Reading)/.test(text) ? "warning" : undefined}>{text}</small>;
}
const noticeLevel = (l: Login) => (l.needsSignIn ? "warning" : "risk");
function AccountRow({ s, login, pinned = 0 }: Account & { login?: Login; pinned?: number }) {
  const { state, lost } = useSession();
  const entries = login ? [login] : logins(state.machines, s.id).map((x) => x.l);
  const needsSignIn = entries.length > 0 && entries.every((l) => l.needsSignIn);
  const issue = issueOf(s, needsSignIn ? entries[0] : undefined, lost);
  return (
    <>
      <span className="account-head">
        <Identity
          s={s}
          label={login?.label}
          entries={entries}
          use={
            quotaOnly(s.provider) ? (
              <span className="use-tag">Quota only</span>
            ) : (
              <Use active={!!login} pinned={pinned} />
            )
          }
        />
        {issue && <Issue text={issue} />}
        <Icon name="next" size={16} />
      </span>
      <Windows s={s} needsSignIn={needsSignIn} />
    </>
  );
}
function onMachine(m: Machine, p: Integration, subscriptions: State["subscriptions"], now: number) {
  const choices = rank(
    m.logins.filter((x) => x.integration === p),
    subscriptions,
    now,
  );
  const current = choices.find((x) => x.l.active);
  const others = choices.filter((x) => !x.l.active);
  const best = others.find((x) => x.tier < 2 && usable(m, x.l));
  /** The current account is nearly out and another one clearly is not. */
  const urgent =
    !!current &&
    !issueOf(current.s, current.l) &&
    current.q.urgent &&
    !!best &&
    !best.q.urgent &&
    (best.tier < current.tier || (best.tier === current.tier && best.q.floor > current.q.floor));
  return { m, p, current, others, best, urgent };
}
type Row = ReturnType<typeof onMachine>;
type Place = { m: Machine; p: Integration };
function Switch({
  m,
  l,
  s,
  best = false,
  chooser = false,
  done,
}: Account & {
  m: Machine;
  l: Login;
  best?: boolean;
  chooser?: boolean;
  done: () => void;
}) {
  const { locked, run, state } = useSession();
  const [ask, set] = useState(false);
  const old = m.logins.find((x) => x.active && x.integration === l.integration);
  const disabled = locked || !usable(m, l) || l.active;
  async function activate() {
    if (disabled) return;
    const undo =
      old &&
      state.subscriptions.some((x) => x.id === old.subscriptionId && x.kind === "subscription")
        ? { machine: m.id, previous: old.id, current: l.id }
        : undefined;
    if (await run(() => api.activate(m.id, l.id), `${m.name} switched to ${l.label}`, undo)) {
      done();
      requestAnimationFrame(() =>
        document.getElementById(slot(m, l.integration))?.focus({ preventScroll: true }),
      );
    }
    set(false);
  }
  return (
    <>
      <button
        className={best ? "primary" : "use"}
        disabled={disabled}
        aria-label={`Use ${l.label} on ${m.name}`}
        onClick={() => (s.kind === "api_key" ? set(true) : void activate())}
      >
        {chooser ? "Use" : `Use on ${m.name}`}
      </button>
      {ask && (
        <Modal title={`Use ${l.label} on ${m.name}?`} close={() => set(false)}>
          <p>
            {connection(l.integration)} will bill every request using this API key per token. Pinned
            threads keep their account.
          </p>
          <div className="actions">
            <button onClick={() => set(false)}>Cancel</button>
            <button disabled={disabled} className="primary" onClick={() => void activate()}>
              Use API key
            </button>
          </div>
        </Modal>
      )}
    </>
  );
}
function slot(m: Machine, p: Integration) {
  return `active-${m.id}-${p}`;
}
export function WakeFailover({ m, p }: Place) {
  const { locked, run } = useSession();
  const [waking, setWaking] = useState(false);
  return (
    <button
      className="wake"
      aria-label={`Wake now for ${connection(p)} failover on ${m.name}`}
      aria-busy={waking}
      disabled={locked || !canReachOpenCode(m)}
      onClick={async () => {
        setWaking(true);
        await run(() => api.wakeFailover(m.id, p), "Failover awake");
        setWaking(false);
      }}
    >
      <span>Wake now</span>
      {waking && <span>Waking…</span>}
    </button>
  );
}
function UseAnother({ m, p, current, urgent, choose }: Row & { choose: () => void }) {
  return (
    <button
      className={urgent ? "primary another" : "another"}
      aria-label={`Use another account for ${connection(p, current?.s.kind)} on ${m.name}`}
      aria-haspopup="dialog"
      onClick={choose}
    >
      Use another account
    </button>
  );
}
function Active({
  choose,
  open,
  ...row
}: Row & { choose: () => void; open: (id: string) => void }) {
  const { m, p, current, others } = row;
  const { now } = useSession();
  const { sleep } = failoverFor(m, p, now);
  const ref = useRef<HTMLButtonElement>(null);
  const previous = useRef(current?.l.id);
  useLayoutEffect(() => {
    const changed = previous.current !== current?.l.id;
    previous.current = current?.l.id;
    if (!changed || matchMedia("(prefers-reduced-motion: reduce)").matches) return;
    ref.current?.querySelector(".identity")?.animate(
      [
        { opacity: 0.3, transform: "translateY(5px)" },
        { opacity: 1, transform: "none" },
      ],
      { duration: 170, easing: "cubic-bezier(.23,1,.32,1)" },
    );
    ref.current?.querySelectorAll(".strokes").forEach((el) =>
      el.animate([{ clipPath: "inset(0 95% 0 -5%)" }, { clipPath: "inset(0 -5% 0 -5%)" }], {
        duration: 200,
        easing: "cubic-bezier(.23,1,.32,1)",
      }),
    );
  }, [current?.l.id]);
  if (!current) return null;
  const { l, s } = current;
  return (
    <div className="slot">
      <button
        ref={ref}
        id={slot(m, p)}
        className="account-row"
        onClick={() => open(s.id)}
        aria-haspopup="dialog"
      >
        <AccountRow s={s} login={l} />
      </button>
      <div className="slot-foot">
        <Facts s={s} home />
        {others.length > 0 && <UseAnother {...row} choose={choose} />}
        {sleep && (
          <div className="line">
            <small>{sleep}</small>
            <WakeFailover m={m} p={p} />
          </div>
        )}
      </div>
    </div>
  );
}
function Chooser({
  m,
  p,
  pinned,
  close,
  open,
  done,
}: Place & {
  pinned: MachinePins;
  close: () => void;
  open: (id: string) => void;
  done: () => void;
}) {
  const { client, state, now, lost } = useSession();
  const { current, others, best } = onMachine(m, p, state.subscriptions, now);
  const candidates = others.filter((x) => x.s.kind !== "api_key");
  const keys = others.filter((x) => x.s.kind === "api_key");
  function item({ l, s }: (typeof others)[number]) {
    const count = pinned.get(m.id)?.get(l.id)?.active.length ?? 0;
    return (
      <div className="candidate" key={l.id}>
        <div className="line">
          <button className="inspect" onClick={() => open(s.id)}>
            <Mark s={s} integration={p} />
            <span>
              <span className="name-line">
                <Name text={l.label} />
                {(l.active || count > 0) && <Use active={l.active} pinned={count} />}
              </span>
              <small>
                {l === best?.l
                  ? `Best available${l.integration === "opencode" ? " / " + connection(l.integration, s.kind) : ""}`
                  : s.kind === "api_key"
                    ? connection(l.integration, s.kind)
                    : l.integration === "opencode"
                      ? connection(l.integration, s.kind)
                      : s.plan}
              </small>
            </span>
            <Icon name="next" size={14} />
          </button>
          {l.active ? null : l.needsSignIn ? (
            <small>Signed out</small>
          ) : (
            <Switch s={s} m={m} l={l} chooser best={best?.l === l} done={done} />
          )}
        </div>
        {l.notice && <small className={noticeLevel(l)}>{l.notice}</small>}
        {s.kind !== "api_key" && <Windows s={s} needsSignIn={l.needsSignIn} />}
        {!lost && s.reading.stale && s.reading.observedAt && (
          <small>
            Stale: <Age at={s.reading.observedAt} />
          </small>
        )}
        <Facts s={s} />
      </div>
    );
  }
  return (
    <Modal
      title="Use another account"
      subtitle={`${connection(p, current?.s.kind)} on ${m.name}`}
      close={close}
    >
      {client.access === "read" && <p>Read-only access</p>}
      {m.connection === "offline" && <p>{m.name} is offline.</p>}
      {m.openCode.error && <p className="warning">{m.openCode.error.message}</p>}
      {current && item(current)}
      {candidates.map(item)}
      {keys.length > 0 && (
        <>
          <h3 className="key-heading">API keys bill per token</h3>
          {keys.map(item)}
        </>
      )}
    </Modal>
  );
}
function PinnedThreads({ s, pinned }: Account & { pinned: MachinePins }) {
  const { state } = useSession();
  const [expanded, expand] = useState(false);
  const { active, inactive, count } = useMemo(() => {
    const groups = logins(state.machines, s.id).flatMap(({ m, l }) => {
      const group = pinned.get(m.id)?.get(l.id);
      return group ? [{ m, group }] : [];
    });
    function threads(kind: "active" | "inactive") {
      const rows = groups.flatMap(({ m, group }) =>
        group[kind].map((pin) => ({ m, pin, at: Date.parse(pin.activeAt) })),
      );
      return groups.length > 1 ? rows.sort((a, b) => b.at - a.at) : rows;
    }
    return {
      active: threads("active"),
      inactive: expanded ? threads("inactive") : [],
      count: groups.reduce((sum, { group }) => sum + group.inactive.length, 0),
    };
  }, [state.machines, s.id, pinned, expanded]);
  if (!active.length && !count) return null;
  function rows(threads: typeof active) {
    return (
      <ul className="thread-pins">
        {threads.map(({ m, pin }) => (
          <li key={`${m.id}:${pin.sessionId}:${pin.integration}`}>
            {pin.title || pin.sessionId}
            <small>
              {m.name} · <Age at={pin.activeAt} />
            </small>
          </li>
        ))}
      </ul>
    );
  }
  return (
    <div className="block">
      <h3>Pinned threads</h3>
      <small>{active.length ? "Active" : "No activity"} in the last {activeHours} hours</small>
      {active.length > 0 && rows(active)}
      {count > 0 && (
        <details onToggle={(event) => expand(event.currentTarget.open)}>
          <summary>Inactive ({count})</summary>
          {expanded && rows(inactive)}
        </details>
      )}
    </div>
  );
}
function Detail({
  s,
  pinned,
  close,
  done,
}: Account & {
  pinned: MachinePins;
  close: () => void;
  done: () => void;
}) {
  const { state, now } = useSession();
  const entries = logins(state.machines, s.id);
  const source = accountSource(
    s,
    entries.map((x) => x.l),
  );
  return (
    <Modal
      title={s.name}
      mark={<Mark s={s} integration={entries[0]?.l.integration} />}
      subtitle={subtitle(source, s.plan)}
      close={close}
    >
      <div className="stack">
        <Windows s={s} detail />
        <Facts s={s} />
        {s.reading.observedAt && (
          <small>
            {s.reading.stale ? "Stale. Updated" : "Updated"} {localTime(s.reading.observedAt, now)}
          </small>
        )}
        {(s.reading.stale || s.reading.error) && s.reading.nextAttemptAt && (
          <small>Next attempt: {localTime(s.reading.nextAttemptAt, now)}</small>
        )}
        <div className="targets">
          {quotaOnly(s.provider) && <small>Tally reads usage limits saved by T3 Code.</small>}
          {entries.map(({ m, l }) => (
            <div key={m.id + l.id}>
              {source !== connection(l.integration, s.kind) && (
                <small>{connection(l.integration, s.kind)}</small>
              )}
              {l.label !== s.name && <small>{l.label}</small>}
              {l.active ? (
                <span className="line">
                  <Icon name="check" />
                  In use on {m.name}
                </span>
              ) : (
                <Switch m={m} l={l} s={s} done={done} />
              )}
              {m.connection === "offline" ? (
                <small>Offline</small>
              ) : l.needsSignIn && !l.notice ? (
                <small>Signed out</small>
              ) : null}
              {l.notice && <small className={noticeLevel(l)}>{l.notice}</small>}
            </div>
          ))}
        </div>
        <PinnedThreads s={s} pinned={pinned} />
        <Settings s={s} close={done} />
      </div>
    </Modal>
  );
}
export function Accounts() {
  const { state, now, client, lost } = useSession();
  const [target, choose] = useState<{ machine: string; p: Integration }>();
  const [id, open] = useState<string>();
  const pinned = usePinned();
  const selected = state.subscriptions.find((s) => s.id === id);
  const machine = state.machines.find((m) => m.id === target?.machine);
  const close = () => {
    open(undefined);
    choose(undefined);
  };
  const active = new Set(
    state.machines.flatMap((m) => m.logins.filter((l) => l.active).map((l) => l.subscriptionId)),
  );
  const other = state.subscriptions.filter((s) => !active.has(s.id));
  const groups = state.machines.map((m) => ({
    m,
    rows: integrations
      .filter((p) => m.logins.some((l) => l.active && l.integration === p))
      .map((p) => {
        const row = onMachine(m, p, state.subscriptions, now);
        return client.access === "full" && !lost ? row : { ...row, urgent: false };
      }),
  }));
  const urgent = groups
    .flatMap((g) => g.rows)
    .filter((row) => row.current)
    .slice(1)
    .filter((row) => row.urgent);
  return (
    <>
      <h1 className="sr">Accounts</h1>
      {urgent.length > 0 && (
        <section className="panel device urgent-list">
          <h2>
            <Icon name="alert" size={21} />
            Warnings
          </h2>
          {urgent.map((row) => (
            <div key={slot(row.m, row.p)} className="urgent-line">
              <span>
                <b>{row.current!.l.label}</b> on {row.m.name}:{" "}
                <strong>{urgency(row.current!.q.limiting)}</strong>
              </span>
              <UseAnother {...row} choose={() => choose({ machine: row.m.id, p: row.p })} />
            </div>
          ))}
        </section>
      )}
      <div className="fleet">
        {groups.map(({ m, rows }) => {
          return (
            <article className="panel device" key={m.id}>
              <h2>
                <Icon name={m.icon} size={21} />
                {m.name}
                {m.connection === "offline" && <small>Offline</small>}
              </h2>
              {m.openCode.error && <p className="pad warning">{m.openCode.error.message}</p>}
              {m.logins.map(
                (l) =>
                  l.notice && (
                    <p className={`pad ${noticeLevel(l)}`} key={l.id}>
                      {l.notice}
                    </p>
                  ),
              )}
              {!rows.length && !m.openCode.error && (
                <p className="pad">
                  {m.logins.length
                    ? "No active accounts"
                    : other.some((s) => quotaOnly(s.provider))
                      ? "No OpenCode logins on this machine"
                      : "Sign in to a provider in OpenCode, then refresh usage."}
                </p>
              )}
              {rows.map((row) => (
                <Active
                  key={row.p}
                  {...row}
                  open={open}
                  choose={() => choose({ machine: m.id, p: row.p })}
                />
              ))}
            </article>
          );
        })}
      </div>
      {other.length > 0 && (
        <section>
          <h2>
            Other accounts <span>{other.length}</span>
          </h2>
          <div className="spare">
            {other.map((s) => (
              <div className="panel" key={s.id}>
                <button className="account-row" onClick={() => open(s.id)} aria-haspopup="dialog">
                  <AccountRow
                    s={s}
                    pinned={logins(state.machines, s.id).reduce(
                      (sum, { m, l }) => sum + (pinned.get(m.id)?.get(l.id)?.active.length ?? 0),
                      0,
                    )}
                  />
                  <Facts s={s} home />
                </button>
              </div>
            ))}
          </div>
        </section>
      )}
      {target && machine && (
        <Chooser m={machine} p={target.p} pinned={pinned} open={open} done={close} close={close} />
      )}
      {selected && (
        <Detail s={selected} pinned={pinned} close={() => open(undefined)} done={close} />
      )}
    </>
  );
}
