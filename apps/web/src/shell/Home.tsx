import { Link, useLocation } from "react-router";
import { Experience } from "./Experience";
import { useSiteSession } from "./session";
import { actionPath, useDailyHome, type DailyAction, type TaskRef } from "./daily-home";
import "./home.css";

function DailyHome() {
  const state=useDailyHome();
  const plan=state.plan;
  const disabled=state.busy || state.stale;
  const ready=plan?.actions.filter(a=>a.status==="ready")??[];
  const selectedTasks=new Set(ready.filter(a=>a.kind==="task").map(a=>a.target));
  const urgent=plan?.urgent_tasks.filter(t=>!selectedTasks.has(t.id))??[];
  const urgentIds=new Set(urgent.map(t=>t.id));
  const fallback=plan?.state==="unprepared" ? plan.fallback_tasks.filter(t=>!urgentIds.has(t.id)).slice(0,3) : [];
  function task(t:TaskRef) {
    return <li key={t.id} className="daily-action">
      <button className="daily-check" aria-label={"Complete "+t.title} disabled={disabled} onClick={()=>state.complete(t)}>✓</button>
      <Link to={"/tasks/?edit="+t.id}>{t.title}{t.deadline_date && <small>Due {t.deadline_date}</small>}</Link>
    </li>;
  }
  function action(a:DailyAction) {
    return <li key={a.id} className="daily-action">
      {a.kind==="task" && <button className="daily-check" aria-label={"Complete "+a.title} disabled={disabled}
        onClick={()=>state.complete({id:a.target,version:a.version})}>✓</button>}
      <Link to={actionPath(a)}>{a.title}{a.context && <small>{a.context}</small>}
        {a.kind==="practice" && a.total!=null && <small>{a.answered??0} / {a.total} studied</small>}</Link>
      <details className="daily-actions-menu"><summary aria-label={"Options for "+a.title}>⋯</summary><div>
        {a.kind==="practice" && <button disabled={disabled} onClick={state.skip}>Skip practice today</button>}
        <button disabled={disabled} onClick={()=>state.feedback(a,"later")}>Later</button>
        <button disabled={disabled} onClick={()=>state.feedback(a,"not_useful")}>Not useful</button>
        {(a.kind==="site"||a.kind==="book")&&<button disabled={disabled} onClick={()=>state.feedback(a,"done")}>Done</button>}
      </div></details>
    </li>;
  }
  return <section className="daily-home" aria-labelledby="home-title">
    <header className="daily-heading"><h1 id="home-title">Today</h1>
      <button onClick={state.retry} disabled={state.busy} aria-label="Refresh today">↻</button></header>
    {state.stale && <p className="daily-status" role="status">Last known plan · offline</p>}
    {state.failed && <p className="daily-status" role="alert">{plan?"Couldn’t refresh.":"Couldn’t load today’s plan."} <button onClick={state.retry}>Retry</button></p>}
    {state.mutationError && <p className="daily-status" role="alert">{state.mutationError}</p>}
    {!plan && !state.failed && <p role="status">Loading today…</p>}
    {plan?.state==="quiet" && <p className="daily-status">A quiet day.</p>}
    {plan?.state==="prepared" && <>{ready.length ? <ul className="daily-list">{ready.map(action)}</ul>
      : <p className="daily-status">No picks left for today.</p>}</>}
    {plan?.state==="unprepared" && <>
      <p className="daily-status">No plan prepared yet.</p>
      {fallback.length>0 && <section><h2>Pinned</h2><ul className="daily-list">{fallback.map(task)}</ul></section>}
      {["start","resume"].includes(plan.practice.status) && <div className="daily-practice">
        <Link to={plan.practice.round_id ? "/recall/?set="+plan.practice.round_id : "/recall/"}>
          {plan.practice.status==="resume"?"Resume practice":"Habit practice"}
          {plan.practice.total!=null&&<small>{plan.practice.answered??0} / {plan.practice.total}</small>}</Link>
        <button disabled={disabled} onClick={state.skip}>Skip today</button>
      </div>}
    </>}
    {urgent.length>0 && <section aria-label="Deadlines"><h2>Deadlines</h2><ul className="daily-list">{urgent.map(task)}</ul></section>}
    {state.canUndo && <button className="daily-status" disabled={disabled} onClick={state.undoLast}>Undo last change</button>}
    <nav className="daily-nav" aria-label="Open apps"><Link to="/tasks/">All tasks</Link><Link to="/recall/">Habits</Link><Link to="/apps/">All apps</Link></nav>
  </section>;
}

export function Home() {
  const session=useSiteSession();
  const standard = useLocation().state?.standardHome;
  if (session.status !== "signed-in" || !session.user) return <section className="launcher">
    <h1 className="visually-hidden">Home</h1><Link className="home-directory-link" to="/apps/">All apps</Link>
  </section>;
  const daily = <DailyHome key={session.user.id}/>;
  return standard ? daily : <Experience homeFallback={daily}/>;
}
