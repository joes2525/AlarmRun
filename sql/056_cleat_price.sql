-- 056: blind cleats on the invoice – unit price (inc GST) saved on the job when cleats are installed,
-- so later price changes don't alter old invoices. Price comes from Prices → extra 'Blind cleat – installed (each)'.
alter table jobs add column if not exists blind_cleats_price numeric(10,2);

create or replace function jobs_cleat_price() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.blind_cleats is distinct from 'Installed' then new.blind_cleats_price := null;
  elsif new.blind_cleats_price is null then
    new.blind_cleats_price := (select price from price_items where company_id = new.company_id and kind = 'extra'
                                 and name = 'Blind cleat – installed (each)' limit 1);
  end if;
  return new;
end $$;
drop trigger if exists jobs_cleat_price on jobs;
create trigger jobs_cleat_price before insert or update of blind_cleats on jobs for each row execute function jobs_cleat_price();

-- existing jobs with cleats installed get today's price
update jobs j set blind_cleats_price = pi.price from price_items pi
where j.blind_cleats = 'Installed' and j.blind_cleats_price is null
  and pi.company_id = j.company_id and pi.kind = 'extra' and pi.name = 'Blind cleat – installed (each)';

-- Completed page: same view, plus the cleat price at the end
create or replace view completed_summary with (security_invoker = on) as
select j.id, j.company_id, j.property_id, j.status, j.outcome,
       coalesce(j.completed_at, j.scheduled_start) as done_at,
       p.address_line, p.suburb, c.name as agency, i.name as inspector,
       j.blind_cleats, j.blind_cleats_needed, j.safety_switch, j.safety_switch_notes, j.outcome_notes as comment,
       cert.number as certificate, cert.compliant,
       coalesce(ch.items, 0) as items,
       ch.actions,                                     -- e.g. "Serviced ×5, Replaced (Broken) ×1"
       ch.quotes,                                      -- e.g. "Upgrade – Hallway, Replace – Bedroom 2"
       (coalesce(ch.billable, 0) > 0 or coalesce(j.blind_cleats, '') = 'Installed') as has_invoice,
       (coalesce(ch.quoted, 0) > 0 or coalesce(j.blind_cleats, '') = 'Needed') as has_quote,
       j.approved_at, j.blind_cleats_price
from jobs j
join properties p on p.id = j.property_id
left join clients c on c.id = p.client_id
left join inspectors i on i.id = j.inspector_id
left join certificates cert on cert.job_id = j.id
left join lateral (
  select count(*) as items,
         (select string_agg(t.label || ' ×' || t.n, ', ' order by t.n desc) from (
            select coalesce(k2.action, 'No action') || case when k2.action = 'Replaced' and k2.replace_reason is not null then ' (' || k2.replace_reason || ')' else '' end as label,
                   count(*) as n
            from alarm_checks k2 where k2.job_id = j.id group by 1) t) as actions,
         (select string_agg(q.quote || ' – ' || coalesce(a2.location, '?'), ', ')
            from alarm_checks q left join alarms a2 on a2.id = q.alarm_id where q.job_id = j.id and q.quote is not null) as quotes,
         count(*) filter (where k.action = 'Replaced' and coalesce(k.replace_reason, '') <> 'Under warranty') as billable,
         count(*) filter (where k.quote is not null) as quoted
  from alarm_checks k
  where k.job_id = j.id
) ch on true
where j.status in ('completed', 'no_access')
  and j.old_id is null;          -- only jobs done in this system, not imported history
grant select on completed_summary to authenticated;
