import type { Database } from "@neckardt/backend/database";
import { siteConfig } from "../../shell/site-client";
import { sharingClient } from "../sites/sharing";

type Functions = Database["public"]["Functions"];
export type Segment = { title: string; seconds: number; paths: string[] };
export type Edition = { status: "queued" | "ready" | "complete" | "credits" | "paused"; segments: Segment[] };
export type Book = Functions["audiobook_library"]["Returns"][number] & { edition?: Edition };
export type Listen = Functions["audiobook_sync"]["Returns"][number] & { played?: boolean };

export const shelf = (id: string) => "books:" + siteConfig?.url + ":" + id;
export function read<T>(key: string, fallback: T): T {
  try { return JSON.parse(localStorage.getItem(key) ?? "null") ?? fallback; }
  catch { return fallback; }
}

// Supabase retains a session when an expired token cannot refresh offline.
// Use only its account ID to locate this device's downloads. Sign-out removes it.
export function offlineAccount() {
  if (!siteConfig || navigator.onLine) return;
  const project = new URL(siteConfig.url).hostname.split(".")[0];
  return read<{user?: {id: string}}>("sb-" + project + "-auth-token", {}).user?.id;
}

const partSize = 5 * 1024 * 1024;
const storage = () => sharingClient().storage.from("audiobooks");
const path = (book: Book, i: number) => [book.owner_id, book.slug, i].join("/");
const localPath = (book: Book) => "/offline-audio/" + book.slug;
const audioCache = (user: string) => caches.open(shelf(user));

export async function upload(user: string, file: File, progress: (percent: number) => void) {
  const id = crypto.randomUUID();
  const book: Book = { owner_id: user, slug: "audio-" + id, title: file.name.replace(/\.[^.]+$/, "").trim().slice(0,240) || "Untitled",
    parts: Math.ceil(file.size / partSize), mime: /\.mp3$/i.test(file.name) ? "audio/mpeg" : "audio/mp4" };
  if (!/\.(mp3|m4a|m4b)$/i.test(file.name) || !book.parts || book.parts > 4096) throw Error("Invalid file");
  for (let i = 0; i < book.parts; i++) {
    const { error } = await storage().upload(path(book, i), file.slice(i * partSize, (i+1) * partSize),
      { contentType: "application/octet-stream", cacheControl: "0" });
    if (error) throw error;
    progress(Math.round(100 * (i+1) / book.parts));
  }
  await sharingClient().rpc("audiobook_add", { p_id: id, p_title: book.title, p_parts: book.parts,
    p_mime: book.mime, p_user: user }).throwOnError();
  return book;
}

export async function download(user: string, book: Book, progress: (percent: number) => void) {
  const parts: Blob[] = [];
  for (let i = 0; i < book.parts; i++) {
    const { data, error } = await storage().download(path(book, i));
    if (error) throw error;
    parts.push(data);
    progress(Math.round(100 * parts.length / book.parts));
  }
  await saveAudio(user, book, new Blob(parts, { type: book.mime }));
}

export async function saveAudio(user: string, book: Book, blob: Blob) {
  await (await audioCache(user)).put(localPath(book), new Response(blob, {headers: {"Content-Type": book.mime}}));
}
export async function audio(user: string, book: Book) {
  return (await (await audioCache(user)).match(localPath(book)))?.blob();
}
export async function removeAudio(user: string, book: Book) {
  const cache = await audioCache(user);
  await cache.delete(localPath(book));
  if (book.edition) await Promise.all(book.edition.segments.map((_,i) => cache.delete(localPath(book)+"/"+i)));
}

export async function segmentAudio(user: string, book: Book, index: number) {
  const cache = await audioCache(user);
  const key = localPath(book)+"/"+index;
  const saved = await cache.match(key);
  if (saved) return saved.blob();
  const blobs: Blob[] = [];
  for (const path of book.edition!.segments[index].paths) {
    const { data, error } = await storage().download(path);
    if (error) throw error;
    blobs.push(data);
  }
  const blob = new Blob(blobs,{type:"audio/mpeg"});
  await cache.put(key,new Response(blob));
  return blob;
}

export async function downloaded(user: string, book: Book) {
  const prefix = localPath(book)+"/";
  const keys = await (await audioCache(user)).keys();
  return new Set(keys.map(r => new URL(r.url).pathname).filter(p => p.startsWith(prefix))
    .map(p => Number(p.slice(prefix.length))));
}

const logKey = (user: string, slug: string) => shelf(user) + ":" + slug;
function pending(key: string): Listen[] {
  return Object.keys(localStorage).filter(k => k.startsWith(key + ":queued:"))
    .flatMap(k => read<Listen[]>(k, []));
}
export const needsSync = (user: string, slug: string) => pending(logKey(user,slug)).length > 0;
export function historyFor(user: string, slug: string) {
  const key = logKey(user, slug);
  return [...pending(key), ...read<Listen[]>(key, [])].sort((a,b) => b.at_ms - a.at_ms);
}
export function record(user: string, slug: string, seconds: number, played = false) {
  const entry = { at_ms: Date.now(), listener: user, label: "You", seconds, played };
  localStorage.setItem(logKey(user,slug) + ":queued:" + entry.at_ms, JSON.stringify(entry));
}

// Serialize refreshes per title. Only acknowledge events included in this request.
const syncing = new Map<string, Promise<void>>();
export function sync(user: string, slug: string) {
  const key = logKey(user, slug);
  const next = (syncing.get(key) ?? Promise.resolve()).catch(() => {}).then(async () => {
    const entries = pending(key);
    const { data } = await sharingClient().rpc("audiobook_sync", {
      p_user: user, p_slug: slug, p_entries: entries.map(({at_ms, seconds}) => ({at_ms, seconds}))
    }).throwOnError();
    const times = entries.filter(e => e.played).map(e => e.at_ms);
    if (times.length) await sharingClient().rpc("audiobook_heard", {
      p_user:user,p_slug:slug,p_times:times
    }).throwOnError();
    localStorage.setItem(key, JSON.stringify(data));
    for (const item of entries) localStorage.removeItem(key + ":queued:" + item.at_ms);
  }).finally(() => { if (syncing.get(key) === next) syncing.delete(key); });
  syncing.set(key,next);
  return next;
}

export async function refresh(user: string) {
  const client = sharingClient();
  await client.rpc("claim_site_invitations");
  const { data: books } = await client.rpc("audiobook_library", { p_user: user }).throwOnError();
  const { data: manifests, error } = await client.rpc("audiobook_editions",{p_user:user});
  if (error && error.code !== "PGRST202") throw error;
  const editions = (manifests ?? {}) as Record<string,Edition>;
  const data = books.map(book => ({...book,edition:editions[book.slug]}));
  const key = shelf(user);
  for (const old of read<Book[]>(key, [])) {
    if (!data.some(book => book.slug === old.slug)) {
      await removeAudio(user, old).catch(() => {});
      const log = logKey(user, old.slug);
      localStorage.removeItem(log);
      for (const entry of pending(log)) localStorage.removeItem(log + ":queued:" + entry.at_ms);
    }
  }
  localStorage.setItem(key,JSON.stringify(data));
  return data;
}
