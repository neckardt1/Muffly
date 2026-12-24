import { isBook, itemLink } from "./sharing";
import { useState, type FormEvent } from "react";
import { Link } from "react-router";
import { recipientDescription, recipientLabel, removeItem, sharingClient, useSharing, type Recipient, type SharedItem, type Sharing } from "./sharing";
import "./sharing.css";

export function SharingStatus({ sharing }: { sharing: Sharing }) {
  return <>{sharing.message && <p role="status">{sharing.message}</p>}
    {sharing.error && <p role="alert">{sharing.error}</p>}
    {sharing.recipients === null && !sharing.error && <p role="status">Loading sharing…</p>}</>;
}

export function RemoveItem({ recipient, item, sharing }: { recipient: Recipient; item: SharedItem; sharing: Sharing }) {
  const action = item.invitation ? "Cancel invitation" : "Remove access";
  const address = item.invitation ? item.email : null;
  return <button type="button" disabled={sharing.busy} aria-label={`${action} to ${item.title} for ${recipientLabel(recipient)}`}
    onClick={() => {
      if (window.confirm(`${action} to ${item.title} for ${address || recipientDescription(recipient)}?`)) void sharing.change(() => removeItem(recipient, item));
    }}>{action}</button>;
}

function ShareForm({ slug, title }: { slug: string; title: string }) {
  const sharing = useSharing();
  const [input, setInput] = useState("");
  const [selected, setSelected] = useState<Recipient | null>(null);
  const query = input.trim().toLowerCase();
  const recipients = sharing.recipients ?? [];
  const matches = query && !selected ? recipients.filter(person => person.remembered && person.email &&
    (recipientLabel(person).toLowerCase().includes(query) || person.email.toLowerCase().includes(query))).slice(0, 8) : [];
  const current = recipients.flatMap(person => person.items.filter(item => item.slug === slug).map(item => ({ person, item })));

  async function submit(event: FormEvent) {
    event.preventDefault();
    await sharing.change(async () => {
      const mailbox = /^([^<>]+)\s*<([^<>]+)>$/.exec(input.trim());
      const { data } = await sharingClient().rpc("share_site_by_email", {
        p_slug: slug, p_email: (mailbox?.[2] ?? input).trim(), p_name: mailbox?.[1].trim(),
        p_known_viewer: selected?.id ?? undefined,
      }).throwOnError();
      setInput("");
      setSelected(null);
      return data === "granted" ? "Viewer access granted." : isBook(slug) ? "Pending until they sign in with this email." :
        "Share saved as pending. Give the recipient the site link. They can open it once they sign in with that confirmed login email.";
    });
  }

  return <section className="site-sharing" aria-label={`Sharing for ${title}`}>
    {sharing.recipients !== null && <>
      {isBook(slug) && <p>Everyone with access can see this book’s listening log. Downloads can be kept offline.</p>}
      <form onSubmit={event => void submit(event)}>
        <label>Recipient’s login email<input required autoComplete="off" placeholder="name@example.com" maxLength={338} value={input} disabled={sharing.busy}
          onChange={event => { setInput(event.target.value); setSelected(null); }} /></label>
        {matches.length > 0 && <ul className="recipient-options" aria-label="Known recipients">{matches.map(person =>
          <li key={person.id}><button type="button" onClick={() => { setInput(person.email!); setSelected(person); }}>
            {recipientLabel(person)}{person.name && <small>{person.email}</small>}</button></li>)}</ul>}
        <button type="submit" disabled={sharing.busy || !query}>Share</button>
      </form>
      {current.length ? <ul aria-label="People with access or pending invitations">{current.map(({ person, item }) =>
        <li key={item.invitation || person.id}>{recipientDescription(person)} · {item.invitation ? "Pending" : "Viewer"}{" "}
          <RemoveItem recipient={person} item={item} sharing={sharing} /></li>)}</ul>
        : <p>{isBook(slug) ? "Private" : "Only you can view this site."}</p>}
      <Link to={itemLink(slug)}>{isBook(slug) ? "Book link" : "Site link"}</Link>
    </>}
    <SharingStatus sharing={sharing} />
  </section>;
}

export function SiteSharing({ slug, title }: { slug: string; title: string }) {
  const [open, setOpen] = useState(false);
  return <>
    <button type="button" aria-label={`Share ${title}`} aria-expanded={open} onClick={() => setOpen(!open)}>Share</button>
    {open && <ShareForm slug={slug} title={title} />}
  </>;
}
