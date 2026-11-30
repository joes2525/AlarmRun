-- 055: work orders emailed in (e.g. saau@…) – log of every email received by the inbound-email function
create table if not exists inbound_emails (
  id uuid primary key default gen_random_uuid(),
  company_id uuid references companies on delete cascade,
  resend_id text unique,                 -- stops the same email being processed twice (webhook retries)
  received_at timestamptz default now(),
  from_email text, to_email text, subject text, body text,
  status text,                           -- added · ignored · failed
  detail text,                           -- why ignored / error / what was done
  extracted jsonb,                       -- what the AI read from it
  job_id uuid references jobs on delete set null,
  property_id uuid references properties on delete set null,
  new_property boolean default false
);
alter table inbound_emails enable row level security;
drop policy if exists read on inbound_emails;
create policy read on inbound_emails for select using (company_id in (select perm_companies('{office}')));
grant select on inbound_emails to authenticated;
create index if not exists inbound_emails_company on inbound_emails (company_id, received_at desc);
