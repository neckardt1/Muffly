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
<label>Explain a recent trade-off <textarea id="notes"></textarea></label>
<button id="store">Save draft</button> <button id="send">Submit</button>
<output id="result"></output>
<script type="module">
  const notes = document.querySelector('#notes'), result = document.querySelector('#result');
  notes.value = (await muffly('state')).draft ?? '';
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
insert into muffly_private.notifications(owner_id,title,target,at,alert)
values ($1,'Feedback available','exercise',now(),true);
```

Notifications belong to one account. `target` names an app, null opens Home. An alert requests local scheduling on an authorized device when the registry syncs. The inbox also works without alert permission.

## Feedback and events

`completed`, `deferred`, `unhelpful` and new outcome kinds are recorded. Only kinds in the screen's `wake_on` array create work. An open item remains available through transport failures. A registered MCP connection receives `muffly.work.ready` with empty subscription arguments. A callback carries a work ID, kind, reference and timestamp. It contains no private answers, images or URLs. The same work ID can be delivered again after an uncertain callback. The listener must renew before expiry. New subscriptions catch up open work. An existing database timer retries missed deliveries every 15 minutes with backoff when pg_cron is present.

```sql
select w.id,w.kind,w.reference,w.created_at,o.app,o.kind as outcome,o.detail
from muffly_private.work w left join muffly_private.outcomes o
  on w.kind='experience.outcome' and o.owner_id=w.owner_id and o.id=w.reference
where w.owner_id=$1 and w.resolved_at is null order by w.created_at;
select muffly_private.resolve($1,'experience.outcome',$2);
```

Resolution takes the outcome reference. Editorial actions resolve their own stage against the exact catalog being decided. Callback acceptance never resolves private work.
