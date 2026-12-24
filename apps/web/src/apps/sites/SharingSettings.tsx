import { itemLink } from "./sharing";
import { Link } from "react-router";
import { useSiteSession } from "../../shell/session";
import { RemoveItem, SharingStatus } from "./SiteSharing";
import { recipientDescription, recipientLabel, sharingClient, useSharing } from "./sharing";

function SharedSites() {
  const sharing = useSharing();
  const current = sharing.recipients?.filter(person => person.items.length);
  return <>
    {current?.length === 0 && <p>You haven’t shared any sites or books.</p>}
    {current?.map(person => <section className="site-sharing" key={person.id || person.email} aria-label={recipientLabel(person)}>
      <h2>{recipientLabel(person)}</h2>
      {person.name && <p>{person.email}</p>}
      <ul>{person.items.map(item => <li key={item.invitation || item.slug}>
        <Link to={itemLink(item.slug)}>{item.title}</Link> · {item.invitation ? "Pending" : "Viewer"}{item.invitation && item.email !== person.email && ` (${item.email})`}{" "}
        <RemoveItem recipient={person} item={item} sharing={sharing} />
      </li>)}</ul>
      {person.id && person.items.some(item => !item.invitation) && <button type="button" disabled={sharing.busy} onClick={() => {
        if (window.confirm(`Remove access to all your shared sites and books for ${recipientDescription(person)}?`))
          void sharing.change(async () => {
            await sharingClient().rpc("revoke_site_recipient", { p_viewer: person.id! }).throwOnError();
            return "Access to all your shared sites and books removed.";
          });
      }}>Remove all access</button>}
    </section>)}
    <SharingStatus sharing={sharing} />
  </>;
}

export function SharingSettings() {
  const session = useSiteSession();
  return <section className="profile-page">
    <Link to="/profile">Account settings</Link>
    <h1>Sharing</h1>
    {session.status === "signed-in" && session.user ? <SharedSites key={session.user.id} />
      : session.status === "signed-out" ? <p><Link to="/profile">Sign in</Link> to manage sharing.</p>
      : <p role="status">{session.status === "loading" ? "Checking your session…" : "Account sign-in is unavailable."}</p>}
  </section>;
}
