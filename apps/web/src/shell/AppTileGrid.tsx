import type { ReactNode } from "react";
import { Link, useLocation } from "react-router";
import { type Tile, useRegistry } from "./registry";
import { apps } from "./apps.ts";

type AppId = (typeof apps)[number]["id"];

const artwork: Record<AppId, ReactNode> = {
  recall: null,
  nounly: <path d="M24 14Q15 9 6 12v24q9-3 18 2 9-5 18-2V12q-9-3-18 2v24" fill="none" stroke="#fff9ef" strokeWidth="3" strokeLinejoin="round" />,
  audiobooks: <path d="M8 27v-6a16 16 0 0 1 32 0v6M8 25h6v12H8zm26 0h6v12h-6zM21 21v10m6-14v18" fill="none" stroke="#fff9ef" strokeWidth="3.4" strokeLinecap="round" strokeLinejoin="round" />,
  sites: <>
    <rect x="6" y="9" width="36" height="29" rx="5" fill="#f4f4ff" />
    <path d="M6 17h36" stroke="#a7b8eb" strokeWidth="2" />
    <path d="M11 13h.1m3.6 0h.1m3.6 0h.1" stroke="#6877ad" strokeWidth="2" strokeLinecap="round" />
    <path d="M20 26v-2a4 4 0 0 1 8 0v2" fill="none" stroke="#425998" strokeWidth="2.6" />
    <rect x="17.5" y="25" width="13" height="9" rx="2.4" fill="#425998" />
    <circle cx="24" cy="29" r="1.3" fill="#f4f4ff" />
  </>,
  tasks: <>
    <rect x="9" y="6" width="30" height="36" rx="5" fill="#fff9eb" />
    <path d="m14 16 2 2 4-5m-6 12 2 2 4-5" fill="none" stroke="#b55134" strokeWidth="2.5" strokeLinecap="round" strokeLinejoin="round" />
    <circle cx="17" cy="34" r="2.1" fill="none" stroke="#c18a70" strokeWidth="1.8" />
    <path d="M24 16h9m-9 9h9m-9 9h6" stroke="#915139" strokeWidth="2.3" strokeLinecap="round" />
  </>
};

export function AppTileIcon({ app }: { app: Tile }) {
  const icon = app.revision ? null : artwork[app.id as AppId];
  return <span className={"app-tile-icon " + (app.revision ? "custom" : app.id)} aria-hidden="true">
    {app.revision && <b>{Array.from(app.name.trim())[0]}</b>}
    {icon && <svg viewBox="0 0 48 48">{icon}</svg>}
  </span>;
}

export function AppTileGrid({ onSelect }: { onSelect?: () => void }) {
  const { tiles, standardEntry } = useRegistry();
  const location = useLocation();
  const group = (items: Tile[]) => <div className="app-tile-grid">
    {items.map(app => <Link key={app.id} className="app-tile" to={app.path} onClick={onSelect}
      aria-current={(app.revision ? location.pathname + location.search === app.path
        : location.pathname.split("/")[1] === app.id) ? "page" : undefined}>
      <AppTileIcon app={app}/>
      {!!app.badge && <sup className="app-badge">{app.badge > 99 ? "99+" : app.badge}</sup>}
      <span>{app.name}</span>
    </Link>)}
  </div>;
  const primary = tiles.filter(tile => tile.tier === "primary");
  const more = tiles.filter(tile => tile.tier === "secondary");
  const fallback = tiles.filter(tile => tile.tier === "fallback");
  return <>
    {!!primary.length && group(primary)}
    {!!more.length && <><h2 className="other-tools">More</h2>{group(more)}</>}
    {!!fallback.length && <><h2 className="other-tools">Other tools</h2>{group(fallback)}</>}
    {standardEntry && <Link className="all-apps-link" to="/" state={standardEntry} onClick={onSelect}>Standard Home</Link>}
  </>;
}
