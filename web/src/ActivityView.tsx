import { useEffect, useState } from "react";
import { api, type Activity as Report, type Integration } from "./api";
import { ranges, summarize, trend, type Range, type Total } from "./activity";
import { useSession } from "./ui";
import { provider } from "./connections";
import { Mark } from "./Accounts";
import "./activity.css";

const usd = new Intl.NumberFormat(undefined, { style: "currency", currency: "USD" });
const percent = new Intl.NumberFormat(undefined, {
  style: "percent",
  minimumFractionDigits: 1,
  maximumFractionDigits: 1,
});
function Row({
  title,
  t,
  total,
  source,
}: {
  title: string;
  t: Total;
  total: Total;
  source?: string;
}) {
  const share = total.tokens ? t.tokens / total.tokens : 0;
  const known = source && Object.hasOwn(provider, source) ? (source as Integration) : undefined;
  return (
    <tr>
      <th scope="row">
        <span className="source">
          {known && <Mark s={{ provider: known, color: 0 }} />}
          {title}
        </span>
      </th>
      <td className="share">
        <span className="share-bar">
          <i style={{ transform: `scaleX(${share})` }} />
        </span>
        <span className="share-value">
          {percent.format(share)}
          <span className="mobile-label"> of tokens</span>
        </span>
      </td>
      <td>
        <small className="mobile-label">Tokens</small>
        {t.tokens.toLocaleString()}
      </td>
      <td>
        <small className="mobile-label">Requests</small>
        {t.requests.toLocaleString()}
      </td>
      <td>
        <small className="mobile-label">Est. USD</small>
        {t.unpriced && t.unpriced === t.requests ? "Unpriced" : usd.format(t.cost)}
      </td>
    </tr>
  );
}
export function Activity() {
  const { state, now, lost, revision } = useSession();
  const [id, select] = useState("");
  const [range, set] = useState<Range>(ranges[2]);
  const [reports, load] = useState<Report[]>();
  const [errors, fail] = useState<string[]>([]);
  const [group, choose] = useState("Provider");
  const [point, inspect] = useState<number>();
  const machines = state.machines.filter((m) => !id || id === m.id);
  const key = JSON.stringify(machines.map((m) => [m.id, m.connection]));
  const minute = Math.floor(now / 120000);
  useEffect(() => {
    if (lost) return;
    let current = true;
    void Promise.allSettled(machines.map((m) => api.activity(m.id))).then((results) => {
      if (!current) return;
      load(results.flatMap((r) => (r.status === "fulfilled" ? [r.value] : [])));
      fail(
        results.flatMap((r, i) =>
          r.status === "rejected" ? [`${machines[i].name}: ${r.reason.message}`] : [],
        ),
      );
    });
    return () => {
      current = false;
    };
  }, [key, lost, revision, minute]);
  const data = reports?.filter((r) => machines.some((m) => m.id === r.machineId)) ?? [];
  const { total, providers, models } = summarize(data, range, now);
  const days = trend(data, now).filter((d) => d.ago <= range.from && d.ago >= range.to);
  const max = Math.max(1, ...days.map((d) => d.tokens));
  const index = Math.min(point ?? days.length - 1, days.length - 1);
  const selected = days[index];
  const day = (ago: number) => {
    const zone = data[0]?.timezone;
    const today = new Intl.DateTimeFormat("en-CA", {
      timeZone: zone,
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
    }).format(now);
    const date = new Date(`${today}T12:00:00Z`);
    date.setUTCDate(date.getUTCDate() - ago);
    return date.toLocaleDateString(undefined, { month: "short", day: "numeric", timeZone: "UTC" });
  };
  return (
    <>
      <div className="line title">
        <h1>Activity</h1>
        <select
          aria-label="Machine"
          value={id}
          onChange={(e) => {
            load(undefined);
            fail([]);
            inspect(undefined);
            select(e.target.value);
          }}
        >
          <option value="">All machines</option>
          {state.machines.map((m) => (
            <option key={m.id} value={m.id}>
              {m.name}
            </option>
          ))}
        </select>
      </div>
      <div className="segments">
        {ranges.map((x) => (
          <button
            key={x.id}
            aria-pressed={x === range}
            onClick={() => {
              set(x);
              inspect(undefined);
            }}
          >
            {x.label}
          </button>
        ))}
      </div>
      {errors.map((x) => (
        <p key={x} className="warning">
          {x}
        </p>
      ))}
      {!reports ? (
        <p>Reading activity…</p>
      ) : !data.length ? (
        <p>No machines available</p>
      ) : (
        <>
          <div className="panel pad stack activity-summary">
            <div className="totals">
              {[
                ["Total tokens", total.tokens.toLocaleString()],
                ["Requests", total.requests.toLocaleString()],
                [
                  "Est. API cost",
                  total.unpriced && total.unpriced === total.requests
                    ? "Unpriced"
                    : usd.format(total.cost),
                ],
              ].map(([label, value]) => (
                <div key={label}>
                  <small>{label}</small>
                  <b>{value}</b>
                </div>
              ))}
            </div>
            {days.length > 1 && (
              <div>
                <div className="chart-reading">
                  <span>{day(selected.ago)}</span>
                  <b>{selected.tokens.toLocaleString()} tokens</b>
                </div>
                <div className="chart">
                  {days.map((d) => (
                    <div aria-hidden="true" key={d.ago} data-current={d === selected}>
                      <span>
                        <i style={{ transform: `scaleY(${d.tokens / max})` }} />
                      </span>
                    </div>
                  ))}
                  <input
                    type="range"
                    min={0}
                    max={days.length - 1}
                    value={index}
                    aria-label="Daily tokens"
                    aria-valuetext={`${day(selected.ago)}: ${selected.tokens.toLocaleString()} tokens`}
                    onChange={(e) => inspect(e.target.valueAsNumber)}
                    onPointerMove={(e) => {
                      if (e.pointerType === "mouse" || e.buttons) {
                        const rect = e.currentTarget.getBoundingClientRect();
                        inspect(
                          Math.max(
                            0,
                            Math.floor(((e.clientX - rect.left) * days.length) / rect.width),
                          ),
                        );
                      }
                    }}
                  />
                </div>
                <div className="line">
                  <small>{day(range.from)}</small>
                  <small>Today</small>
                </div>
              </div>
            )}
            <p className="estimate">
              API price estimate only.{" "}
              {total.unpriced > 0 &&
                `Excludes ${total.unpriced} unpriced ${total.unpriced === 1 ? "request" : "requests"}.`}{" "}
              Days follow each machine’s local time.
            </p>
          </div>
          <section>
            <div className="line">
              <h2>Breakdown</h2>
              <select aria-label="Group by" value={group} onChange={(e) => choose(e.target.value)}>
                {["Provider", "Model", "Day"].map((g) => (
                  <option key={g}>{g}</option>
                ))}
              </select>
            </div>
            <div className="panel">
              {!total.requests ? (
                <p className="pad">No requests in this period</p>
              ) : (
                <table className="breakdown">
                  <thead>
                    <tr>
                      <th>{group}</th>
                      <th>Token share</th>
                      <th>Tokens</th>
                      <th>Requests</th>
                      <th>Est. USD</th>
                    </tr>
                  </thead>
                  <tbody>
                    {group === "Day"
                      ? days
                          .toReversed()
                          .map((d) => <Row key={d.ago} title={day(d.ago)} t={d} total={total} />)
                      : group === "Provider"
                        ? providers.map((t) => (
                            <Row
                              key={t.provider}
                              source={t.provider}
                              total={total}
                              title={provider[t.provider as Integration] ?? t.provider}
                              t={t}
                            />
                          ))
                        : models.map((t) => (
                            <Row
                              key={t.provider + t.model}
                              source={t.provider}
                              total={total}
                              title={t.model}
                              t={t}
                            />
                          ))}
                  </tbody>
                </table>
              )}
            </div>
          </section>
        </>
      )}
    </>
  );
}
