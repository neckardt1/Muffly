import { useEffect, useState } from "react";
import { useSiteSession } from "../../shell/session";
import { getSiteClient, siteConfig } from "../../shell/site-client";

export function sharingClient() {
  if (!siteConfig) throw new Error("Missing configuration");
  return getSiteClient(siteConfig);
}

export type SharedItem = { slug: string; title: string; invitation: string | null; email: string | null };
export type Recipient = { id: string | null; email: string | null; name: string | null; remembered: boolean; items: SharedItem[] };

async function readSharing() {
  const { data } = await sharingClient().rpc("site_sharing_overview").throwOnError();
  const recipients = new Map<string, Recipient>();
  for (const row of data) {
    const key = row.viewer_id || row.email;
    if (!key) throw new Error("Missing sharing recipient");
    const recipient = recipients.get(key) ?? { id: row.viewer_id, email: null, name: null, remembered: false, items: [] };
    if (row.email && (!recipient.email || !row.invitation_id)) {
      recipient.email = row.email;
      recipient.name = row.recipient_name;
    }
    if (row.viewer_id && row.email && !row.invitation_id) recipient.remembered = true;
    if (row.site_slug && row.site_title) recipient.items.push({
      slug: row.site_slug, title: row.site_title, invitation: row.invitation_id, email: row.email,
    });
    recipients.set(key, recipient);
  }
  for (const recipient of recipients.values()) recipient.items.sort((a, b) => a.title.localeCompare(b.title));
  return Array.from(recipients.values()).sort((a, b) => recipientLabel(a).localeCompare(recipientLabel(b)));
}

export const recipientLabel = (recipient: Recipient) => recipient.name || recipient.email || `Account ${recipient.id}`;
export const recipientDescription = (recipient: Recipient) => recipient.name && recipient.email
  ? `${recipient.name} (${recipient.email})` : recipientLabel(recipient);

export function useSharing() {
  const { isCurrent } = useSiteSession();
  const [recipients, setRecipients] = useState<Recipient[] | null>(null);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");
  const [error, setError] = useState("");

  useEffect(() => {
    let active = true;
    readSharing().then(rows => {
      if (active && isCurrent()) setRecipients(rows);
    }, () => { if (active && isCurrent()) setError("Couldn’t load sharing. Reopen this page to try again."); });
    return () => { active = false; };
  }, [isCurrent]);

  async function change(action: () => Promise<string>) {
    if (busy || !isCurrent()) return;
    setBusy(true);
    setMessage("");
    setError("");
    try {
      const result = await action();
      if (isCurrent()) setMessage(result);
    } catch {
      if (isCurrent()) setError("Couldn’t confirm the change. Check the address and current access before trying again.");
    } finally {
      if (isCurrent()) {
        try {
          const rows = await readSharing();
          if (isCurrent()) setRecipients(rows);
        } catch {
          if (isCurrent()) { setRecipients(null); setError("Couldn’t refresh sharing. Reopen this page to check access."); }
        }
        if (isCurrent()) setBusy(false);
      }
    }
  }
  return { recipients, busy, change, message, error };
}

export type Sharing = ReturnType<typeof useSharing>;

export async function removeItem(recipient: Recipient, item: SharedItem) {
  if (item.invitation) {
    const { data } = await sharingClient().rpc("cancel_site_invitation", { p_invitation: item.invitation }).throwOnError();
    return data ? "Invitation canceled." : "This invitation has already changed. Check the updated access below.";
  }
  await sharingClient().rpc("revoke_site_viewer", {
    p_slug: item.slug, p_viewer: recipient.id!,
  }).throwOnError();
  return "Viewer access removed.";
}

export const isBook = (slug: string) => /^audio-[0-9a-f-]{36}$/.test(slug);
export const itemLink = (slug: string) => isBook(slug) ? "/audiobooks/?book=" + slug : "/sites/" + slug;
