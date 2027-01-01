import { createContext, useContext, useLayoutEffect, useRef, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { span } from "./quota";
import type { Client, State, Machine, Login, Money } from "./api";

export type Undo = { machine: string; previous: string; current: string };
export const Session = createContext<{
  state: State;
  client: Client;
  locked: boolean;
  busy: boolean;
  lost: boolean;
  now: number;
  revision: number;
  run: (work: () => Promise<State | void>, message?: string, undo?: Undo) => Promise<boolean>;
  signOut: () => void;
} | null>(null);
export const useSession = () => useContext(Session)!;
export const logins = (machines: Machine[], id: string) =>
  machines.flatMap((m) => m.logins.filter((l) => l.subscriptionId === id).map((l) => ({ m, l })));
export const canReachOpenCode = (m: Machine) => m.connection !== "offline" && !m.openCode.error;
export const usable = (m: Machine, l: Login) => canReachOpenCode(m) && !l.needsSignIn;
export const exact = (v: string | null) =>
  v
    ? new Date(v).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })
    : "Unknown";
export function Age({ at }: { at: string | null }) {
  const { now } = useSession();
  if (!at) return <>No reading</>;
  const ms = now - Date.parse(at);
  return (
    <time dateTime={at} title={exact(at)}>
      {ms < 60000 ? "Just now" : `${span(Math.floor(ms / 60000) * 60000)} ago`}
    </time>
  );
}
export const money = ({ amount, currency }: Money) =>
  currency === "credits"
    ? `${amount} credits`
    : new Intl.NumberFormat(undefined, { style: "currency", currency }).format(Number(amount));
const paths = {
  connected: "M3 6Q12 -1 21 6M6 10q6-5 12 0M9 14q3-2 6 0M10 19l2 2 3-4",
  offline: "M3 3l18 18M8 5q7-2 13 2M3 7l1-1M6 11q2-2 5-2M9 15q3-2 6 0M12 19v.1",
  grip: "M8 6h.2M8 12h.2M8 18h.2M15 6h.2M15 12h.2M15 18h.2",
  laptop: "M4 5h16v12H4zM2 19h20",
  desktop: "M3 4h18v13H3zM8 21h8m-4-4v4",
  mini: "M5.5 7h13A2.5 2.5 0 0 1 21 9.5v5a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 14.5v-5A2.5 2.5 0 0 1 5.5 7M7 12h.1",
  workstation:
    "M5 4h14a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2M7 16h.1m3.9 0h.1m3.9 0h2",
  server: "M3 3h18v7H3zM3 14h18v7H3zM6 7h2m-2 10h2",
  cloud: "M17.5 19H9a7 7 0 1 1 6.7-9h1.8a4.5 4.5 0 1 1 0 9Z",
  Accounts: "M3 4h18v6H3zM3 14h18v6H3zM7 7h1m-1 10h1",
  Activity: "M4 20V10m5 10V4m6 16v-6m5 6V7",
  Machines: "M3 4h13v12H3zM6 20h6m-3-4v4m10-11h3v11h-6v-1",
  refresh: "M20 10a8 8 0 1 0 0 5M20 4v6h-6",
  dark: "M20 15A9 9 0 0 1 9 3a9 9 0 1 0 11 12Z",
  light:
    "M17 12a5 5 0 1 1-10 0 5 5 0 0 1 10 0M12 1v2m0 18v2M1 12h2m18 0h2M4 4l1.5 1.5m13 13L20 20M4 20l1.5-1.5m13-13L20 4",
  close: "M6 6l12 12M6 18 18 6",
  check: "M4 12l5 5L20 6",
  next: "M9 6l6 6-6 6",
  switch: "M3 8h17l-4-4M21 16H4l4 4",
  clock: "M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0M12 7v5l3 2",
  alert: "M12 3 2 21h20ZM12 10v4m0 3v.1",
  up: "M6 15l6-6 6 6",
  down: "M6 9l6 6 6-6",
  plus: "M4 12h16M12 4v16",
};
export function Icon({ name, size = 18 }: { name: keyof typeof paths; size?: number }) {
  return (
    <svg
      aria-hidden="true"
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
    >
      <path d={paths[name]} />
    </svg>
  );
}
export function Modal({
  title,
  mark,
  subtitle,
  close,
  children,
}: {
  title: string;
  mark?: ReactNode;
  subtitle?: string;
  close: () => void;
  children: ReactNode;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  useLayoutEffect(() => {
    const d = ref.current!;
    // Only compensate for scrollbars that consume space, once per stack.
    if (!document.querySelector("dialog[open]")) {
      const root = document.documentElement;
      root.style.setProperty("--gutter", `${innerWidth - root.clientWidth}px`);
    }
    d.showModal();
    return () => d.close();
  }, []);
  const session = useSession();
  return createPortal(
    <dialog
      ref={ref}
      aria-label={title}
      onCancel={(e) => {
        e.stopPropagation();
        e.preventDefault();
        close();
      }}
      onClick={(e) => {
        e.stopPropagation();
        if (e.target === ref.current) close();
      }}
    >
      <div>
        <div className="line heading">
          {mark}
          <div className="grow">
            <h2>{title}</h2>
            {subtitle && <small>{subtitle}</small>}
          </div>
          <button className="icon" aria-label="Close" onClick={close}>
            <Icon name="close" />
          </button>
        </div>
        {session?.lost && <p className="warning">Connection lost. Showing old readings.</p>}
        {children}
      </div>
    </dialog>,
    document.body,
  );
}
