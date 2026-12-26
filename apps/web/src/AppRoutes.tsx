import { lazy, Suspense, type ReactNode } from "react";
import { Link, Route, Routes } from "react-router";
import { SharingSettings } from "./apps/sites/SharingSettings";
import { Sites } from "./apps/sites/Sites.tsx";
import { Nounly } from "./apps/nounly/Nounly";
import { Launcher } from "./shell/Launcher.tsx";
import { Experience } from "./shell/Experience";
import { Home } from "./shell/Home.tsx";

const Audiobooks = lazy(() => import("./apps/audiobooks/Audiobooks"));
const Tasks = lazy(() => import("./apps/tasks/Tasks.tsx"));

function NativeOnly({title}: {title: string}) {
  return <section className="launcher">
    <h1>{title}</h1>
    <p>Open Muffly on your iPhone to use this feature.</p>
    <Link to="/apps/">All apps</Link>
  </section>;
}

export function AppRoutes({ practice, profile }: { practice: ReactNode; profile: ReactNode }) {
  return <Routes>
    <Route path="/index.html?" element={<Home />} />
    <Route path="/experience/index.html?" element={<Experience />} />
    <Route path="/apps/index.html?" element={<Launcher />} />
    <Route path="/recall/index.html?" element={practice} />
    <Route path="/audiobooks/index.html?" element={<Suspense fallback={<p role="status">Loading Audiobooks…</p>}><Audiobooks /></Suspense>} />
    <Route path="/nounly/index.html?" element={<Nounly />} />
    <Route path="/sites/nounly-practice-v3" element={<Nounly />} />
    <Route path="/tasks/index.html?" element={<Suspense fallback={<p role="status">Loading Tasks…</p>}><Tasks /></Suspense>} />
    <Route path="/photos/*" element={<NativeOnly title="Photos" />} />
    <Route path="/alarm/index.html?" element={<NativeOnly title="Alarm" />} />
    <Route path="/profile" element={profile} />
    <Route path="/settings/sharing" element={<SharingSettings />} />
    <Route path="/sites" element={<Sites />} />
    <Route path="/sites/:slug/*" element={<Sites />} />
    <Route path="*" element={<section className="launcher"><h1>Page not found</h1><Link to="/apps/">All apps</Link></section>} />
  </Routes>;
}
