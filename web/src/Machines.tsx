import { useEffect, useId, useState, useRef } from "react";
import {
  api,
  type Access,
  type Client,
  type Machine,
  type MachineIcon,
  type Integration,
} from "./api";
import { Age, Icon, Modal, canReachOpenCode, exact, useSession } from "./ui";
import { Mark, Name, WakeFailover } from "./Accounts";
import { connection, failoverFor, integrations } from "./connections";
import { localTime } from "./quota";
import "./machines.css";

function Rule({ m, p }: { m: Machine; p: Integration }) {
  const { state, locked, run, now } = useSession();
  const { saved, sleep } = failoverFor(m, p, now);
  const switchId = useId();
  const last = saved?.last;
  const [ids, order] = useState(saved?.loginIds ?? []);
  const [on, toggle] = useState(saved?.enabled ?? false);
  const [limit, set] = useState(String(saved?.thresholdPercent ?? 2));
  const logins = m.logins.filter((l) => l.integration === p);
  const login = (id: string) => logins.find((l) => l.id === id);
  const key = (id: string) =>
    state.subscriptions.find((s) => s.id === login(id)?.subscriptionId)?.kind === "api_key";
  const name = (id: string) => login(id)?.label ?? "Missing login";
  const active = logins.find((l) => l.active);
  const account = state.subscriptions.find((s) => s.id === active?.subscriptionId);
  const next = logins.find((l) => l.id === saved?.nextLoginId);
  const summary =
    sleep ??
    (!saved?.enabled
      ? "Failover off"
      : !active
        ? "No active account"
        : account?.kind === "api_key"
          ? "Failover on"
          : next
            ? `At ${saved.thresholdPercent}%, try ${next.label}${key(next.id) ? " (API)" : ""}`
            : `At ${saved.thresholdPercent}%, no backup ready`);
  const noTarget = saved?.problem?.code === "failover_no_target";
  const dirty =
    on !== (saved?.enabled ?? false) ||
    limit !== String(saved?.thresholdPercent ?? 2) ||
    JSON.stringify(ids) !== JSON.stringify(saved?.loginIds ?? []);
  const disabled = locked || !canReachOpenCode(m);
  const drag = useRef<{ start: number; top: number; centers: number[] } | null>(null);
  function move(i: number, j: number) {
    const a = [...ids];
    a.splice(j, 0, ...a.splice(i, 1));
    order(a);
  }
  return (
    <details
      className="rule"
      onToggle={(e) => {
        if (e.currentTarget.open) {
          order(saved?.loginIds ?? []);
          set(String(saved?.thresholdPercent ?? 2));
          toggle(saved?.enabled ?? false);
        }
      }}
    >
      <summary>
        <Mark s={account ?? { provider: p, color: 0 }} integration={p} />
        <span className="rule-login">
          <Name text={active?.label ?? "No active login"} />
          <small>{connection(p, account?.kind)}</small>
        </span>
        <span className="rule-state" data-enabled={saved?.enabled}>
          {saved?.problem || active?.needsSignIn ? (
            <>
              <span className="warning">
                <Icon name="alert" size={15} />{" "}
                {active?.needsSignIn ? "Signed out" : noTarget ? "No backup ready" : "Switch failed"}
              </span>
              {(sleep || (!active?.needsSignIn && !noTarget)) && <small>{summary}</small>}
            </>
          ) : (
            <>
              <span className={sleep ? undefined : "saved"}>{summary}</span>
              {dirty && <span className="draft">Unsaved</span>}
            </>
          )}
        </span>
        <Icon name="down" size={16} />
      </summary>
      <div className="editor stack">
        {saved?.problem && (
          <p className="advice warning">
            <Icon name="alert" />
            {saved.problem.message}
          </p>
        )}
        {active?.notice && (
          <p className={`advice ${active.needsSignIn ? "warning" : "risk"}`}>
            <Icon name="alert" />
            {active.notice}
          </p>
        )}
        {last && (
          <div className="last-change">
            <small>
              <Icon name="clock" size={15} />
              Last switch {localTime(last.at, now, true)}
            </small>
            <b>
              {name(last.fromLoginId)} <Icon name="next" size={14} /> {name(last.toLoginId)}
            </b>
            <p>{last.reason}</p>
          </div>
        )}
        <div className="line">
          <label className="grow" htmlFor={switchId}>
            Automatic failover
          </label>
          {sleep && <WakeFailover m={m} p={p} />}
          <input
            id={switchId}
            type="checkbox"
            checked={on}
            disabled={disabled}
            onChange={(e) => toggle(e.target.checked)}
          />
        </div>
        <label className="line">
          <span>
            Switch at<small>0 to 50% left</small>
          </span>
          <span className="threshold">
            <input
              type="number"
              min="0"
              max="50"
              step="any"
              value={limit}
              disabled={disabled}
              onChange={(e) => set(e.target.value)}
            />
            %
          </span>
        </label>
        <div>
          <h3>Try in order</h3>
          <small>
            Tally goes back up the list after a reset. Pinned threads keep their account.
          </small>
        </div>
        <ol aria-label="Failover order">
          {ids.map((id, i) => (
            <li key={id}>
              <div className="line">
                <span
                  className="grip"
                  onPointerDown={(e) => {
                    if (disabled || !e.isPrimary || e.button !== 0) return;
                    const row = e.currentTarget.closest("li")!;
                    const centers = Array.from(row.parentElement!.children, (x) => {
                      const r = x.getBoundingClientRect();
                      return r.y + r.height / 2;
                    });
                    drag.current = {
                      start: e.clientY,
                      top: centers[i],
                      centers,
                    };
                    e.currentTarget.setPointerCapture(e.pointerId);
                    row.classList.add("dragging");
                  }}
                  onPointerMove={(e) => {
                    if (!drag.current || !e.currentTarget.hasPointerCapture(e.pointerId)) return;
                    e.currentTarget.closest("li")!.style.transform =
                      `translateY(${e.clientY - drag.current.start}px)`;
                  }}
                  onLostPointerCapture={(e) => {
                    if (!e.isPrimary) return;
                    const row = e.currentTarget.closest("li")!;
                    row.classList.remove("dragging");
                    row.style.transform = "";
                    drag.current = null;
                  }}
                  onPointerUp={(e) => {
                    const d = drag.current;
                    if (!d || disabled || !e.isPrimary) return;
                    const y = d.top + e.clientY - d.start;
                    const nearest = d.centers.reduce(
                      (best, c, j) => (Math.abs(c - y) < Math.abs(d.centers[best] - y) ? j : best),
                      i,
                    );
                    e.currentTarget.releasePointerCapture(e.pointerId);
                    const row = e.currentTarget.closest("li")!;
                    row.classList.remove("dragging");
                    row.style.transform = "";
                    drag.current = null;
                    move(i, nearest);
                  }}
                >
                  <Icon name="grip" size={16} />
                  <span>
                    {name(id)}
                    {key(id) && <small>Per token</small>}
                    {login(id)?.needsSignIn && <small>Signed out</small>}
                  </span>
                </span>
                <div className="tools">
                  {(["up", "down"] as const).map((dir, d) => (
                    <button
                      className="icon"
                      key={dir}
                      aria-label={`Move ${name(id)} ${dir}`}
                      disabled={disabled || (d ? i === ids.length - 1 : i === 0)}
                      onClick={() => move(i, i + (d ? 1 : -1))}
                    >
                      <Icon name={dir} />
                    </button>
                  ))}
                  <button
                    className="icon"
                    disabled={disabled}
                    aria-label={`Remove ${name(id)}`}
                    onClick={() => order(ids.filter((x) => x !== id))}
                  >
                    <Icon name="close" />
                  </button>
                </div>
              </div>
            </li>
          ))}
        </ol>
        <select
          aria-label="Add account"
          disabled={disabled}
          value=""
          onChange={(e) => order([...ids, e.target.value])}
        >
          <option value="" disabled>
            Add account
          </option>
          {logins
            .filter((l) => !ids.includes(l.id))
            .map((l) => (
              <option value={l.id} key={l.id} disabled={l.needsSignIn}>
                {l.label}
                {key(l.id) ? " (billed per token)" : ""}
              </option>
            ))}
        </select>
        {ids.some(key) && (
          <p className="advice billing">
            <Icon name="alert" />
            API keys bill per token when failover selects them.
          </p>
        )}
        {on && !ids.length && <p>Add an account to enable failover.</p>}
        <button
          className="primary"
          disabled={
            disabled || !dirty || !limit || !(+limit >= 0 && +limit <= 50) || (on && !ids.length)
          }
          onClick={() =>
            void run(
              () =>
                api.setFailover(m.id, p, {
                  enabled: on,
                  thresholdPercent: +limit,
                  loginIds: ids,
                }),
              "Failover saved",
            )
          }
        >
          Save failover
        </button>
      </div>
    </details>
  );
}
const icons: Record<MachineIcon, string> = {
  laptop: "Laptop",
  desktop: "Desktop",
  mini: "Mini PC",
  workstation: "Workstation",
  server: "Server",
  cloud: "Cloud",
};
function Profile({ m, close }: { m: Machine; close: () => void }) {
  const { locked, run } = useSession();
  const [name, edit] = useState(m.name === m.defaultName ? "" : m.name);
  const [icon, pick] = useState(m.icon);
  return (
    <Modal title="Name and icon" subtitle={m.name} close={close}>
      <form
        className="stack"
        onSubmit={async (e) => {
          e.preventDefault();
          if (
            !locked &&
            (await run(() => api.setMachineProfile(m.id, { name, icon }), "Machine saved"))
          )
            close();
        }}
      >
        <label>
          Name
          <input
            maxLength={64}
            placeholder={m.defaultName}
            value={name}
            onChange={(e) => edit(e.target.value)}
          />
          <small>Leave it empty to use {m.defaultName}.</small>
        </label>
        <fieldset className="machine-icons">
          <legend>Icon</legend>
          {(Object.keys(icons) as MachineIcon[]).map((kind) => (
            <label key={kind}>
              <input type="radio" name="icon" checked={icon === kind} onChange={() => pick(kind)} />
              <Icon name={kind} size={24} />
              {icons[kind]}
            </label>
          ))}
        </fieldset>
        <button className="primary" disabled={locked}>
          Save
        </button>
      </form>
    </Modal>
  );
}
function MachineRow({ m }: { m: Machine }) {
  const { run, locked } = useSession();
  const [ask, set] = useState(false);
  const [editing, edit] = useState(false);
  const available = integrations.filter((p) => m.logins.some((l) => l.integration === p));
  const offline = m.connection === "offline";
  return (
    <article className="panel">
      <div className="machine-head">
        <div className="line">
          <Icon name={m.icon} size={22} />
          <h2 className="grow">{m.name}</h2>
          <span className="connection" data-offline={offline}>
            <Icon name={offline ? "offline" : "connected"} size={17} />
            {offline ? "Offline" : "Connected"}
          </span>
        </div>
        <div className="line">
          <small>
            {[
              m.name !== m.defaultName && m.defaultName,
              m.os === "darwin" ? "macOS" : m.os === "linux" ? "Linux" : m.os,
              m.version && `Tally ${m.version}`,
              m.connection === "local" && "This server",
            ]
              .filter(Boolean)
              .join(" / ")}
          </small>
          <div className="tools">
            <button
              className="quiet"
              aria-label={`Edit the name and icon of ${m.name}`}
              disabled={locked || offline}
              onClick={() => edit(true)}
            >
              Edit
            </button>
            {m.connection !== "local" && (
              <button className="quiet" disabled={locked} onClick={() => set(true)}>
                Unlink
              </button>
            )}
          </div>
        </div>
        {offline && <small>Last seen: {m.lastSeenAt ? <Age at={m.lastSeenAt} /> : "Never"}</small>}
        {m.problem && <p>{m.problem.message}</p>}
        {m.openCode.error && (
          <p className="advice warning">
            <Icon name="alert" />
            {m.openCode.error.message}
          </p>
        )}
      </div>
      {available.length ? (
        <div className="rules">
          {available.map((p) => (
            <Rule key={p} m={m} p={p} />
          ))}
        </div>
      ) : (
        <p className="pad">No logins reported</p>
      )}
      {editing && <Profile m={m} close={() => edit(false)} />}
      {ask && (
        <Modal title={`Unlink ${m.name}?`} close={() => set(false)}>
          <p>
            This stops sharing readings and commands with {m.name}. A new pairing code is required
            to reconnect.
          </p>
          <div className="actions">
            <button onClick={() => set(false)}>Cancel</button>
            <button
              disabled={locked}
              className="danger"
              onClick={() => void run(() => api.unlink(m.id), "Machine unlinked")}
            >
              Unlink machine
            </button>
          </div>
        </Modal>
      )}
    </article>
  );
}
function Pair({ link, close }: { link: boolean; close: () => void }) {
  const { locked, run, now } = useSession();
  const [url, address] = useState("");
  const [code, edit] = useState("");
  const [access, choose] = useState<Access>("read");
  const [result, set] = useState<Awaited<ReturnType<typeof api.createPairingCode>>>();
  const local = ["localhost", "127.0.0.1", "[::1]"].includes(location.hostname);
  return (
    <Modal title={link ? "Link another machine" : "Pair a device"} close={close}>
      {link ? (
        <form
          className="stack"
          onSubmit={async (e) => {
            e.preventDefault();
            if (!locked && (await run(() => api.link(url.trim(), code.trim()), "Machine linked")))
              close();
          }}
        >
          <p>
            Run <code>tally pair</code> on the other machine. Use HTTPS outside a private network.
          </p>
          <label>
            Server address
            <input
              type="url"
              placeholder="https://devbox.example.com"
              required
              value={url}
              onChange={(e) => address(e.target.value)}
            />
          </label>
          <label>
            Pairing code
            <input
              required
              placeholder="ABCD-2345"
              value={code}
              onChange={(e) => edit(e.target.value)}
            />
          </label>
          <button className="primary" disabled={locked}>
            Link machine
          </button>
        </form>
      ) : (
        <div className="stack">
          <p>
            {local
              ? "On the other device, open this computer’s tunnel or network address, then enter the code."
              : `On the other device, open ${location.origin}, then enter the code.`}
          </p>
          {result && Date.parse(result.expiresAt) > now ? (
            <>
              <h3>{access === "full" ? "Full" : "Read-only"} access</h3>
              <code className="code">{result.code}</code>
              <p>Use once before {exact(result.expiresAt)}.</p>
            </>
          ) : (
            <>
              {result && <p>Code expired</p>}
              <label>
                Access
                <select
                  value={access}
                  onChange={(e) => choose(e.target.value as Access)}
                  disabled={locked}
                >
                  <option value="read">Read-only</option>
                  <option value="full">Full</option>
                </select>
              </label>
              <button
                className="primary"
                disabled={locked}
                onClick={() => void run(async () => set(await api.createPairingCode(access)))}
              >
                Create code
              </button>
            </>
          )}
        </div>
      )}
    </Modal>
  );
}
export function Machines() {
  const { state, client, locked, run, signOut, lost, busy, revision } = useSession();
  const [modal, open] = useState<"link" | "pair">();
  const [clients, list] = useState<Client[]>();
  const [error, fail] = useState("");
  const [target, ask] = useState<Client>();
  const full = client.access === "full";
  const ids = state.machines.map((x) => x.id).join();
  useEffect(() => {
    let current = true;
    if (full && !lost)
      api.clients().then(
        (x) => {
          if (current) {
            list(x.clients);
            fail("");
          }
        },
        (e) => {
          if (current) fail(e.message);
        },
      );
    return () => {
      current = false;
    };
  }, [full, lost, ids, revision]);
  return (
    <>
      <div className="line title">
        <h1>Machines</h1>
        {full && (
          <button disabled={locked} onClick={() => open("link")}>
            <Icon name="plus" />
            Link machine
          </button>
        )}
      </div>
      <div className="machine-list">
        {state.machines.map((m) => (
          <MachineRow m={m} key={m.id} />
        ))}
      </div>
      {!full && (
        <div className="actions">
          <button disabled={busy || lost} onClick={signOut}>
            Sign out
          </button>
        </div>
      )}
      {full && (
        <section className="clients">
          <div className="line">
            <h2>Paired clients</h2>
            <button disabled={locked} onClick={() => open("pair")}>
              Pair a device
            </button>
          </div>
          {error && <p className="warning">{error}</p>}
          <div className="panel">
            {clients?.map((c) => (
              <div className="line pad" key={c.id}>
                <div>
                  <b>
                    {state.machines.find((m) => m.id === c.machineId)?.name ?? c.name}
                    {c.id === client.id && " (this browser)"}
                  </b>
                  <small>
                    {c.access === "read" ? "Read-only" : "Full access"}
                    {c.createdAt && ` since ${exact(c.createdAt)}`}
                  </small>
                </div>
                {c.id === client.id ? (
                  <button disabled={busy || lost} onClick={signOut}>
                    Sign out
                  </button>
                ) : (
                  <button disabled={locked} className="danger" onClick={() => ask(c)}>
                    Revoke
                  </button>
                )}
              </div>
            ))}
          </div>
        </section>
      )}
      {modal && <Pair link={modal === "link"} close={() => open(undefined)} />}
      {target && (
        <Modal title={`Revoke access for ${target.name}?`} close={() => ask(undefined)}>
          <p>This client will need another code to connect.</p>
          <div className="actions">
            <button onClick={() => ask(undefined)}>Cancel</button>
            <button
              className="danger"
              disabled={locked}
              onClick={() =>
                void run(async () => {
                  await api.revokeClient(target.id);
                  list(clients?.filter((x) => x.id !== target.id));
                  ask(undefined);
                }, "Access revoked")
              }
            >
              Revoke access
            </button>
          </div>
        </Modal>
      )}
    </>
  );
}
