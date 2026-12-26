import { getSiteClient, siteConfig } from "./site-client";

type Choice = "keep" | "dismiss";
const prefix = (owner: string) => "photo-choice:" + siteConfig!.url + ":" + owner + ":";
export function queuedChoice(owner: string, batch: string, job: string) {
  try { return localStorage.getItem(prefix(owner) + batch + ":" + job); } catch { return null; }
}

// A decision belongs to the account and edited job, even after its view is replaced.
// The server deduplicates retries and reports actual PhotoKit receipts separately.
export async function choosePhoto(owner: string, batch: string, job: string, choice: Choice) {
  const key = prefix(owner) + batch + ":" + job;
  const before = queuedChoice(owner, batch, job);
  if (before === "keep" && choice === "dismiss") throw Error("Keep pending");
  localStorage.setItem(key, choice);
  if (navigator.onLine === false) return { status: "pending" };
  const {data, error, status} = await getSiteClient(siteConfig!).rpc("photo_choice", {
    p_owner: owner, p_batch: batch, p_job: job, p_choice: choice
  });
  if (error && (!status || [401, 403, 408, 429].includes(status) || status >= 500)) return { status: "pending" };
  if (localStorage.getItem(key) === choice) localStorage.removeItem(key);
  if (error || (data !== "pending" && data !== (choice === "keep" ? "saved" : "dismissed"))) throw Error("Choice unavailable");
  return { status: data };
}

export async function retryChoices(owner: string, current: () => boolean) {
  const start = prefix(owner);
  let keys: string[];
  try { keys = Object.keys(localStorage).filter(key => key.startsWith(start)); } catch { return; }
  for (const key of keys) {
    if (!current() || navigator.onLine === false) return;
    const [batch, job] = key.slice(start.length).split(":");
    const choice = queuedChoice(owner, batch, job);
    if (choice === "keep" || choice === "dismiss") {
      await choosePhoto(owner, batch, job, choice).catch(() => {});
    }
  }
}
