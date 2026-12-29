import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { Link, useLocation } from "react-router";
import { apps } from "./apps";
import { inMuffly } from "./muffly";
import { useSiteSession } from "./session";
import { getSiteClient, siteConfig } from "./site-client";
import { retryChoices } from "./photo-choices";

export type Tile = {
  id: string; name: string; path: string; badge: number; revision?: string; ready?: string;
  tier: "primary" | "secondary" | "link" | "fallback";
};
type Notice = { id: string; title: string; body: string; target: string | null; at: string; alert: boolean };
type Registry = { tiles: Tile[]; home: Tile | null; notices: Notice[] };
const defaults: Tile[] = apps.map(app => ({ ...app, badge: 0, tier: "primary" }));
const fallback: Registry = { tiles: defaults, home: null, notices: [] };
type Cover = "apps" | "hidden" | null;
const context = createContext({ ...fallback, standardEntry: null as {standardHome: string} | null, onStandard: false, cover: null as Cover,
  count: 0, change: 0, loading: false, refresh: () => {}, read: (_id: string) => {} });
export const useRegistry = () => useContext(context);
const host = inMuffly ? window as Window & {mufflyCovered?: boolean} : null;
export const nativeCovered = () => !!host?.mufflyCovered;
const slug = /^[a-z][a-z0-9-]{0,62}$/;
export const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;

export class Offline extends Error {}

export async function readRegistry(owner: string): Promise<Registry> {
  const { data, error, status } = await getSiteClient(siteConfig!).rpc("muffly_shell", { p_owner: owner });
  if (error && (!status || status >= 500)) throw new Offline();
  if (error || !data || typeof data !== "object" || Array.isArray(data)
      || !Array.isArray(data.apps) || !Array.isArray(data.notifications)) throw Error("Apps unavailable");
  const tiles: Tile[] = [];
  for (const row of data.apps) {
    if (!row || typeof row !== "object" || Array.isArray(row)
      || typeof row.id !== "string" || !slug.test(row.id) || typeof row.title !== "string") continue;
    const base = defaults.find(app => app.id === row.id);
    // Keep direct destinations in the registry without advertising them in Apps.
    const tier = row.tier === "link" || row.tier === "secondary" ? row.tier : "primary";
    const badge = tier !== "link" && typeof row.badge === "number" && row.badge > 0 ? row.badge : 0;
    if (row.builtin === true) {
      if (base) tiles.push({ ...base, name: row.title, badge, tier });
    } else if (row.builtin === false && !base && typeof row.revision === "string" && uuid.test(row.revision)) {
      const ready = row.id === data.home && typeof row.ready === "string" && uuid.test(row.ready) ? row.ready : undefined;
      tiles.push({ id: row.id, name: row.title, path: "/experience/?id=" + row.id, badge, tier, revision: row.revision, ready });
    }
  }
  // The full task list and other built-ins stay reachable even if the registry is incomplete.
  for (const app of defaults) if (!tiles.some(tile => tile.id === app.id)) tiles.push({...app, tier: "fallback"});
  const home = tiles.find(tile => tile.revision && tile.id === data.home) ?? null;
  return { tiles, home, notices: data.notifications as Notice[] };
}

export function RegistryProvider({children}: {children: ReactNode}) {
  const {user, isCurrent} = useSiteSession();
  const owner = user?.id;
  const location = useLocation();
  const enabled = !!(siteConfig && owner && (!inMuffly || location.pathname.startsWith("/experience")));
  const entry = ["/", "/index.html", "/apps", "/apps/", "/experience", "/experience/"].includes(location.pathname)
    ? location.key : "";
  const [snapshot, set] = useState<{ identity: typeof isCurrent; registry: Registry; change: number }>();
  const [cover, setCover] = useState<Cover>(() => nativeCovered() ? "hidden" : null);
  const change = useRef(0);
  const sequence = useRef(0);
  const refresh = useCallback(() => {
    if (!enabled || !owner || !isCurrent() || nativeCovered()) return;
    const request = ++sequence.current;
    const current = () => isCurrent() && request === sequence.current && !nativeCovered();
    const publish = (registry: Registry) => {
      if (!current()) return;
      set({ identity: isCurrent, registry, change: change.current });
    };
    void readRegistry(owner).then(publish, error => {
      if (current()) {
        set(prev => error instanceof Offline && prev?.identity === isCurrent ? prev : { identity: isCurrent, registry: fallback, change: 0 });
      }
    });
  }, [enabled, owner, isCurrent]);

  // A revision can remain the same while feedback or receipts change. Notify
  // the mounted frame after successful reconciliation, never on its own RPCs.
  const reconcile = useCallback(() => {
    change.current++;
    refresh();
  }, [refresh]);

  useEffect(() => {
    if (!enabled || !owner) return;
    const onCover = (event: Event) => {
      if (host) host.mufflyCovered = true;
      sequence.current++;
      setCover(event instanceof CustomEvent && event.detail === "apps" ? "apps" : "hidden");
    };
    const resume = (event?: Event) => {
      if (host && event?.type === "mufflyresume") host.mufflyCovered = false;
      if (!isCurrent() || nativeCovered()) return;
      if (host) setCover(null); // The draft stays usable while the registry refreshes.
      if (document.hidden && event?.type !== "mufflyresume") return;
      if (event) reconcile();
      else refresh();
      if (!inMuffly) void retryChoices(owner, isCurrent);
    };
    resume();
    window.addEventListener("online", resume);
    window.addEventListener("focus", resume);
    host?.addEventListener("mufflycover", onCover);
    host?.addEventListener("mufflyresume", resume);
    document.addEventListener("visibilitychange", resume);
    return () => {
      sequence.current++;
      window.removeEventListener("online", resume);
      window.removeEventListener("focus", resume);
      host?.removeEventListener("mufflycover", onCover);
      host?.removeEventListener("mufflyresume", resume);
      document.removeEventListener("visibilitychange", resume);
    };
  }, [enabled, owner, isCurrent, refresh, reconcile, entry]);

  useEffect(() => {
    if (!enabled || !owner || !uuid.test(owner)) return;
    const client = getSiteClient(siteConfig!);
    let active = true, connected = false;
    let channel: ReturnType<typeof client.channel> | undefined;
    const visible = () => active && isCurrent() && !document.hidden;
    // The private broadcast is an invalidation only. Always load data through
    // the authenticated owner-scoped RPC, including after a reconnect.
    void client.realtime.setAuth().then(() => {
      if (!active || !isCurrent()) return;
      channel = client.channel("muffly:" + owner.toLowerCase(), {config: {private: true}});
      channel.on("broadcast", {event: "changed"}, () => {
        if (visible()) reconcile();
      }).subscribe(status => {
        connected = status === "SUBSCRIBED";
        if (connected && visible()) reconcile();
      });
    }).catch(() => { /* Refresh below if Realtime is unavailable. */ });
    const timer = window.setInterval(() => { if (!connected && visible()) reconcile(); }, 60_000);
    return () => {
      active = false;
      clearInterval(timer);
      if (channel) void client.removeChannel(channel);
    };
  }, [enabled, owner, isCurrent, reconcile]);

  const current = enabled && snapshot?.identity === isCurrent ? snapshot : undefined;
  const registry = current?.registry;
  // History may outlive both the signed-in session and its published Home.
  const standardEntry = useMemo(() => registry?.home ? {standardHome: crypto.randomUUID()} : null,
    [isCurrent, registry?.home?.id]);
  const onStandard = !!standardEntry && location.state?.standardHome === standardEntry.standardHome;
  const [now, tick] = useState(Date.now);
  const due = (registry?.notices ?? []).filter(n => Date.parse(n.at) <= Date.now());
  useEffect(() => {
    if (!registry || inMuffly) return;
    const next = Math.min(...registry.notices.map(n => Date.parse(n.at)).filter(at => at > Date.now()));
    if (Number.isFinite(next)) {
      const timer = window.setTimeout(() => tick(Date.now()), next - Date.now() + 1);
      return () => clearTimeout(timer);
    }
  }, [registry, now]);
  const count = due.length + (registry?.tiles.reduce((n, app) => n + app.badge, 0) ?? 0);
  useEffect(() => {
    if (inMuffly) return;
    if (count) void navigator.setAppBadge?.(count).catch(() => {});
    else void navigator.clearAppBadge?.().catch(() => {});
  }, [count]);

  const read = useCallback((id: string) => {
    if (!owner || !siteConfig || !isCurrent()) return;
    void getSiteClient(siteConfig).rpc("muffly_read", {p_owner: owner, p_id: id}).then(({error}) => {
      if (!error && isCurrent()) refresh();
    });
  }, [owner, isCurrent, refresh]);
  return <context.Provider value={{ ...(registry ?? fallback), notices: due, count, change: current?.change ?? 0,
    loading: enabled && !registry, standardEntry, onStandard, cover, refresh, read }}>
    {children}
  </context.Provider>;
}

export function Notices({alert = false}: {alert?: boolean}) {
  const {notices, tiles, read} = useRegistry();
  const visible = alert ? notices.filter(n => n.alert).slice(-1) : notices;
  if (!visible.length) return null;
  return <section className={alert ? "app-notices app-alert" : "app-notices"}
    role={alert ? "status" : undefined} aria-label="Notifications">
    {visible.map(n => {
      const path = tiles.find(tile => tile.id === n.target)?.path
        ?? (n.target === "alarm" || n.target === "photos" ? "/" + n.target + "/" : "/");
      return <div key={n.id}>
        <Link to={path} onClick={() => read(n.id)}><strong>{n.title}</strong>{n.body && <small>{n.body}</small>}</Link>
        <button type="button" aria-label={"Mark read: " + n.title} onClick={() => read(n.id)}>✓</button>
      </div>;
    })}
  </section>;
}
