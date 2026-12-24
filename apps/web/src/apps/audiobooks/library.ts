import type { Database } from "@neckardt/backend/database";
import { siteConfig } from "../../shell/site-client";
import { sharingClient } from "../sites/sharing";

type Functions = Database["public"]["Functions"];
export type Book = Functions["audiobook_library"]["Returns"][number];
export type Listen = Functions["audiobook_sync"]["Returns"][number];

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
  await (await audioCache(user)).delete(localPath(book));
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
export function record(user: string, slug: string, seconds: number) {
  const entry = { at_ms: Date.now(), listener: user, label: "You", seconds };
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
    localStorage.setItem(key, JSON.stringify(data));
    for (const item of entries) localStorage.removeItem(key + ":queued:" + item.at_ms);
  }).finally(() => { if (syncing.get(key) === next) syncing.delete(key); });
  syncing.set(key,next);
  return next;
}

export async function refresh(user: string) {
  const client = sharingClient();
  await client.rpc("claim_site_invitations");
  const { data } = await client.rpc("audiobook_library", { p_user: user }).throwOnError();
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
