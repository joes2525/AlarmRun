-- Key numbers + key lists to agencies (one list per agency, per inspector, per day),
-- queued for 7am two business days before (weekends + Qld public holidays skipped).
-- Changes after a list has gone out → "UPDATED" list: new keys first, then the ones already requested.

alter table properties add column if not exists key_number text;
alter table clients add column if not exists key_list_email text;     -- blank → billing email
alter table messages add column if not exists client_id uuid references clients on delete cascade;
alter table messages add column if not exists inspector_id uuid references inspectors on delete set null;
alter table messages add column if not exists meta jsonb;               -- key lists: {"keys": ["480 - 1/36 Freestone Drive, UPPER COOMERA", …]}
create index if not exists messages_keylist on messages (client_id, inspector_id, for_date) where kind like 'key_list%';

-- ===== Queensland public holidays (statewide, weekdays matter). Top up each year. =====
create table if not exists public_holidays (day date primary key, name text not null);
alter table public_holidays enable row level security;
drop policy if exists read_all on public_holidays;
create policy read_all on public_holidays for select using (true);
grant select on public_holidays to authenticated, anon;
insert into public_holidays values
 ('2026-01-01','New Year''s Day'), ('2026-01-26','Australia Day'), ('2026-04-03','Good Friday'), ('2026-04-04','Day after Good Friday'),
 ('2026-04-06','Easter Monday'), ('2026-04-25','Anzac Day'), ('2026-05-04','Labour Day'), ('2026-10-05','King''s Birthday'),
 ('2026-12-25','Christmas Day'), ('2026-12-26','Boxing Day'), ('2026-12-28','Boxing Day (substitute)'),
 ('2027-01-01','New Year''s Day'), ('2027-01-26','Australia Day'), ('2027-03-26','Good Friday'), ('2027-03-27','Day after Good Friday'),
 ('2027-03-29','Easter Monday'), ('2027-04-26','Anzac Day (observed)'), ('2027-05-03','Labour Day'), ('2027-10-04','King''s Birthday'),
 ('2027-12-27','Christmas Day (substitute)'), ('2027-12-28','Boxing Day (substitute)')
on conflict (day) do nothing;

create or replace function business_days_before(d date, n int) returns date
language plpgsql stable set search_path = public as $$
declare x date := d; left_ int := n;
begin
  while left_ > 0 loop
    x := x - 1;
    if extract(isodow from x) < 6 and not exists (select 1 from public_holidays where day = x) then left_ := left_ - 1; end if;
  end loop;
  return x;
end $$;

-- ===== templates =====
insert into templates (company_id, kind, channel, name, subject, body)
select c.id, v.kind, 'email', v.name, v.subject, v.body from companies c, (values
 ('key_list', 'Key list (to agency)', '{Agency}/{Sender code} Key List - {Visit date short} - {Inspector}',
  E'Hi {Agency},\n\nWe have scheduled some compliance inspections for {Visit date}, and need to collect keys. We would like to collect them either from you the day prior to the inspections or from a lockbox the morning of the inspections. Please see the list below for key numbers and properties.\n\n{Key list}\n\nIf there are any issues with the keys please let us know.\n\nThank you\n\n{Company}'),
 ('key_list_updated', 'Key list – updated (to agency)', '{Agency}/{Sender code} Key List - {Visit date short} - {Inspector} - UPDATED',
  E'Hi {Agency},\n\nWe have scheduled some more compliance inspections for {Visit date}, and need to collect keys. Please see the list below for key numbers and properties.\n\n{Key list}\n\nAs we have requested some keys for this date already, please add the new ones in ready to be collected too. I have listed the keys we previously requested below.\n\n{Previous keys}\n{Keys no longer needed}\nIf there are any issues with the keys please let us know.\n\nThank you\n\n{Company}')
) v(kind, name, subject, body)
on conflict (company_id, kind, channel) do nothing;

-- ===== build / update the list for one agency + inspector + day =====
create or replace function refresh_key_list(p_company uuid, p_client uuid, p_inspector uuid, p_day date)
returns void language plpgsql security definer set search_path = public as $$
declare
  cl record; co record; tpl record; ins_name text; cur text[]; sent text[]; new_ text[]; prev text[]; gone text[];
  k text; vars jsonb; send_at timestamptz;
begin
  if p_client is null or p_inspector is null or p_day is null
     or p_day < (now() at time zone 'Australia/Brisbane')::date then return; end if;
  select * into cl from clients where id = p_client;
  if cl.type is distinct from 'agency' then return; end if;

  -- keys for this agency, inspector and day (completed / no access still count – they were collected)
  select coalesce(array_agg(line order by sortkey), '{}') into cur from (
    select coalesce(nullif(trim(pr.key_number), ''), 'NO KEY NO.') || ' - ' || pr.address_line || ', ' || pr.suburb as line,
           lpad(coalesce(substring(pr.key_number from '\d+'), '999999'), 6, '0') || coalesce(pr.key_number, '') || pr.address_line as sortkey
    from jobs j join properties pr on pr.id = j.property_id
    where j.company_id = p_company and j.inspector_id = p_inspector and j.scheduled_start::date = p_day
      and pr.client_id = p_client and j.status not in ('to_book', 'cancelled')) x;

  select coalesce(array_agg(distinct e), '{}') into sent
  from messages m, jsonb_array_elements_text(m.meta->'keys') e
  where m.client_id = p_client and m.inspector_id = p_inspector and m.for_date = p_day
    and m.kind like 'key_list%' and m.status = 'sent';

  -- anything not yet sent is rebuilt from scratch
  delete from messages
  where client_id = p_client and inspector_id = p_inspector and for_date = p_day and kind like 'key_list%' and status in ('queued', 'failed');

  if cardinality(sent) = 0 then
    if cardinality(cur) = 0 then return; end if;
    k := 'key_list'; new_ := cur; prev := '{}'; gone := '{}';
    send_at := next_send_slot(greatest(now(), (business_days_before(p_day, 2) + time '07:00') at time zone 'Australia/Brisbane'));
  else
    select coalesce(array_agg(x order by x), '{}') into new_ from unnest(cur) x where x <> all(sent);
    select coalesce(array_agg(x), '{}') into prev from unnest(cur) x where x = any(sent);
    select coalesce(array_agg(x order by x), '{}') into gone from unnest(sent) x where x <> all(cur);
    if cardinality(new_) = 0 and cardinality(gone) = 0 then return; end if;
    k := 'key_list_updated';
    send_at := next_send_slot(greatest(now(), (business_days_before(p_day, 2) + time '07:00') at time zone 'Australia/Brisbane'));
  end if;

  select c.name, coalesce(c.sender_name, c.name) as sender, upper(coalesce(c.sender_code, '')) as code into co from companies c where c.id = p_company;
  select coalesce(nullif(known_as, ''), first_name, name) into ins_name from inspectors where id = p_inspector;
  select * into tpl from templates where company_id = p_company and kind = k and channel = 'email';
  vars := jsonb_build_object('Agency', cl.name, 'Sender code', co.code, 'Company', co.sender, 'Inspector', coalesce(ins_name, ''),
    'Visit date', to_char(p_day, 'FMDay, FMMonth FMDDth'), 'Visit date short', to_char(p_day, 'DD/MM/YYYY'),
    'Key list', case when cardinality(new_) = 0 then '(no new keys)' else array_to_string(new_, E'\n') end,
    'Previous keys', array_to_string(prev, E'\n'),
    'Keys no longer needed', case when cardinality(gone) = 0 then '' else E'\nThese keys are no longer needed:\n\n' || array_to_string(gone, E'\n') || E'\n' end);

  insert into messages (company_id, kind, channel, client_id, inspector_id, to_name, to_address, subject, body, for_date, send_after, status, error, meta)
  values (p_company, k, 'email', p_client, p_inspector, cl.name, coalesce(nullif(cl.key_list_email, ''), cl.billing_email),
    fill_template(coalesce(tpl.subject, '{Agency} Key List - {Visit date short}'), vars),
    fill_template(coalesce(tpl.body, E'Hi {Agency},\n\nKeys needed for {Visit date}:\n\n{Key list}\n\n{Company}'), vars),
    p_day, send_at,
    case when coalesce(nullif(cl.key_list_email, ''), cl.billing_email) is null then 'failed' else 'queued' end,
    case when coalesce(nullif(cl.key_list_email, ''), cl.billing_email) is null then 'No key list or billing email for this agency' end,
    jsonb_build_object('keys', to_jsonb(cur)));
end $$;

-- ===== keep lists in step with bookings =====
create or replace function jobs_key_list() returns trigger
language plpgsql security definer set search_path = public as $$
declare oc uuid; nc uuid;
begin
  if tg_op in ('UPDATE', 'DELETE') and old.inspector_id is not null and old.scheduled_start is not null then
    select client_id into oc from properties where id = old.property_id;
  end if;
  if tg_op in ('INSERT', 'UPDATE') and new.inspector_id is not null and new.scheduled_start is not null then
    select client_id into nc from properties where id = new.property_id;
  end if;
  if tg_op = 'UPDATE' and oc is not distinct from nc and old.inspector_id is not distinct from new.inspector_id
     and old.scheduled_start::date is not distinct from new.scheduled_start::date
     and (old.status in ('to_book', 'cancelled')) = (new.status in ('to_book', 'cancelled')) then
    return new;                                         -- nothing that affects a key list changed
  end if;
  if oc is not null then perform refresh_key_list(old.company_id, oc, old.inspector_id, old.scheduled_start::date); end if;
  if nc is not null and (oc is distinct from nc or old.inspector_id is distinct from new.inspector_id
                         or old.scheduled_start::date is distinct from new.scheduled_start::date or tg_op = 'INSERT'
                         or (old.status in ('to_book', 'cancelled')) <> (new.status in ('to_book', 'cancelled'))) then
    perform refresh_key_list(new.company_id, nc, new.inspector_id, new.scheduled_start::date);
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists jobs_key_list on jobs;
create trigger jobs_key_list after insert or update of status, inspector_id, scheduled_start, property_id or delete on jobs
  for each row execute function jobs_key_list();

-- key number or agency changed → refresh upcoming lists for that property
create or replace function properties_key_list() returns trigger
language plpgsql security definer set search_path = public as $$
declare g record;
begin
  for g in select distinct j.inspector_id, j.scheduled_start::date as d from jobs j
           where j.property_id = new.id and j.inspector_id is not null and j.scheduled_start >= now() - interval '1 day'
  loop
    if old.client_id is distinct from new.client_id then perform refresh_key_list(new.company_id, old.client_id, g.inspector_id, g.d); end if;
    perform refresh_key_list(new.company_id, new.client_id, g.inspector_id, g.d);
  end loop;
  return new;
end $$;
drop trigger if exists properties_key_list on properties;
create trigger properties_key_list after update of key_number, client_id, address_line, suburb on properties
  for each row when (old.key_number is distinct from new.key_number or old.client_id is distinct from new.client_id
                     or old.address_line is distinct from new.address_line or old.suburb is distinct from new.suburb)
  execute function properties_key_list();

-- lists for jobs already booked ahead
select refresh_key_list(g.company_id, g.client_id, g.inspector_id, g.d)
from (select distinct j.company_id, pr.client_id, j.inspector_id, j.scheduled_start::date as d
      from jobs j join properties pr on pr.id = j.property_id
      where j.inspector_id is not null and j.status = 'booked' and j.scheduled_start::date >= current_date) g;
