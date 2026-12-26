import { useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { Link, useLocation, useNavigate } from "react-router";
import { AccountSignIn } from "./AccountSignIn";
import { broker, documentFor, readScreen, type Screen } from "./experience-bridge";
import { inMuffly } from "./muffly";
import { useRegistry, type Tile } from "./registry";
import { useSiteSession } from "./session";

function InteractiveFrame({ owner, screen, title }: {owner: string; screen: Screen; title: string}) {
  const frame = useRef<HTMLIFrameElement>(null);
  const {isCurrent} = useSiteSession();
  const {refresh, change} = useRegistry();
  const previous = useRef(change);
  const navigate = useNavigate();
  const [nonce] = useState(() => crypto.randomUUID());
  const source = useMemo(() => documentFor(screen.html, nonce), [screen.html, nonce]);

  useEffect(() => {
    if (change !== previous.current && isCurrent()) {
      frame.current?.contentWindow?.postMessage({mufflyChange: nonce}, "*");
    }
    previous.current = change;
  }, [change, isCurrent, nonce]);

  useLayoutEffect(() => {
    let active = true;
    const current = () => active && isCurrent() && !!frame.current?.isConnected;
    const handle = broker(owner, screen, current, refresh, navigate);
    const receive = (event: MessageEvent) => void handle(event, frame.current?.contentWindow ?? null, nonce);
    window.addEventListener("message", receive);
    return () => { active = false; window.removeEventListener("message", receive); };
  }, [owner, screen, isCurrent, refresh, navigate, nonce]);

  return <iframe ref={frame} className={"experience" + (inMuffly ? " native" : "")} title={title}
    sandbox="allow-scripts" referrerPolicy="no-referrer" srcDoc={source} />;
}

function Published({owner, tile, fallback}: {owner: string; tile: Tile; fallback?: ReactNode}) {
  const [screen, set] = useState<Screen | null>();
  const [attempt, retry] = useState(0);
  const {isCurrent} = useSiteSession();
  const {refresh} = useRegistry();
  useEffect(() => {
    let active = true;
    void readScreen(owner, tile).then(result => {
      if (active && isCurrent()) set(result);
    }, () => {
      if (active && isCurrent()) set(null);
    });
    return () => { active = false; };
  }, [owner, tile.id, tile.revision, isCurrent, attempt]);
  if (screen) return <InteractiveFrame owner={owner} screen={screen} title={tile.name} />;
  if (screen === undefined) return <p className="launcher" role="status">Opening {tile.name}…</p>;
  return <><section className="launcher" role="alert">
    <p>Couldn’t open {tile.name}.</p>
    <button type="button" onClick={() => {set(undefined); retry(n => n + 1); refresh();}}>Retry</button>
    {!inMuffly && <> · <Link to="/apps/">All apps</Link></>}
  </section>{fallback}</>;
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
  if (!tile || window.top !== window) return homeFallback ?? <section className="launcher">
    <h1>Screen unavailable</h1>
    <p>This screen isn’t available for this account.</p>
    <button type="button" onClick={refresh}>Retry</button>
    {!inMuffly && <> · <Link to="/apps/">All apps</Link></>}
  </section>;
  // Replace the browsing context itself. A srcdoc edit can retain WindowProxy.
  return <Published key={[identity, user.id, tile.id, tile.revision].join(":")}
    owner={user.id} tile={tile} fallback={homeFallback} />;
}
