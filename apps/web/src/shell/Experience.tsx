import { Activity, useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { Link, useLocation, useNavigate } from "react-router";
import { AccountSignIn } from "./AccountSignIn";
import { broker, documentFor, readScreen, type Screen } from "./experience-bridge";
import { inMuffly } from "./muffly";
import { nativeCovered, useRegistry, type Tile } from "./registry";
import { useSiteSession } from "./session";

function InteractiveFrame({ owner, screen, title, inactive, ready }: {owner: string; screen: Screen; title: string; inactive: boolean; ready?: string}) {
  const frame = useRef<HTMLIFrameElement>(null);
  const {isCurrent} = useSiteSession();
  const {refresh, change, read, cover} = useRegistry();
  const [loaded, setLoaded] = useState(false);
  const previous = useRef(change);
  const navigate = useNavigate();
  const [nonce] = useState(() => crypto.randomUUID());
  const source = useMemo(() => documentFor(screen.html, nonce), [screen.html, nonce]);

  // Reading the registry, preloading the frame or keeping a hidden draft
  // alive must never acknowledge today's Home. Retry on foreground/reconnect.
  useEffect(() => {
    if (!ready || !loaded || inactive) return;
    const paint = requestAnimationFrame(() => {
      if (isCurrent() && !document.hidden && !nativeCovered() && frame.current?.getClientRects().length) read(ready);
    });
    return () => cancelAnimationFrame(paint);
  }, [ready, loaded, inactive, change, isCurrent, read]);

  useEffect(() => {
    if (inactive || nativeCovered()) return;
    if (change !== previous.current && isCurrent()) {
      frame.current?.contentWindow?.postMessage({mufflyChange: nonce}, "*");
    }
    previous.current = change;
  }, [change, isCurrent, nonce, inactive]);

  useLayoutEffect(() => {
    let active = true;
    const current = () => active && isCurrent() && !nativeCovered() && !!frame.current?.isConnected && !frame.current.hidden;
    const handle = broker(owner, screen, current, refresh, navigate);
    const receive = (event: MessageEvent) => void handle(event, frame.current?.contentWindow ?? null, nonce);
    window.addEventListener("message", receive);
    return () => { active = false; window.removeEventListener("message", receive); };
  }, [owner, screen, isCurrent, refresh, navigate, nonce]);

  // Apps covers the page without removing its layout. WebKit resets scroll on display:none.
  return <iframe ref={frame} onLoad={() => setLoaded(true)} inert={inactive} hidden={inactive && cover !== "apps"}
    className={"experience" + (inMuffly ? " native" : "")} title={title}
    sandbox="allow-scripts" referrerPolicy="no-referrer" srcDoc={source} />;
}

function Published({owner, tile, fallback}: {owner: string; tile?: Tile | null; fallback?: ReactNode}) {
  const [loaded, set] = useState<{publication: string; change: number; screen: Screen | null}>();
  const {isCurrent} = useSiteSession();
  const {refresh, onStandard, cover, change} = useRegistry();
  const inactive = cover !== null || (!!fallback && onStandard);
  const publication = tile ? tile.id + ":" + tile.revision : "";
  const screen = loaded?.publication === publication
    && !(inMuffly && loaded.screen === null && loaded.change !== change) ? loaded.screen : undefined;
  useEffect(() => {
    if (!tile || inactive || nativeCovered() || screen !== undefined) return;
    let active = true;
    function finish(screen: Screen | null) {
      if (active && isCurrent() && !nativeCovered()) set({publication, change, screen});
    }
    void readScreen(owner, tile).then(finish, () => finish(null));
    return () => { active = false; };
  }, [owner, publication, isCurrent, inactive, screen, change]);
  // Only the authored document belongs to a revision. Standard Home keeps its own Undo.
  return <>
    {tile && screen && <InteractiveFrame key={publication} owner={owner} screen={screen} title={tile.name} inactive={inactive} ready={tile.ready}/>}
    {tile && !inactive && screen === undefined && <p className="launcher" role="status">Opening {tile.name}…</p>}
    {tile && !inactive && screen === null && <section className="launcher" role="alert">
      <p>Couldn’t open {tile.name}.</p>
      <button type="button" onClick={() => {set(undefined); refresh();}}>Retry</button>
      {!inMuffly && <> · <Link to="/apps/">All apps</Link></>}
    </section>}
    {fallback && <Activity mode={!tile || onStandard || screen === null ? "visible" : "hidden"}>{fallback}</Activity>}
  </>;
}

export function Experience({ homeFallback }: {homeFallback?: ReactNode}) {
  const {status, user, isCurrent} = useSiteSession();
  const {tiles, home, loading, refresh} = useRegistry();
  const location = useLocation();
  const identity = useMemo(() => crypto.randomUUID(), [isCurrent]);
  if (status === "loading" || loading) return <p className="launcher" role="status">Loading…</p>;
  if (status !== "signed-in" || !user) return <section className="launcher">
    {status === "signed-out" ? <AccountSignIn/> : <p>Account unavailable</p>}
  </section>;
  const params = new URLSearchParams(location.search);
  const tile = homeFallback ? home : tiles.find(app =>
    app.revision && params.size === 1 && params.get("id") === app.id && !location.hash);
  if ((!tile && !homeFallback) || window.top !== window) return homeFallback ?? <section className="launcher">
    <h1>Screen unavailable</h1>
    <p>This screen isn’t available for this account.</p>
    <button type="button" onClick={refresh}>Retry</button>
    {!inMuffly && <> · <Link to="/apps/">All apps</Link></>}
  </section>;
  return <Published key={identity} owner={user.id} tile={tile} fallback={homeFallback} />;
}
