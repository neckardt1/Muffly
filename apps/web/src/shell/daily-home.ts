import { useEffect, useState } from "react";
import { pacificDate } from "../apps/tasks/model";
import { getSiteClient, siteConfig } from "./site-client";
import { useSiteSession } from "./session";

export type DailyAction = {
  id: string; kind: "task" | "practice" | "site" | "book"; target: string;
  title: string; context: string | null; status: "ready" | "done" | "later" | "not_useful";
  answered?: number | null; total?: number | null; version?: number | null;
};
export type TaskRef = { id: string; title: string; deadline_date: string | null; version: number };
export type DailyPlan = {
  day: string; state: "unprepared" | "quiet" | "prepared"; updated_at: string | null;
  actions: DailyAction[]; urgent_tasks: TaskRef[]; fallback_tasks: TaskRef[];
  practice: { status: "start" | "resume" | "done" | "skipped" | "empty";
    round_id: string | null; answered?: number | null; total?: number | null };
};
export function actionPath(action: DailyAction) {
  switch (action.kind) {
    case "task": return "/tasks/?edit=" + encodeURIComponent(action.target);
    case "practice": return "/recall/?set=" + encodeURIComponent(action.target);
    case "book": return "/audiobooks/?book=" + encodeURIComponent(action.target);
    case "site": return "/sites/" + encodeURIComponent(action.target);
  }
}
export function isPlan(value: unknown): value is DailyPlan {
  if (!value || typeof value !== "object") return false;
  const x = value as DailyPlan;
  return /^\d{4}-\d{2}-\d{2}$/.test(x.day) && ["prepared","quiet","unprepared"].includes(x.state)
    && Array.isArray(x.actions) && Array.isArray(x.urgent_tasks) && Array.isArray(x.fallback_tasks)
    && !!x.practice;
}

export function useDailyHome() {
  const { user, isCurrent } = useSiteSession();
  const owner = user?.id;
  const scope = owner && siteConfig ? 'daily.home.' + siteConfig.url + '.' + owner : null;
  const [snapshot,setSnapshot] = useState<{scope:string; plan:DailyPlan; stale:boolean}>();
  const [failure,setFailure] = useState<string | null>(null);
  const [busy,setBusy] = useState(false);
  const [mutationError,setMutationError] = useState<string|null>(null);
  const [undo,setUndo] = useState<{kind:"task" | "feedback"; id:string; day:string; scope:string}>();
  const [generation,refresh] = useState(0);
  useEffect(() => {
    if (!scope || !owner || !siteConfig) return;
    const client = getSiteClient(siteConfig);
    let active = true;
    let request: AbortController | undefined;
    const today = () => pacificDate(new Date());
    try {
      const stored: unknown = JSON.parse(localStorage.getItem(scope) ?? 'null');
      if (isPlan(stored) && stored.day === today()) setSnapshot({scope,plan:stored,stale:true});
    } catch {/* Best effort cache only. */}
    const load = () => {
      request?.abort();
      request = new AbortController();
      const signal = request.signal;
      const current = () => active && !signal.aborted && isCurrent();
      void client.rpc("daily_home",{p_owner:owner}).abortSignal(signal).then(({data,error}) => {
        if (!current()) return;
        request=undefined;
        if (!error && isPlan(data)) {
          setSnapshot({scope,plan:data,stale:false}); setFailure(null);
          try {localStorage.setItem(scope,JSON.stringify(data));} catch {/* optional */}
        } else {
          if (["42501","PGRST301","PGRST303"].includes(error?.code ?? "")) {
            setSnapshot(prev=>prev?.scope===scope?undefined:prev);
            try {localStorage.removeItem(scope);} catch {/* optional */}
          } else setSnapshot(prev=>prev?.scope===scope?{...prev,stale:true}:prev);
          setFailure(scope);
        }
      }, () => {
        if (!current()) return;
        request=undefined;
        setSnapshot(prev=>prev?.scope===scope?{...prev,stale:true}:prev);
        setFailure(scope);
      });
    };
    const onVisible = () => { if (!document.hidden && !request) load(); };
    load();
    const timer=window.setInterval(onVisible,60_000);
    window.addEventListener("focus",onVisible);
    window.addEventListener("online",onVisible);
    document.addEventListener("visibilitychange",onVisible);
    return () => { active=false; request?.abort(); clearInterval(timer);
      window.removeEventListener("focus",onVisible);window.removeEventListener("online",onVisible);
      document.removeEventListener("visibilitychange",onVisible); };
  },[scope,owner,isCurrent,generation]);
  const current = snapshot?.scope===scope && snapshot.plan.day===pacificDate(new Date()) ? snapshot : undefined;
  async function write(operation:PromiseLike<{error:unknown; data?:unknown}>, onSuccess?: (data:unknown)=>void) {
    if (!owner || !siteConfig || !scope || busy || !current || current.stale || !isCurrent()) return;
    setBusy(true);setMutationError(null);
    try {
      const {error,data}=await operation;
      if (error) throw error;
      if (isCurrent()) onSuccess?.(data);
    } catch { if (isCurrent()) setMutationError("Couldn’t confirm this change. Refresh to check it."); }
    finally {setBusy(false);refresh(g=>g+1);}
  }
  function feedback(action:DailyAction,value:"later"|"not_useful"|"done"|"reset") {
    if (!siteConfig || !owner || !scope || !current || current.stale || busy) return;
    void write(getSiteClient(siteConfig).rpc("daily_action_feedback",{p_owner:owner,p_day:current.plan.day,p_id:action.id,p_feedback:value}),
      () => setUndo({kind:"feedback",id:action.id,day:current.plan.day,scope}));
  }
  function complete(task:{id:string;version?:number|null}) {
    if (!siteConfig || !owner || !scope || !current || current.stale || busy || !task.version) return;
    void write(getSiteClient(siteConfig).rpc("tasks_change",{p_actor:owner,p_task:task.id,p_version:task.version,p_action:"completed"}),
      receipt=>{if(typeof receipt==="string")setUndo({kind:"task",id:receipt,day:current.plan.day,scope});});
  }
  function skip() {
    if (!siteConfig || !owner || !current || busy || current.stale) return;
    void write(getSiteClient(siteConfig).rpc("daily_practice_skip",{p_owner:owner,p_day:current.plan.day}));
  }
  function undoLast() {
    if (!siteConfig || !owner || !current || busy || current.stale || undo?.scope!==scope || undo?.day!==current.plan.day) return;
    const client=getSiteClient(siteConfig);
    void write(undo.kind==="task" ? client.rpc("tasks_undo",{p_actor:owner,p_event:undo.id})
      : client.rpc("daily_action_feedback",{p_owner:owner,p_day:undo.day,p_id:undo.id,p_feedback:"reset"}),()=>setUndo(undefined));
  }
  return {plan:current?.plan,stale:current?.stale??false,failed:failure===scope,busy,mutationError,
    canUndo:undo?.scope===scope && undo?.day===current?.plan.day,
    feedback,complete,skip,undoLast,retry:()=>refresh(g=>g+1)};
}
