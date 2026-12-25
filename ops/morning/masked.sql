-- Run read-only. Only ordered visibility classes cross the database boundary.
-- Missing or ambiguous membership returns null, distinct from an empty Household.
with member as materialized (
  select l.owner_id from tasks_private.lists l
  join public.account_profiles p on p.user_id=l.owner_id
  join auth.users u on u.id=l.owner_id
  where l.slot in (1,2) and not u.is_anonymous and u.email_confirmed_at is not null
    and lower(split_part(trim(p.display_name),' ',1)) = lower(current_setting('morning.member'))
    and lower(left(u.email,1)) = lower(left(current_setting('morning.member'),1))
), clock as (select (now() at time zone 'America/Los_Angeles')::date today),
ranked as (
  select case
      when f.state='promoted' then 'focus'
      when f.state='deprioritized' then 'quiet'
      when i.planned_date<=today or i.deadline_date<=today+1 then 'today'
      else 'other' end class,
    row_number() over (order by case when f.state='promoted' then f.position end desc nulls last,
      i.deadline_date,i.deadline_time,i.planned_date,i.planned_time,lower(i.title),i.id) n
  from member m cross join clock
  join tasks_private.lists l on l.slot=0
  join tasks_private.items i on i.list_id=l.id
  left join tasks_private.focus f on f.owner_id=m.owner_id and f.task_id=i.id
    and (f.state='promoted' or f.chosen_day=today)
  where l.id=any(tasks_private.visible_lists(m.owner_id)) and i.completed_at is null
    and (i.show_after_at is null or i.show_after_at<=now())
    and (i.planned_date is null or i.planned_date<=today or f.state is not null)
)
select case when (select count(*) from member)=1 then
  coalesce((select json_agg(class order by n) from ranked),'[]') end;
