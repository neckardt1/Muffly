# Private screens and work

The operator publishes a private screen with parameterized SQL. No deployment or client key goes into a screen. The owner is the verified account UUID. Registering the same ID again replaces the markup and preserves the owner's state. This example publishes an exercise using an HTML string as the second parameter.

```sql
begin;
update muffly_private.apps set home=false where owner_id=$1 and home;
insert into muffly_private.apps(owner_id,id,title,position,home,html,wake_on)
values ($1,'exercise','Practice',0,true,$2,'{completed}')
on conflict(owner_id,id) do update set home=true,html=excluded.html,wake_on=excluded.wake_on;
commit;
```

```html
<label>Explain a recent trade-off <textarea id="notes" disabled></textarea></label>
<button id="store">Save draft</button> <button id="send">Submit</button>
<output id="result"></output>
<script type="module">
  const notes = document.querySelector('#notes'), result = document.querySelector('#result');
  notes.value = (await muffly('state')).draft ?? '';
  notes.disabled = false;
  document.querySelector('#store').onclick = async () => {
    await muffly('save', {draft:notes.value});
    result.value = 'Saved';
  };
  document.querySelector('#send').onclick = async () => {
    await muffly('outcome', {kind:'completed',detail:{answer:notes.value}});
    result.value = 'Submitted';
  };
</script>
```

The host supplies `muffly(action, args = {}, requestId = crypto.randomUUID())`. Reuse the request ID for a retry of the same write. State is a shallow JSON merge keyed by owner and app. Replacing markup, photo scope or permissions rotates the revision. An exact retry can recover a committed receipt, even after replacement. New writes from stale screens fail. Removing a row unregisters that experience. Its private state, answers and work remain available. With no Home selection the regular daily view returns. A built-in ID with null HTML customizes its position, name or badge. Setting a dynamic app’s `replaces` to a built-in ID takes its spot in the main grid. The native and web clients keep the original tool available independently.

```sql
insert into muffly_private.apps(owner_id,id,title,position,badge) values ($1,'tasks','Tasks',-10,2)
on conflict(owner_id,id) do update set position=excluded.position,badge=excluded.badge;
insert into muffly_private.notifications(owner_id,title,target,at,alert,push_title,push_body)
values ($1,'Feedback available','exercise',now(),true,'Practice','Your feedback is ready.');
```

Set `muffly_private.apps.tier` to `primary` for the main grid, `secondary` for More or `link` for direct access without a launcher tile or app badge. A null tier places built-ins, replacements and Home on the main grid and other screens under More. The `position` orders apps within each group. New screens without a position follow the stable tools. Changing placement leaves the screen, direct URL, account permissions and saved work intact.

```sql
update muffly_private.apps set tier='link' where owner_id=$1 and id=$2;
```

Notifications belong to one account. `target` names an app, null opens Home. An alert requests delivery on an authorized device. The inbox also works without alert permission.

## Feedback and events

`completed`, `deferred`, `unhelpful` and new outcome kinds are recorded. Only kinds in the screen's `wake_on` array create work. An open item remains available through transport failures. A registered MCP connection receives `muffly.work.ready` with empty subscription arguments. A callback carries a work ID, kind, reference and timestamp. It contains no private answers, images or URLs. The same work ID can be delivered again after an uncertain callback. The listener must renew before expiry. New subscriptions catch up open work. An existing database timer retries missed deliveries every 15 minutes with backoff when pg_cron is present.

For an `experience.outcome` wake, use the verified owner UUID and the event’s `work_id`. The read returns the app, outcome kind, detail, reference, resolution time and reply. A missing or unrelated work ID returns null.

```sql
select muffly_private.read_outcome($1, $2);
select muffly_private.reply($1, $2, '{"feedback":"Check the load"}'::jsonb);
```

One transaction merges the supplied top-level keys into the latest state for the app and resolves only that work ID. The usual private refresh signal updates open screens. Omit draft fields to preserve them. A first reply returns true. An exact retry returns false without overwriting newer work. A conflicting or unrelated reply raises `PT409`. Both helpers are private to the operator.

### Prototype Lab voice notes

A signed-in **Send to Dot** can attach a 90-second M4A (up to 1 MiB) to a reviewed comment and screen timeline. The existing feedback RPC accepts an optional `voice` object containing `sha256` and base64 `m4a`. The request ID binds the exact reviewed feedback and digest. A digest alone checks an existing receipt. A retry cannot restore expired audio. The receipt reports whether the wake was accepted or resolved (`sent`) and whether audio was retrievable at that time (`available`). It cannot establish that anyone listened.

For a `prototype-lab` / `prototype.feedback` outcome with `detail.audio_sha256`, the private SQL reader takes the same verified owner and work ID as `read_outcome`, plus a zero-based byte offset.

```sql
select muffly_private.read_prototype_audio($1, $2, $3);
```

The result contains `offset`, total `bytes`, `sha256`, `expires_at` and a base64 `m4a` slice. Each full slice covers 12,288 bytes. Concatenating the slices in order reconstructs the base64 clip. Null means unavailable. Check the offsets, total length and digest against the outcome before decoding untrusted media. Keep audio and encoded slices out of logs and replies. Only the digest stays in feedback history.

The reader expires after 24 hours. The `muffly-purge-prototype-audio` pg_cron job removes expired rows every five minutes. New voice submissions fail atomically if the job is missing or disabled. Deployment requires an active job under the feedback function owner and verification of successful cleanup. The phone deletes the protected retry copy on acknowledgement, limits retries with local bytes to 24 hours and prunes stale files on Lab entry.

### Open work

To inspect the broader inbox or close an outcome without a reply, use the reference from the inbox.

```sql
select w.id,w.kind,w.reference,w.created_at,o.app,o.kind as outcome,o.detail
from muffly_private.work w left join muffly_private.outcomes o
  on w.kind='experience.outcome' and o.owner_id=w.owner_id and o.id=w.reference
where w.owner_id=$1 and w.resolved_at is null order by w.created_at;
select muffly_private.resolve($1,'experience.outcome',$2);
```

Resolution takes the outcome reference. Editorial actions resolve their own stage against the exact catalog being decided. Callback acceptance never resolves private work.

### Reply timing on December 26, 2026

In three real iPhone tests with a single-call responder, Dot wrote the reply 13.3, 16.9 and 14.0 seconds after the event. The two runs with client logging measured 17.3 and 14.3 seconds round trip. Event transport took 0.8–1.7 seconds, the SQL write about 0.4–0.6 seconds and delivery back to the phone about 0.3 seconds. Most of the wait came between the agent waking and making the call, roughly 12–15 seconds even in an idle run. Three observations give a baseline for retesting, with no latency guarantee.

Local actions can respond immediately. For decisions that need Dot, a saved “waiting for feedback” status lets people leave and return. For a conversation, the existing links to Dot chat and back to Muffly avoid a long in-app spinner.

## Interactive client

The web launcher and the iOS app both open `/experience/?id=<id>`. The authenticated host runs the HTML in a fresh opaque frame. Inline CSS, inline scripts and data images work. Ordinary Sites keep their existing permissions. The screen receives neither the account session nor a general network, SQL or native bridge. Its default operations are `state`, `save` and `outcome`.

While a screen remains open, a private change signal refreshes the launcher and calls `window.dispatchEvent(new Event("mufflychange"))` inside the frame. Use `window.addEventListener("mufflychange", async () => { result.value = (await muffly("state")).feedback ?? ""; })` to display new feedback without resetting a draft. The event contains no account data. Reconnect fetches current data again. A new revision replaces the frame.

The private row's `capabilities` array grants additional actions by exact name. For example, a brief can use `'{tasks.read,tasks.complete,habits.read,habits.start,open}'`.

| Action | Arguments | Result |
| --- | --- | --- |
| `tasks.read` | none | Current task snapshot, including visible lists |
| `tasks.complete` | `{id,version}` from the snapshot | Existing task change receipt |
| `habits.read` | none | Study home and rounds |
| `habits.start` | none | Round ID from the guided scheduler |
| `habits.skip` | `{day}` in YYYY-MM-DD format | Today's practice skipped |
| `open` | `{path}` | Navigate to a registered internal destination such as `/tasks/` or `/recall/?set=<round>` |
| `photos.list` | none | Alternatives in the row's `photo_batch`, with job IDs and receipt status |
| `photos.image` | `{job}` from the list | Stripped JPEG data URL |
| `photos.choose` | `{job,choice}` | Pending, saved or dismissed |

A private review uses `'{photos.list,photos.image,photos.choose}'` and one batch UUID. For example, the following screen displays the next available edit. The phone owns the Photos write. A pending result can survive removal of the screen and does not imply that a photo has been saved.

```html
<img alt="Edited alternative" style="max-width:100%">
<button disabled>Keep</button><output></output>
<script type="module">
  const photo = (await muffly('photos.list')).find(row => row.status === 'available');
  const button = document.querySelector('button'), status = document.querySelector('output');
  if (photo) {
    document.querySelector('img').src = await muffly('photos.image', {job:photo.job});
    button.disabled = false;
    button.onclick = async () => {
      button.disabled = true;
      try { status.value = (await muffly('photos.choose', {job:photo.job, choice:'keep'})).status; }
      catch { status.value = 'Reopen to check this choice.'; }
    };
  } else status.value = 'No choices left.';
</script>
```

A browser queues offline choices in storage for that origin and account. The iPhone queues them in its own SQLite database. Reopening the app while connected resumes outstanding requests. An importing phone needs permission to save to Photos. See [camera receipts](../photos/README.md).

The browser displays due alerts in the open app. The iOS Debug build schedules the next seven days of authorized local alerts on sync. A read or removed alert is withdrawn on the next sync. Changes while suspended reach the phone on resume.

A due alert signals the VPS after commit through the empty `muffly_push_due` channel. The provider reads the durable queue on startup, on reconnect and once a minute for scheduled notices or missed signals. The iPhone’s push test uses the same path, limited to that production installation and current login.

For TestFlight users who enable notifications, Dot chooses the iOS preview on each notice. Write a separate `push_title` and `push_body`, or use the inbox text as shown below. A body alone uses “Muffly” as its title. For a generic “Muffly — You have a new message.” alert, leave both null. The provider only shortens the body if the encoded JSON exceeds Apple’s 4096-byte limit. The inbox text and tap destination stay unchanged.

```sql
insert into muffly_private.notifications(owner_id,title,body,target,alert,push_title,push_body)
values ($1,$2,$3,$4,true,$2,nullif($3,''));
```

The provider checks opt-in, due time, and unread status again before sending. An alert must be less than a day old and due after the latest opt-in. APNs acceptance is tracked per installation and notice. Acceptance alone never marks a notice read or proves it was displayed. Offline devices can still retrieve unread messages from [Apps](https://apps.neckardt.com/apps/).

### A quiet daily Home badge

In the publication transaction, after filling the current Home, mark it ready for its Pacific date. Pass the verified owner, Home slug and intended local date. The tile gains one badge and opted-in phones get only the combined icon count. Leave the app’s own badge unchanged.

```sql
select muffly_private.home_ready($1,$2,$3);
```

The first visible load of that Home on the web or in the iPhone host acknowledges the item through `muffly_read`. A registry refresh or a covered page leaves it unread. To check later, use the same three arguments and the desired push title and body. This statement checks and promotes the original item atomically.

```sql
select muffly_private.remind_home($1,$2,$3,$4,$5);
```

Each private SQL call returns the notice UUID on success or null when nothing changed. A repeated call, another date, a changed Home destination or an already reviewed item requires no follow-up alert. For inspection, read `id,read_at,alert` from `muffly_private.notifications` by `owner_id,target,home_day`. The next Pacific day excludes the old item automatically. Delivery uses the existing push listener and missed-signal check.
