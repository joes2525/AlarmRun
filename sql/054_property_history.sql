-- Property history / ledger: every booking, reschedule, cancellation, no access, inspection result,
-- approval and property detail change, with who and when. Messages, office edits (job_changes) and
-- tenant changes are read from their own tables by the app and shown in the same timeline.

create table if not exists property_events (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references companies on delete cascade,
  property_id uuid not null references properties on delete cascade,
  job_id uuid references jobs on delete set null,
  at timestamptz not null default now(),
  by_user uuid default auth.uid(),
  by_name text,
  kind text not null,          -- 'job' | 'result' | 'property'
  what text not null
);
create index if not exists property_events_prop on property_events (property_id, at desc);
alter table property_events enable row level security;
drop policy if exists read on property_events;
create policy read on property_events for select
  using (company_id in (select my_company_ids()) and exists (select 1 from properties p where p.id = property_id));
grant select on property_events to authenticated;        -- written only by triggers

create or replace function who_am_i(p_company uuid) returns text
language sql stable security definer set search_path = public as $$
  select name from inspectors where user_id = auth.uid() and company_id = p_company limit 1
$$;

create or replace function ev_job_type(t text) returns text language sql immutable as $$
  select case t when 'annual' then 'Annual inspection' when 'pre_tenancy' then 'Lease inspection' when 'sale' then 'Sale inspection'
    when 'install' then 'Install' when 'callout' then 'Breakdown' when 'work_order' then 'Work order' when 'upgrade' then 'Upgrade' else coalesce(t, 'Job') end
$$;

create or replace function jobs_events() returns trigger
language plpgsql security definer set search_path = public as $$
declare ev text[] := '{}'; ins_old text; ins_new text; kinds text[] := '{}'; e int;
  fmt constant text := 'Dy DD Mon YYYY';
begin
  select name into ins_new from inspectors where id = new.inspector_id;
  if tg_op = 'INSERT' then
    ev := ev || (ev_job_type(new.job_type) || ' added' || coalesce(' – ' || nullif(new.notes, ''), '')); kinds := kinds || 'job'::text;
    if new.inspector_id is not null and new.scheduled_start is not null then
      ev := ev || ('Booked – ' || coalesce(ins_new, '?') || ' on ' || to_char(new.scheduled_start, fmt)); kinds := kinds || 'job'::text;
    end if;
  else
    select name into ins_old from inspectors where id = old.inspector_id;
    -- booking changes (date compared by day; times don't matter)
    if (old.inspector_id is not null and old.scheduled_start is not null) or (new.inspector_id is not null and new.scheduled_start is not null) then
      if new.inspector_id is null or new.scheduled_start is null then
        if new.status::text not in ('cancelled') then
          ev := ev || ('Unbooked – was ' || coalesce(ins_old, '?') || ' on ' || to_char(old.scheduled_start, fmt)); kinds := kinds || 'job'::text;
        end if;
      elsif old.inspector_id is null or old.scheduled_start is null then
        ev := ev || ('Booked – ' || coalesce(ins_new, '?') || ' on ' || to_char(new.scheduled_start, fmt)); kinds := kinds || 'job'::text;
      elsif old.inspector_id is distinct from new.inspector_id or old.scheduled_start::date is distinct from new.scheduled_start::date then
        ev := ev || ('Rescheduled – ' || coalesce(ins_old, '?') || ' on ' || to_char(old.scheduled_start, fmt) || ' → '
                     || coalesce(ins_new, '?') || ' on ' || to_char(new.scheduled_start, fmt)); kinds := kinds || 'job'::text;
      end if;
    end if;
    if new.status::text = 'cancelled' and old.status::text <> 'cancelled' then
      ev := ev || (ev_job_type(new.job_type) || ' cancelled'); kinds := kinds || 'job'::text;
    end if;
    if new.status::text = 'no_access' and old.status::text <> 'no_access' then
      ev := ev || ('No access' || coalesce(' – ' || nullif(new.outcome_notes, ''), '') || coalesce(' (' || ins_new || ')', '')); kinds := kinds || 'result'::text;
    end if;
    if new.status::text = 'completed' and old.status::text <> 'completed' then
      ev := ev || ('Inspected – ' || case new.outcome when 'compliant' then 'Compliant' when 'non_compliant' then 'Non-compliant' else coalesce(new.outcome, '') end
                   || coalesce(' (' || ins_new || ')', '')); kinds := kinds || 'result'::text;
    end if;
    if new.approved_at is not null and old.approved_at is null then
      ev := ev || (case when new.status::text = 'no_access' then 'No access dealt with' else 'Approved' end); kinds := kinds || 'result'::text;
    elsif new.approved_at is null and old.approved_at is not null then
      ev := ev || 'Approval undone'::text; kinds := kinds || 'result'::text;
    end if;
  end if;
  for e in 1 .. coalesce(array_length(ev, 1), 0) loop
    insert into property_events (company_id, property_id, job_id, by_name, kind, what)
    values (new.company_id, new.property_id, new.id, who_am_i(new.company_id), kinds[e], ev[e]);
  end loop;
  return new;
end $$;
drop trigger if exists jobs_events on jobs;
create trigger jobs_events after insert or update of status, inspector_id, scheduled_start, approved_at on jobs
  for each row execute function jobs_events();

create or replace function properties_events() returns trigger
language plpgsql security definer set search_path = public as $$
declare ev text[] := '{}'; a text; b text; e int;
begin
  if old.key_number is distinct from new.key_number then
    ev := ev || ('Key number: ' || coalesce(nullif(old.key_number, ''), '(none)') || ' → ' || coalesce(nullif(new.key_number, ''), '(none)')); end if;
  if old.owner_name is distinct from new.owner_name then
    ev := ev || ('Owner: ' || coalesce(nullif(old.owner_name, ''), '(none)') || ' → ' || coalesce(nullif(new.owner_name, ''), '(none)')); end if;
  if old.client_id is distinct from new.client_id then
    select name into a from clients where id = old.client_id; select name into b from clients where id = new.client_id;
    ev := ev || ('Client: ' || coalesce(a, '(none)') || ' → ' || coalesce(b, '(none)')); end if;
  if old.address_line is distinct from new.address_line or old.suburb is distinct from new.suburb then
    ev := ev || ('Address: ' || old.address_line || ', ' || old.suburb || ' → ' || new.address_line || ', ' || new.suburb); end if;
  if old.active is distinct from new.active then
    ev := ev || (case when new.active then 'Property re-activated' else 'Property made inactive' end); end if;
  for e in 1 .. coalesce(array_length(ev, 1), 0) loop
    insert into property_events (company_id, property_id, by_name, kind, what)
    values (new.company_id, new.id, who_am_i(new.company_id), 'property', ev[e]);
  end loop;
  return new;
end $$;
drop trigger if exists properties_events on properties;
create trigger properties_events after update of key_number, owner_name, client_id, address_line, suburb, active on properties
  for each row execute function properties_events();

-- ===== history so far (from existing jobs) – only if nothing has been logged yet =====
do $$ begin
if not exists (select 1 from property_events) then
  insert into property_events (company_id, property_id, job_id, at, by_user, by_name, kind, what)
  select j.company_id, j.property_id, j.id, x.at, null, x.who, x.kind, x.what
  from jobs j left join inspectors i on i.id = j.inspector_id,
  lateral (values
    (case when j.status::text = 'completed' then coalesce(j.completed_at, j.scheduled_start) end, i.name, 'result',
     'Inspected – ' || case j.outcome when 'compliant' then 'Compliant' when 'non_compliant' then 'Non-compliant' else coalesce(j.outcome, 'done') end || coalesce(' (' || i.name || ')', '')),
    (case when j.status::text = 'no_access' then coalesce(j.completed_at, j.scheduled_start, j.created_at) end, i.name, 'result',
     'No access' || coalesce(' – ' || nullif(j.outcome_notes, ''), '') || coalesce(' (' || i.name || ')', '')),
    (case when j.status::text = 'cancelled' then coalesce(j.scheduled_start, j.created_at) end, null, 'job', ev_job_type(j.job_type) || ' cancelled'),
    (case when j.status::text in ('booked', 'in_progress') and j.inspector_id is not null and j.scheduled_start is not null then j.created_at end, null, 'job',
     'Booked – ' || coalesce(i.name, '?') || ' on ' || to_char(j.scheduled_start, 'Dy DD Mon YYYY')),
    (j.approved_at, null, 'result', case when j.status::text = 'no_access' then 'No access dealt with' else 'Approved' end)
  ) x(at, who, kind, what)
  where x.at is not null;
end if;
end $$;
