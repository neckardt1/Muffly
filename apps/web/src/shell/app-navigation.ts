import { inMuffly } from "./muffly";
import { createContext, useContext, useLayoutEffect } from "react";
import { useLocation, useNavigate } from "react-router";
import { useSiteSession } from "./session";

// Back and Forward restore views in this document. A reload or a different owner starts at the landing page.
export function useAppView(home: string) {
  const location = useLocation();
  const navigate = useNavigate();
  const { user } = useSiteSession();
  // Native commands can open a specific existing view. Subsequent in-app
  // navigation removes the hint, so Back still restores the original view.
  const params = new URLSearchParams(location.search);
  const hint = inMuffly ? params.get("view") : null;
  const allowed = home === "today"
    ? /^(inbox|upcoming|completed|browse)$/
    : /^(browse|(guided|study)\/[a-f0-9-]{36})$/;
  const set = home === "home" ? params.get("set") : null;
  const initial = set && /^[a-f0-9-]{36}$/i.test(set) ? "set/" + set : hint && allowed.test(hint) ? hint : home;
  const entry = location.state?.appView;
  const view: string = user && entry?.owner === user.id && entry.document === performance.timeOrigin ? entry.name : initial;

  function choose(name: string) {
    const { pathname, search, hash } = location;
    if (inMuffly) params.delete("view");
    params.delete("set");
    void navigate({ pathname, search: params.toString(), hash }, {
      state: name === home ? null : { appView: { owner: user?.id, document: performance.timeOrigin, name } },
      replace: name === view,
    });
  }
  return [view, choose] as const;
}

export const AppHomeBusy = createContext<((busy: boolean) => void) | null>(null);

export function useAppHomeBusy(busy: boolean) {
  const setBusy = useContext(AppHomeBusy);
  useLayoutEffect(() => {
    if (!busy || !setBusy) return;
    setBusy(true);
    return () => setBusy(false);
  }, [busy, setBusy]);
}
