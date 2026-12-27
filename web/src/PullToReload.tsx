import { useEffect, useState } from "react";
import { Icon } from "./ui";

const threshold = 64;
const labels = {
  pulling: "Pull to reload",
  ready: "Release to reload",
  loading: "Reloading…",
  failed: "Tally did not answer. Try again.",
};

/** Pulling the page down reloads it, because a home-screen app on iOS has no other way to. */
export function PullToReload() {
  const [distance, setDistance] = useState(0);
  const [phase, setPhase] = useState<"idle" | "loading" | "failed">("idle");
  useEffect(() => {
    let start: { x: number; y: number } | undefined;
    let pulled = 0;
    let loading = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const begin = (event: TouchEvent) => {
      if (start) return cancel();
      if (
        loading ||
        window.scrollY > 0 ||
        event.touches.length !== 1 ||
        document.querySelector("dialog[open]") ||
        (event.target as Element).closest(".grip")
      )
        return;
      clearTimeout(timer);
      setPhase("idle");
      start = { x: event.touches[0].clientX, y: event.touches[0].clientY };
    };
    const move = (event: TouchEvent) => {
      if (!start) return;
      const x = event.touches[0].clientX - start.x;
      const y = event.touches[0].clientY - start.y;
      if (event.touches.length !== 1 || Math.abs(x) > Math.abs(y)) return cancel();
      if (y > 0) event.preventDefault();
      pulled = Math.min(96, Math.max(0, y * 0.5));
      setDistance(pulled);
    };
    const cancel = () => {
      start = undefined;
      pulled = 0;
      setDistance(0);
    };
    const end = async () => {
      if (!start) return;
      const reload = pulled >= threshold;
      cancel();
      if (!reload) return;
      loading = true;
      setPhase("loading");
      // Reloading without an answer would leave a home-screen app on an error page it can't leave.
      const answered = await fetch("/", { cache: "no-store", signal: AbortSignal.timeout(8000) }).then(
        (response) => response.ok,
        () => false,
      );
      if (answered) return location.reload();
      loading = false;
      setPhase("failed");
      timer = setTimeout(() => setPhase("idle"), 4000);
    };
    document.addEventListener("touchstart", begin, { passive: true });
    document.addEventListener("touchmove", move, { passive: false });
    document.addEventListener("touchend", end);
    document.addEventListener("touchcancel", cancel);
    return () => {
      document.removeEventListener("touchstart", begin);
      document.removeEventListener("touchmove", move);
      document.removeEventListener("touchend", end);
      document.removeEventListener("touchcancel", cancel);
      clearTimeout(timer);
    };
  }, []);
  if (!distance && phase === "idle") return null;
  const state = phase !== "idle" ? phase : distance >= threshold ? "ready" : "pulling";
  return (
    <div
      className="pull"
      role="status"
      data-state={state}
      style={{ transform: `translateY(${phase === "idle" ? Math.min(distance, 48) : 48}px)` }}
    >
      <Icon name={state === "loading" ? "refresh" : state === "failed" ? "alert" : "down"} size={16} />
      {labels[state]}
    </div>
  );
}
