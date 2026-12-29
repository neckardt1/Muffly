import { useCallback, useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { useLocation } from "react-router";
import type { CompletedTask, Task, TaskFields, TaskList, TaskSnapshot, TasksAdapter } from "./contract";
import { taskTimeZone } from "./contract";
import { useAppHomeBusy, useAppView } from "../../shell/app-navigation";
import { gateOpen, inboxTasks, pacificDate, todaySections, upcomingSections } from "./model";
import { TaskCalendar, dateLabel } from "./TaskCalendar";
import { TaskEditor, TasksDialog, listName, type FormDraft, type SaveResult } from "./TaskEditor";
import { CompletedTasks, TaskHistory } from "./TaskActivity";
import { TaskToast, type UndoToast } from "./TaskToast";
import { TaskRow } from "./TaskRow";
import { TaskIcon } from "./icons";
import "./tasks.css";

type Panel = { kind: "create"; listId: string; requestId: string } | { kind: "edit"; task: Task }
  | { kind: "history"; task: CompletedTask } | { kind: "date"; task: Task; keyboard: boolean };
type Notice = { text: string; error?: boolean };
type Change = (snapshot: TaskSnapshot) => TaskSnapshot;
function patchTask(task: Task, fields: Partial<TaskFields>): Change {
  // Only the server resolves a changed Pacific visibility gate to an instant.
  const gateChanged = ("showAfterDate" in fields && fields.showAfterDate !== task.showAfterDate)
    || ("showAfterTime" in fields && fields.showAfterTime !== task.showAfterTime);
  return data => gateChanged ? data : { ...data, tasks: data.tasks.map(item =>
    item.id === task.id && item.version === task.version ? { ...item, ...fields, version: item.version + 1 } : item),
    focus: fields.plannedDate && fields.plannedDate > data.focusDay && fields.plannedDate !== task.plannedDate
      ? data.focus.map(choice => choice.taskId === task.id && choice.state === "promoted" ? {...choice, punted: true} : choice) : data.focus };
}
const weekday = new Intl.DateTimeFormat("en-US", { weekday: "long", timeZone: taskTimeZone });
const agendaDate = new Intl.DateTimeFormat("en-US", { weekday: "short", month: "short", day: "numeric", year: "numeric", timeZone: "UTC" });
const views = [
  { id: "inbox", label: "Inbox", icon: "inbox" },
  { id: "today", label: "Today", icon: "today" },
  { id: "upcoming", label: "Upcoming", icon: "week" },
  { id: "browse", label: "Browse", icon: "browse" },
] as const;

function ViewButtons({ active, choose }: { active: string; choose: (view: string) => void }) {
  return views.map(({ id, label, icon }) => <button type="button" key={id}
    aria-current={active === id ? "page" : undefined} onClick={() => choose(id)}><TaskIcon name={icon} />{label}</button>);
}

function ListButtons({ lists, view, choose }: { lists: TaskList[]; view: string; choose: (view: string) => void }) {
  return lists.map(list => <button type="button" key={list.id} aria-current={view === list.id ? "page" : undefined}
    onClick={() => choose(list.id)}><TaskIcon name={list.kind} />{listName(list)}</button>);
}

export type TaskLayout = {
  renderHome?: (focusRows: ReactNode) => ReactNode;
  footer?: (busy: boolean) => ReactNode;
};

export function TasksPage({ adapter, isCurrent, renderHome, footer }: TaskLayout & { adapter: TasksAdapter; isCurrent: () => boolean }) {
  const [confirmed, setConfirmed] = useState<TaskSnapshot | null>(null);
  // Dropping a failed change rolls back only that row, even if another write succeeded.
  const writes = useRef(new Map<string, Change>());
  const [pending, setPending] = useState(new Map<string, Change>());
  const snapshot = confirmed && [...pending.values()].reduce((data, apply) => apply(data), confirmed);
  const [view, chooseView] = useAppView("today");
  const { key: entry } = useLocation();
  const previousEntry = useRef(entry);
  const dock = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const node = dock.current;
    if (!node) return;
    // Enlarged labels can reflow into two rows. Reserve enough space for the dock and Undo.
    const root = document.documentElement;
    const measure = () => root.style.setProperty("--tasks-dock-height", node.getBoundingClientRect().height + "px");
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    return () => {
      observer.disconnect();
      root.style.removeProperty("--tasks-dock-height");
    };
  }, [renderHome]);
  const [panel, setPanel] = useState<Panel | null>(null);
  const [conflict, setConflict] = useState(false);
  const [notice, setNotice] = useState<Notice | null>(null);
  const [toast, setToast] = useState<UndoToast | null>(null);
  const dismissToast = useCallback(() => setToast(null), []);
  const writing = pending.size > 0;
  useAppHomeBusy(writing);
  const [loading, setLoading] = useState(true);
  const [refreshFailed, setRefreshFailed] = useState(false);
  const [now, setNow] = useState(() => new Date());
  const mounted = useRef(false);
  const reading = useRef<Promise<TaskSnapshot> | null>(null);

  const read = useCallback(async () => {
    if (!mounted.current || !isCurrent() || reading.current || writes.current.size) return;
    const request = adapter.read();
    reading.current = request;
    const current = () => mounted.current && isCurrent() && request === reading.current;
    setLoading(true);
    try {
      const result = await request;
      if (!current()) return;
      setConfirmed(result);
      setPanel(open => {
        if (!open) return null;
        const id = open.kind === "create" ? open.listId : open.kind === "history" ? open.task.list_id : open.task.listId;
        return result.lists.some(list => list.id === id) ? open : null;
      });
      setRefreshFailed(false);
      setNow(new Date());
    } catch (cause) {
      if (!current()) return;
      if (cause instanceof Error && cause.name === "TaskAccessError") {
        clearPrivateState();
      }
      setRefreshFailed(true);
    } finally {
      if (current()) { reading.current = null; setLoading(false); }
    }
  }, [adapter, isCurrent]);
  useEffect(() => {
    mounted.current = true;
    void read();
    return () => { mounted.current = false; reading.current = null; };
  }, [read]);
  const atHome = !!renderHome;
  useEffect(() => {
    if (!atHome || panel) return;
    let timer: ReturnType<typeof setTimeout>;
    const refresh = () => {
      clearTimeout(timer);
      if (!document.hidden) timer = setTimeout(read, 100);
    };
    window.addEventListener("focus", refresh);
    document.addEventListener("visibilitychange", refresh);
    return () => {
      clearTimeout(timer);
      window.removeEventListener("focus", refresh);
      document.removeEventListener("visibilitychange", refresh);
    };
  }, [atHome, panel, read]);
  useEffect(() => {
    let timer: ReturnType<typeof setTimeout>;
    function tick() {
      clearTimeout(timer);
      setNow(new Date());
      timer = setTimeout(tick, 60_000 - Date.now() % 60_000 + 5);
    }
    tick();
    document.addEventListener("visibilitychange", tick);
    return () => { clearTimeout(timer); document.removeEventListener("visibilitychange", tick); };
  }, []);

  function close() {
    setPanel(null);
    setConflict(false);
    setNotice(null);
  }
  function clearPrivateState() {
    close();
    setConfirmed(null);
    setToast(null);
  }
  useLayoutEffect(() => {
    if (entry === previousEntry.current) return;
    previousEntry.current = entry;
    if (writes.current.size || panel?.kind === "create" || panel?.kind === "edit") return;
    close();
    window.scrollTo({ top: 0, behavior: "instant" });
  }, [entry, panel]);

  async function write(action: () => Promise<string | null | void>, success: string,
    { id = "dialog", apply = data => data, undoEvent }: { id?: string; apply?: Change; undoEvent?: string } = {}): Promise<SaveResult> {
    if (!mounted.current || !isCurrent() || writes.current.has(id) || writes.current.has("dialog")) return "failed";
    // A read started before this change cannot confirm it. Reconcile once the last write settles.
    reading.current = null;
    setLoading(false);
    writes.current.set(id, apply);
    setPending(new Map(writes.current));
    setNotice(null);
    try {
      const eventId = await action();
      if (!mounted.current || !isCurrent()) return "failed";
      setConfirmed(data => data && apply(data));
      setPanel(current => current === panel ? null : current);
      setToast(eventId ? { text: success, eventId } : null);
      setNotice(previous => previous?.error ? previous : { text: success });
      return "saved";
    } catch (cause) {
      if (!mounted.current || !isCurrent()) return "failed";
      const error = cause instanceof Error ? cause : Error("Couldn’t confirm this change. Try again.");
      if (error.name === "TaskAccessError") {
        clearPrivateState();
        setNotice({ text: error.message, error: true });
        return "failed";
      }
      if (undoEvent) {
        setToast({ text: error.message, eventId: error.name === "TaskRequestError" ? undoEvent : undefined });
        setNotice({ text: error.message });
        return "failed";
      }
      if (error.name === "TaskConflictError") {
        if (panel?.kind === "edit") setConflict(true);
        else setPanel(current => current === panel ? null : current);
        setNotice({ text: error.message, error: true });
        return "conflict";
      }
      setNotice({ text: error.message, error: true });
      return error.name === "TaskValidationError" ? "invalid" : "failed";
    } finally {
      writes.current.delete(id);
      if (mounted.current && isCurrent()) {
        setPending(new Map(writes.current));
        if (!writes.current.size) void read();
      }
    }
  }

  const lists = snapshot?.lists ?? [];
  const currentList = lists.find(list => list.id === view);
  const title = currentList ? listName(currentList) : view === "completed" ? "Completed" : views.find(item => item.id === view)?.label ?? "Today";
  const day = pacificDate(now);
  const { focus, everythingElse } = snapshot ? todaySections(snapshot, now) : { focus: [], everythingElse: [] };
  const focusIds = new Set(focus.map(task => task.id));
  const busy = pending.has("dialog") || (!snapshot && loading);
  const editor = panel?.kind === "create" || panel?.kind === "edit" ? panel : null;

  function create() {
    const list = currentList ?? lists.find(list => list.kind === "private") ?? lists[0];
    if (busy || !list) return;
    close();
    setPanel({ kind: "create", listId: list.id, requestId: crypto.randomUUID() });
  }
  const command = useRef(new URLSearchParams(location.search).get("edit"));
  useEffect(() => {
    if (!command.current || !snapshot || busy) return;
    const id = command.current;
    command.current = null;
    if (id === "new") create();
    else {
      const item = snapshot.tasks.find(task => task.id === id && gateOpen(task, now));
      if (item) edit(item);
    }
  }, [snapshot, busy]);

  function edit(task: Task) {
    close();
    setPanel({ kind: "edit", task });
  }
  function save(draft: FormDraft): Promise<SaveResult> {
    if (editor?.kind === "create") return write(async () => { await adapter.create(draft.listId, editor.requestId, draft.fields); }, "Task added.");
    if (editor?.kind === "edit") return write(() => adapter.edit(editor.task, draft.fields), "Task saved.",
      { apply: patchTask(editor.task, draft.fields) });
    return Promise.resolve("failed");
  }
  function prioritize(task: Task, state: "promoted" | "deprioritized") {
    const promote = state === "promoted";
    if (promote && !gateOpen(task, new Date())) {
      setNotice({ text: "The Show after time has not arrived.", error: true });
      return;
    }
    void write(() => promote ? adapter.promote(task) : adapter.deprioritize(task),
      promote ? `Moved “${task.title}” to the top of ${atHome ? "today’s picks" : "Focus"}.` : `Deprioritized “${task.title}”.`, {
        id: task.id,
        apply: data => ({ ...data, focusDay: day, focus: [{ taskId: task.id, state },
          ...data.focus.filter(entry => entry.taskId !== task.id && (entry.state === "promoted" || data.focusDay === day))] }),
      });
  }
  function rows(tasks: Task[]) {
    return <ul className="tasks-rows">{tasks.map(task => {
      const list = lists.find(item => item.id === task.listId)!;
      const inFocus = focusIds.has(task.id);
      const datePanel = panel?.kind === "date" && panel.task.id === task.id ? panel : null;
      const rowBusy = busy || pending.has(task.id);
      return <li key={task.id} aria-label={task.title}>
        <TaskRow {...{ task, list, today: day, inFocus, atHome }} busy={rowBusy} gated={!gateOpen(task, now)} expanded={!!datePanel}
          onEdit={() => edit(task)} onSchedule={keyboard => {
            setNotice(null);
            setPanel(datePanel ? null : { kind: "date", task, keyboard });
          }}
          onPromote={() => prioritize(task, "promoted")} onDrop={() => prioritize(task, "deprioritized")}
          onComplete={() => { void write(() => adapter.complete(task), `Completed “${task.title}”.`, {
            id: task.id, apply: data => ({ ...data, tasks: data.tasks.filter(item => item.id !== task.id) }),
          }); }} />
        {datePanel && <TaskCalendar task={datePanel.task} today={day} inFocus={inFocus} busy={rowBusy} focusOnOpen={datePanel.keyboard}
          onClose={close} onDrop={() => prioritize(task, "deprioritized")} onChoose={(date, time) => {
            void write(() => adapter.reschedule(datePanel.task, date, time), `Rescheduled “${task.title}”.`, {
              id: task.id, apply: patchTask(datePanel.task, { plannedDate: date, plannedTime: time }),
            });
          }} />}
      </li>;
    })}</ul>;
  }
  function section(label: string, tasks: Task[], empty = "") {
    return <section className="tasks-section" key={label} aria-label={label}><h2>{label}</h2>
      {tasks.length ? rows(tasks) : <p className="tasks-empty">{empty}</p>}
    </section>;
  }
  const completedLink = <button type="button" aria-current={view === "completed" ? "page" : undefined}
    onClick={() => chooseView("completed")}><TaskIcon name="check" />Completed</button>;
  function viewContent() {
    if (!snapshot) return loading && <p className="tasks-empty" role="status">Loading tasks…</p>;
    if (!lists.length) return <p className="tasks-empty">Your private list is unavailable. Refresh Tasks to try again.</p>;
    if (view === "completed") return <CompletedTasks adapter={adapter} lists={lists}
      open={task => setPanel({ kind: "history", task })} />;
    if (view === "browse") return <>
      <nav aria-label="Task lists" className="tasks-navigation tasks-directory">
        <h2>Lists</h2><ListButtons lists={lists} view={view} choose={chooseView} />
      </nav>
      <div className="tasks-navigation tasks-completed-link">{completedLink}</div>
    </>;
    if (view === "inbox") {
      const tasks = inboxTasks(snapshot, now);
      return <><p className="tasks-empty">{tasks.length ? "Unscheduled tasks from your Private list." : "No unscheduled tasks in your Private list."}</p>
        {tasks.length > 0 && rows(tasks)}</>;
    }
    if (currentList) {
      const tasks = snapshot.tasks.filter(task => task.listId === currentList.id);
      return tasks.length ? rows(tasks) : <p className="tasks-empty">No tasks in this list.</p>;
    }
    if (view === "upcoming") {
      const upcoming = upcomingSections(snapshot, now);
      return upcoming.length ? upcoming.map(({ date, tasks }) => section(agendaDate.format(new Date(date + "T12:00:00Z")), tasks))
        : <p className="tasks-empty">No upcoming tasks.</p>;
    }
    return <>{section("Focus", focus, "Prioritize a task to bring it here.")}{section("Everything Else", everythingElse, "All caught up here.")}</>;
  }
  const edited = editor?.kind === "edit" ? editor.task : undefined;
  const focusAction = !edited || !gateOpen(edited, now) ? undefined : focusIds.has(edited.id)
    ? { label: "Deprioritize", run: () => prioritize(edited, "deprioritized") } : { label: "Prioritize", run: () => prioritize(edited, "promoted") };
  const dialog = editor && <TaskEditor key={editor.kind === "create" ? editor.requestId : editor.task.id + "/" + editor.task.version}
    task={edited} listId={editor.kind === "create" ? editor.listId : editor.task.listId} lists={lists}
    busy={busy || (!!edited && pending.has(edited.id)) || (conflict && (writing || loading))}
    error={conflict && refreshFailed ? "Couldn’t load the latest version. Close and refresh Tasks." : notice?.error ? notice.text : null} conflict={conflict}
    latest={refreshFailed ? undefined : snapshot?.tasks.find(task => task.id === edited?.id)} focusAction={focusAction}
    history={edited && <TaskHistory adapter={adapter} taskId={edited.id} atHome={atHome} />}
    onClose={close} onSave={save} onLoadLatest={edit} />;
  const feedback = <>
    {toast && <TaskToast key={toast.eventId ?? toast.text} toast={toast} busy={writing} dismiss={dismissToast}
      undo={() => { const id = toast.eventId; if (id) void write(() => adapter.undo(id), "Change undone.", { undoEvent: id }); }} />}
    <div role="status" className="visually-hidden">{notice && !notice.error ? notice.text + (toast?.eventId ? " Undo available." : "") : ""}</div>
    {notice?.error && !editor && <p role="alert" className="tasks-error">{notice.text}</p>}
    {refreshFailed && !editor && <p role="alert" className="tasks-error">
      {snapshot ? "Couldn’t refresh Tasks. Some changes may be missing." : "Couldn’t load Tasks. Use Refresh to try again."}
      {atHome && snapshot && <button className="home-link-action" disabled={writing || loading} onClick={() => void read()}>Refresh</button>}
    </p>}
  </>;
  if (renderHome) {
    const content = !snapshot ? loading ? <p role="status">Loading tasks…</p>
      : <button className="home-link-action" onClick={() => { setNotice(null); void read(); }}>Refresh</button>
      : focus.length ? rows(focus.slice(0, 3)) : null;
    return <div className="tasks-app home-focus">{renderHome(content)}{feedback}{dialog}</div>;
  }
  return <div className="tasks-app">
    <aside className="tasks-sidebar"><div className="tasks-brand"><TaskIcon name="tasks" size={22} />Tasks</div>
      <nav aria-label="Task views" className="tasks-navigation"><ViewButtons active={view} choose={chooseView} />
        {lists.length > 0 && <>{completedLink}<h3>Lists</h3><ListButtons lists={lists} view={view} choose={chooseView} /></>}
      </nav></aside>
    <div className="tasks-page">
      <header className="tasks-heading">
        <h1>{title}</h1>
        {view === "today" && <time dateTime={day}>{dateLabel(day)}<span className="tasks-heading-weekday"> · {weekday.format(now)}</span></time>}
        <button type="button" className="tasks-icon-button tasks-refresh" aria-label="Refresh" title="Refresh" disabled={writing || loading}
          onClick={() => { setNotice(null); void read(); }}><TaskIcon name="refresh" size={17} /></button>
        <div className="tasks-heading-actions" ref={dock}>
          <nav aria-label="Task views" className="tasks-mobile-tabs">
            <ViewButtons active={currentList || view === "completed" ? "browse" : view} choose={chooseView} />
          </nav>
          {(lists.length > 0 || (!snapshot && loading)) && <button type="button" className="tasks-add" aria-label="Add task" title="Add task" disabled={busy} onClick={create}>
            <TaskIcon name="add" /><span>Add task</span></button>}
        </div>
      </header>
      {feedback}
      {viewContent()}
    </div>
    {panel?.kind === "history" && <TasksDialog title={panel.task.title} onClose={close}>
      <section className="tasks-closed-history" aria-label="Activity"><h3>Activity</h3>
        <TaskHistory adapter={adapter} taskId={panel.task.task_id} /></section>
    </TasksDialog>}
    {dialog}
    {footer?.(writing || !snapshot || !!panel)}
  </div>;
}
