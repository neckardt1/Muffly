import type { Json } from "@neckardt/backend/database";
import { inMuffly, nativeExperience } from "./muffly";
import { choosePhoto, queuedChoice } from "./photo-choices";
import { Offline, readRegistry, uuid, type Tile } from "./registry";
import { getSiteClient, siteConfig } from "./site-client";

type ObjectValue = { [key: string]: Json | undefined };
const object = (x: unknown): x is ObjectValue => !!x && typeof x === "object" && !Array.isArray(x);
const identifier = (x: unknown): x is string => typeof x === "string" && uuid.test(x);

export async function readScreen(owner: string, tile: Pick<Tile, "id" | "revision">) {
  const { data, error, status } = await getSiteClient(siteConfig!).rpc("muffly_screen", {p_owner: owner, p_id: tile.id});
  if (error && (!status || status >= 500)) throw new Offline();
  if (error || !object(data) || data.id !== tile.id || !identifier(data.revision)
    || data.revision !== tile.revision || typeof data.html !== "string" || !object(data.state)
    || !Array.isArray(data.capabilities)) throw Error("Screen unavailable");
  return { id: tile.id, revision: data.revision, html: data.html, state: data.state,
    capabilities: data.capabilities, batch: data.photo_batch };
}
export type Screen = Awaited<ReturnType<typeof readScreen>>;

function destination(path: string, tiles: Tile[]) {
  if (path === "/" || path === "/apps/" || tiles.some(tile => tile.path === path)) return true;
  if (/^\/(?:photos(?:\/review|\/activity)?|alarm|profile|settings\/sharing)\/?$/.test(path)
    || /^\/sites\/[a-z0-9]+(?:[\/-][a-z0-9]+)*$/.test(path)
    || /^\/tasks\/\?(?:view=(?:inbox|upcoming|completed|browse)|edit=new)$/.test(path)
    || path === "/recall/?view=browse" || path === "/audiobooks/?manage=1") return true;
  return ["/tasks/?edit=", "/recall/?set=", "/audiobooks/?book=audio-"].some(prefix =>
    path.startsWith(prefix) && uuid.test(path.slice(prefix.length)));
}

async function jpeg(owner: string, job: string, edition: number) {
  const key = owner.toLowerCase() + "/" + job + "/review" + (edition ? "-" + edition : "") + ".jpg";
  const {data, error} = await getSiteClient(siteConfig!).storage.from("photos").download(key);
  if (error || !data || data.type !== "image/jpeg") throw Error("Photo unavailable");
  return new Promise<string>((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result));
    reader.onerror = () => reject(Error("Photo unavailable"));
    reader.readAsDataURL(data);
  });
}

// One broker per mounted document. No generic query, URL fetch, token or native
// message forwarding. Owner, revision, batch and user-granted actions come from the host.
export function broker(owner: string, screen: Screen, current: () => boolean,
                       refresh: () => void, navigate: (path: string) => void) {
  const config = siteConfig!;
  const client = getSiteClient(config);
  const {id, revision, batch} = screen;
  const jobs = new Map<string, number>();
  let state = screen.state;
  let verification: ReturnType<typeof readRegistry> | undefined;
  function verify() {
    return verification ??= readRegistry(owner).finally(() => { verification = undefined; });
  }
  const check = () => { if (!current()) throw Error("Screen closed"); };

  async function perform(action: string, args: ObjectValue, request: string): Promise<unknown> {
    check();
    if (action === "state") {
      if (navigator.onLine === false) return state;
      const before = state;
      try {
        const latest = await readScreen(owner, screen);
        check();
        if (state === before) state = latest.state;
      } catch (error) {
        if (!(error instanceof Offline)) {
          if (current()) refresh();
          throw error;
        }
      }
      return state;
    }
    const scope = { p_owner: owner, p_id: id, p_revision: revision, p_request: request };
    if (action === "save") {
      const {data, error} = await client.rpc("muffly_save", { ...scope, p_patch: args });
      if (error || !object(data)) { if (error?.code === "PT409") refresh(); throw Error("Save failed"); }
      state = data;
      return data;
    }
    if (action === "outcome" && typeof args.kind === "string" && object(args.detail ?? {})) {
      const {data, error} = await client.rpc("muffly_outcome", { ...scope, p_kind: args.kind, p_detail: args.detail ?? {} });
      if (error || data !== request) { if (error?.code === "PT409") refresh(); throw Error("Outcome failed"); }
      return data;
    }
    if (!screen.capabilities.includes(action)) throw Error("Not available to this screen");
    // Keep and Dismiss are durable intents on an already authorized roster.
    // Hand them to local storage or native SQLite before any network wait.
    if (action === "photos.choose") {
      if (!identifier(batch) || !identifier(args.job) || !jobs.has(args.job)
        || (args.choice !== "keep" && args.choice !== "dismiss")) throw Error("Photo unavailable");
      if (inMuffly) {
        const result = await nativeExperience(config.url, "photoChoice", {id, revision, job: args.job, choice: args.choice});
        check();
        if (!object(result) || !["saved", "pending", "dismissed"].includes(String(result.status))) throw Error("Choice unavailable");
        return { status: result.status };
      }
      return choosePhoto(owner, batch, args.job, args.choice);
    }
    const registry = await verify();
    check();
    if (!registry.tiles.some(t => t.id === id && t.revision === revision)) {
      refresh();
      throw Error("Screen changed");
    }
    if (action === "open" && typeof args.path === "string" && destination(args.path, registry.tiles)) {
      if (inMuffly) return nativeExperience(config.url, "open", {id, revision, path: args.path});
      navigate(args.path);
      return {ok: true};
    }
    if (action === "tasks.read") return (await client.rpc("tasks_read", {p_actor: owner}).throwOnError()).data;
    if (action === "tasks.complete" && identifier(args.id) && typeof args.version === "number" && Number.isSafeInteger(args.version)) {
      return (await client.rpc("tasks_change", {p_actor: owner, p_task: args.id,
        p_version: args.version, p_action: "completed"}).throwOnError()).data;
    }
    if (action === "habits.read") return (await client.rpc("recall_study_home", {p_owner: owner}).throwOnError()).data;
    if (action === "habits.start") return (await client.rpc("recall_start_study_set",
      {p_owner: owner, p_id: request, p_size: 15, p_guided: true}).throwOnError()).data;
    if (action === "habits.skip" && typeof args.day === "string" && /^\d{4}-\d\d-\d\d$/.test(args.day)) {
      await client.rpc("daily_practice_skip", {p_owner: owner, p_day: args.day}).throwOnError();
      return {ok: true};
    }
    if (!identifier(batch)) throw Error("No photo batch");
    if (action === "photos.list") {
      const {data} = await client.rpc("photo_reviews", {p_owner: owner, p_batch: batch}).throwOnError();
      check();
      if (!Array.isArray(data)) throw Error("Batch unavailable");
      jobs.clear();
      return data.map(row => {
        if (!object(row) || row.batch !== batch || !identifier(row.job) || typeof row.edition !== "number")
          throw Error("Invalid photo");
        if (row.status === "available" || row.status === "pending") jobs.set(row.job, row.edition);
        const queued = queuedChoice(owner, batch, row.job);
        const pending = queued === "keep" && (row.status === "pending" || row.status === "available")
          || queued === "dismiss" && row.status === "available" && row.choice !== "keep";
        return pending ? {...row, choice: queued, status: "pending"} : row;
      });
    }
    if (!identifier(args.job) || !jobs.has(args.job)) throw Error("Photo unavailable");
    if (action === "photos.image") return jpeg(owner, args.job, jobs.get(args.job)!);
    throw Error("Unsupported action");
  }

  return async function handle(event: MessageEvent, child: Window | null, nonce: string) {
    const { action, args, request, channel } = event.data ?? {};
    const reply = event.ports[0];
    if (!child || event.source !== child || event.origin !== "null"
      || channel !== nonce || !reply || typeof action !== "string" || !object(args) || !identifier(request)) return;
    let response;
    try {
      response = {value: await perform(action, args, request)};
    } catch {
      response = {error: "Couldn’t confirm this action. Check your connection or reopen the screen."};
    }
    // A covered Home still owns the request port. Settle it without disclosing a stale result.
    try {
      reply.postMessage(current() ? response : {error: "Screen inactive. Check current state."});
    } finally {
      reply.close();
    }
  };
}

// The outer document's frame-src 'none' stops scripted self-navigation from
// sending data out. A private MessagePort returns each result to its requester.
export function documentFor(html: string, nonce: string) {
  return `<!doctype html><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'; connect-src 'none'">
<meta name="referrer" content="no-referrer"><meta name="color-scheme" content="light dark">
<meta name="viewport" content="width=device-width, initial-scale=1">
<script>
window.addEventListener("message",event=>{
  if(event.source===parent && event.data?.mufflyChange==="${nonce}") window.dispatchEvent(new Event("mufflychange"));
});
window.muffly=(action,args={},request=crypto.randomUUID())=>new Promise((resolve,reject)=>{
  const call=new MessageChannel();
  call.port1.onmessage=({data})=>{
    call.port1.close();
    data.error ? reject(new Error(data.error)) : resolve(data.value);
  };
  parent.postMessage({channel:"${nonce}",action,args,request},"*",[call.port2]);
});
</script>${html}`;
}
