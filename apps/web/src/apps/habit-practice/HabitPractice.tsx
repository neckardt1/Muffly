import { inMuffly } from "../../shell/muffly";
import { useCallback, useEffect } from "react";
import { Navigate, useNavigate } from "react-router";
import { siteConfig, getSiteClient } from "../../shell/site-client";
import { GuideFooter, useDailyGuide } from "../../shell/daily-guide";
import { useSiteSession } from "../../shell/session";
import { App } from "./App";
import { StudyDesk, type DailyExits } from "./StudyDesk";
import { PracticeDeck } from "./PracticeDeck.tsx";
import { usePracticeToday } from "./practice-today";
import { makeRecallApi, type RecallApi } from "./recall-api.ts";
import touchIcon from "./habits-180.png?no-inline";
import "./styles.css";

let api: RecallApi | null = null;
try { api = siteConfig ? makeRecallApi(siteConfig) : null; } catch { /* Keep navigation available. */ }

function GuidedPractice({ day, daily }: { day: string; daily: DailyExits }) {
  const { user } = useSiteSession();
  const status = usePracticeToday(siteConfig, day);
  const navigate = useNavigate();
  const exit = daily.suite;
  if (status === "clear") return <Navigate to="/" replace />;
  if (status === "checking") return <section className="habit-practice"><p role="status">Checking practice…</p>
    <GuideFooter step={2} onClick={exit} /></section>;
  const legacy = <App api={api} onGuideExit={exit} />;
  if (!api || !user) return legacy;
  return <StudyDesk api={api} owner={user.id} legacy={legacy} daily={daily} guide={{home: () => { void navigate("/recall/", {replace:true}); }}}/>;
}

export default function HabitPractice() {
  const guide = useDailyGuide();
  const navigate = useNavigate();
  const suite = useCallback(() => { void navigate(inMuffly ? "/recall/" : "/", {replace:true}); }, [navigate]);
  const daily = {suite, async skip() {
    if (siteConfig && user) {
      const {error}=await getSiteClient(siteConfig).rpc("daily_practice_skip",{p_owner:user.id,p_day:guide.day});
      if (error) throw error;
    }
    if (!guide.dismiss()) throw new Error("Could not save today's skip.");
    suite();
  }};
  const { status, user } = useSiteSession();
  useEffect(() => {
    document.title = "Habit Practice";
    // Take ownership of the static entry's link, or add it on in-app navigation.
    const icon = document.head.querySelector<HTMLLinkElement>('link[rel="apple-touch-icon"]') ?? document.createElement("link");
    icon.rel = "apple-touch-icon";
    icon.sizes.value = "180x180";
    icon.href = touchIcon;
    document.head.append(icon);
    return () => {
      icon.remove();
      document.title = "Apps";
    };
  }, []);
  if (status === "signed-in" && user && guide.requestedDay !== null) {
    if (guide.requestedDay !== guide.day || !guide.planned) return <Navigate to="/" replace />;
    return <GuidedPractice daily={daily} key={user.id + guide.day} day={guide.day} />;
  }
  return <PracticeDeck api={api} daily={daily} />;
}
