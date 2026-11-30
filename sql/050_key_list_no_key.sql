-- Key lists: properties without a key number just show the address (listed last)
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
    select case when nullif(trim(pr.key_number), '') is null then '' else trim(pr.key_number) || ' - ' end || pr.address_line || ', ' || pr.suburb as line,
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

-- rebuild unsent lists with the new format
-- lists for jobs already booked ahead
select refresh_key_list(g.company_id, g.client_id, g.inspector_id, g.d)
from (select distinct j.company_id, pr.client_id, j.inspector_id, j.scheduled_start::date as d
      from jobs j join properties pr on pr.id = j.property_id
      where j.inspector_id is not null and j.status = 'booked' and j.scheduled_start::date >= current_date) g;
