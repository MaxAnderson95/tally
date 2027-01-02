import { useEffect, useState } from "react";
import { api, type Subscription, type Machine, type ResetCredit, type ResetOperation } from "./api";
import { quotaOnly } from "./connections";
import { Icon, Modal, exact, logins, usable, useSession } from "./ui";
import { resetResult, spend, unanswered, uuid, type Attempt } from "./reset";

type Props = { s: Subscription; machines: Machine[] };
function Warmup({ s, machines }: Props) {
  const { locked, run, state } = useSession();
  const w = s.warmup;
  const [sender, set] = useState(w?.machineId ?? machines[0]?.id);
  const [model, pick] = useState(w?.model ?? "");
  const [time, edit] = useState(w?.startTime ?? "");
  const [models, load] = useState<{ id: string; name: string }[]>();
  const [error, fail] = useState("");
  const available = machines.some((m) => m.id === sender);
  const blocked = w?.enabled && !machines.some((m) => m.id === w.machineId);
  useEffect(() => {
    let current = true;
    load(undefined);
    fail("");
    if (available)
      api.models(sender, s.id).then(
        (x) => {
          if (current) load(x.models);
        },
        (e) => {
          if (current) fail(e.message);
        },
      );
    return () => {
      current = false;
    };
  }, [available, sender, s.id]);
  const selected = models?.find((x) => x.id === model) ?? models?.[0];
  return (
    <details className="block">
      <summary>Warm-ups: {w?.enabled ? "on" : "off"}</summary>
      <div className="stack">
        {w && (
          <p className={w.needsAttention ? "warning" : ""}>
            {state.machines.find((m) => m.id === w.machineId)?.name}: {w.message}
            {w.lastAttemptAt && (
              <>
                <br />
                Last attempt: {exact(w.lastAttemptAt)}
              </>
            )}
            {w.nextAt && (
              <>
                <br />
                Next: {exact(w.nextAt)}
              </>
            )}
          </p>
        )}
        {blocked && <p>Reconnect the sending machine to edit warm-ups.</p>}
        <label>
          Sending machine
          <select value={sender ?? ""} onChange={(e) => set(e.target.value)}>
            {!available && <option value={sender}>Unavailable</option>}
            {machines.map((m) => (
              <option key={m.id} value={m.id}>
                {m.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Model
          <select
            disabled={!selected}
            value={selected?.id ?? ""}
            onChange={(e) => pick(e.target.value)}
          >
            {!selected && (
              <option>{available && !error && !models ? "Loading…" : "No models available"}</option>
            )}
            {models?.map((x) => (
              <option key={x.id} value={x.id}>
                {x.name}
              </option>
            ))}
          </select>
        </label>
        {error && <p className="warning">{error}</p>}
        <label>
          Earliest time on sending machine
          <input type="time" value={time} onChange={(e) => edit(e.target.value)} />
        </label>
        <div className="actions">
          {w?.enabled && (
            <button
              disabled={locked || blocked}
              onClick={() =>
                void run(
                  () =>
                    api.setWarmup(w.machineId, s.id, {
                      enabled: false,
                      model: w.model,
                      startTime: w.startTime,
                    }),
                  "Warm-ups off",
                )
              }
            >
              Turn off
            </button>
          )}
          <button
            disabled={locked || blocked || !available || !selected}
            onClick={() =>
              selected &&
              void run(
                () =>
                  api.setWarmup(sender, s.id, {
                    enabled: true,
                    model: selected.id,
                    startTime: time || null,
                  }),
                "Warm-ups saved",
              )
            }
          >
            {w?.enabled ? "Save warm-ups" : "Turn on warm-ups"}
          </button>
        </div>
      </div>
    </details>
  );
}
function Resets({ s, machines }: Props) {
  const { run, locked, state } = useSession();
  const [credits, list] = useState<ResetCredit[]>();
  const [choice, select] = useState<Attempt>();
  const [result, show] = useState<ResetOperation>();
  const last =
    result && (!s.lastReset || Date.parse(result.updatedAt) > Date.parse(s.lastReset.updatedAt))
      ? result
      : s.lastReset;
  const pending = last?.state === "pending";
  const unknown = last?.state === "unknown" && !last.acknowledged;
  const attempt = unanswered(s.id);
  const sender = machines[0]?.id;
  const credit = credits?.find((c) => c.id === choice?.creditId);
  function submit(a: Attempt) {
    select(undefined);
    void run(async () => {
      show(await spend(s.id, a));
      list(undefined);
    });
  }
  const expiry = (c: ResetCredit) =>
    c.expiresAt ? `Expires ${exact(c.expiresAt)}` : "Expiry unknown";
  const label = (c: ResetCredit) =>
    credits?.some(
      (other) => other.id !== c.id && other.title === c.title && other.expiresAt === c.expiresAt,
    )
      ? `${c.title} (${c.id})`
      : c.title;
  const count = s.usage?.resetsAvailable;
  return (
    <div className="block stack">
      <h3>Banked resets</h3>
      {last && (
        <p role="status">
          {resetResult(last)} {exact(last.updatedAt)}
        </p>
      )}
      {unknown ? (
        <button
          disabled={
            locked ||
            !state.machines.some((m) => m.id === last.machineId && m.connection !== "offline")
          }
          onClick={() =>
            void run(async () => {
              show(await api.acknowledgeReset(last.machineId, last.id));
              list(undefined);
            })
          }
        >
          Acknowledge unknown outcome
        </button>
      ) : pending ? null : attempt ? (
        <>
          <p className="warning">
            No answer for the previous reset. Retrying may spend this credit if the first request
            never arrived.
          </p>
          <button
            disabled={locked || !machines.some((m) => m.id === attempt.machineId)}
            onClick={() => select(attempt)}
          >
            Retry same reset
          </button>
        </>
      ) : !sender ? (
        <p>Connect a signed-in machine to see credits.</p>
      ) : (
        <>
          <button
            disabled={locked}
            onClick={() =>
              void run(async () => list((await api.resetCredits(sender, s.id)).credits))
            }
          >
            {credits
              ? "Refresh banked resets"
              : count === 1
                ? "Show 1 banked reset"
                : count == null
                  ? "Show banked resets"
                  : `Show ${count} banked resets`}
          </button>
          {credits?.length === 0 && <p>No credits available</p>}
          {credits?.map((c) => (
            <div key={c.id} className="line">
              <div>
                {label(c)}
                <small>{expiry(c)}</small>
              </div>
              <button
                disabled={locked || !c.available}
                onClick={() => select({ operationId: uuid(), creditId: c.id, machineId: sender })}
              >
                {c.available ? "Use reset" : "Unavailable"}
              </button>
            </div>
          ))}
        </>
      )}
      {choice && (
        <Modal title={`Spend a reset for ${s.name}?`} close={() => select(undefined)}>
          <p>
            {credit ? label(credit) : "Previously selected credit"}.{" "}
            {credit ? expiry(credit) : "Expiry unknown"}.
          </p>
          <p>This spends one banked reset to restore eligible ChatGPT limits. You can’t undo it.</p>
          <div className="actions">
            <button onClick={() => select(undefined)}>Cancel</button>
            <button
              className="primary"
              disabled={
                locked || pending || unknown || !machines.some((m) => m.id === choice.machineId)
              }
              onClick={() => submit(choice)}
            >
              Spend one reset
            </button>
          </div>
        </Modal>
      )}
    </div>
  );
}
export function Settings({ s, close }: { s: Subscription; close: () => void }) {
  const { state, locked, run } = useSession();
  const pinned = state.pins.includes(s.id);
  const machines = [
    ...new Set(
      logins(state.machines, s.id)
        .filter(({ m, l }) => usable(m, l))
        .map((x) => x.m),
    ),
  ];
  const matches = state.subscriptions.filter(
    (a) => a.id !== s.id && a.provider === s.provider && a.kind === s.kind,
  );
  const [target, set] = useState("");
  return (
    <>
      {s.kind === "subscription" && s.provider === "openai" && <Resets s={s} machines={machines} />}
      <div className="block stack">
        <h3>Color</h3>
        <div className="colors">
          {["Monochrome", "Blue", "Magenta", "Citron", "Violet", "Sky"].map((name, color) => (
            <button
              key={name}
              disabled={locked}
              data-color={color}
              aria-label={name}
              aria-pressed={color === s.color}
              onClick={() =>
                void run(() => api.updateSubscription(s.id, { color }), "Identity color saved")
              }
            >
              <span>{color === s.color && <Icon name="check" />}</span>
            </button>
          ))}
        </div>
        <label className="line">
          Pin to Mac menu bar
          <input
            type="checkbox"
            checked={pinned}
            disabled={locked}
            onChange={() =>
              void run(
                () =>
                  api.setPins(
                    pinned ? state.pins.filter((id) => id !== s.id) : [...state.pins, s.id],
                  ),
                pinned ? "Pin removed" : "Pinned to menu bar",
              )
            }
          />
        </label>
      </div>
      {s.kind === "subscription" && !quotaOnly(s.provider) && <Warmup s={s} machines={machines} />}
      {!quotaOnly(s.provider) && (matches.length > 0 || s.merged.length > 0) && (
        <details className="block">
          <summary>Same account</summary>
          <div className="stack">
            {s.merged.map((a) => (
              <div className="line" key={a.id}>
                {a.name || a.id}
                <button
                  disabled={locked}
                  onClick={() =>
                    void run(
                      () => api.updateSubscription(a.id, { sameAs: "" }),
                      "Accounts separated",
                    )
                  }
                >
                  Separate
                </button>
              </div>
            ))}
            {matches.length > 0 && (
              <>
                <label>
                  Show this account together with
                  <select value={target} onChange={(e) => set(e.target.value)}>
                    <option value="">Choose another account</option>
                    {matches.map((a) => (
                      <option value={a.id} key={a.id}>
                        {a.name} (
                        {logins(state.machines, a.id)
                          .map((x) => x.m.name)
                          .join(", ")}
                        )
                      </option>
                    ))}
                  </select>
                </label>
                <button
                  disabled={locked || !target}
                  onClick={async () => {
                    if (
                      await run(
                        () => api.updateSubscription(s.id, { sameAs: target }),
                        "Accounts combined",
                      )
                    )
                      close();
                  }}
                >
                  Mark as same account
                </button>
              </>
            )}
          </div>
        </details>
      )}
    </>
  );
}
