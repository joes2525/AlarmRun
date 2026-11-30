-- Master default templates (platform-wide, changed only via SQL by Joe).
-- Each company keeps its own copy. customised = the company's wording differs from the default.
-- Adding a default → every company gets it. Changing a default → updates companies that haven't customised it.
-- "Reset to default" in the app just copies the default back (customised then becomes false automatically).

create table if not exists default_templates (
  kind text not null,
  channel text not null,
  name text not null,
  subject text,
  body text not null,
  updated_at timestamptz not null default now(),
  primary key (kind, channel)
);
alter table default_templates enable row level security;
drop policy if exists read_all on default_templates;
create policy read_all on default_templates for select to authenticated using (true);
grant select on default_templates to authenticated;

alter table templates add column if not exists customised boolean not null default false;

-- seed the defaults from the test company's current wording (SAAU), then anything else that exists
insert into default_templates (kind, channel, name, subject, body)
select distinct on (t.kind, t.channel) t.kind, t.channel, t.name, t.subject, t.body
from templates t join companies c on c.id = t.company_id
order by t.kind, t.channel, (upper(coalesce(c.sender_code, '')) = 'SAAU') desc, t.updated_at desc nulls last
on conflict (kind, channel) do nothing;

-- company copy: work out "customised" whenever its wording changes
create or replace function templates_customised() returns trigger
language plpgsql security definer set search_path = public as $$
declare d record;
begin
  select * into d from default_templates where kind = new.kind and channel = new.channel;
  new.customised := d.kind is not null and (new.subject is distinct from d.subject or new.body is distinct from d.body);
  return new;
end $$;
drop trigger if exists templates_customised on templates;
create trigger templates_customised before insert or update of subject, body on templates
  for each row execute function templates_customised();

-- default added or changed → push to companies (never overwrites customised wording)
create or replace function default_templates_push() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into templates (company_id, kind, channel, name, subject, body)
  select c.id, new.kind, new.channel, new.name, new.subject, new.body from companies c
  on conflict (company_id, kind, channel) do nothing;
  update templates set name = new.name, subject = new.subject, body = new.body, updated_at = now()
  where kind = new.kind and channel = new.channel and not customised
    and (subject is distinct from new.subject or body is distinct from new.body or name is distinct from new.name);
  return new;
end $$;
drop trigger if exists default_templates_push on default_templates;
create trigger default_templates_push after insert or update on default_templates
  for each row execute function default_templates_push();

-- keep updated_at honest when Joe edits a default
create or replace function default_templates_touch() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
drop trigger if exists default_templates_touch on default_templates;
create trigger default_templates_touch before update on default_templates
  for each row execute function default_templates_touch();

-- new companies start with every default
create or replace function companies_default_templates() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into templates (company_id, kind, channel, name, subject, body)
  select new.id, kind, channel, name, subject, body from default_templates
  on conflict (company_id, kind, channel) do nothing;
  return new;
end $$;
drop trigger if exists companies_default_templates on companies;
create trigger companies_default_templates after insert on companies
  for each row execute function companies_default_templates();

-- existing companies: fill any missing templates, then mark which ones are customised
insert into templates (company_id, kind, channel, name, subject, body)
select c.id, d.kind, d.channel, d.name, d.subject, d.body from companies c, default_templates d
on conflict (company_id, kind, channel) do nothing;
update templates t set customised = (t.subject is distinct from d.subject or t.body is distinct from d.body)
from default_templates d where d.kind = t.kind and d.channel = t.channel;

-- To change a default later (example):
--   update default_templates set body = '…' where kind = 'reminder' and channel = 'sms';
-- To add one:
--   insert into default_templates (kind, channel, name, subject, body) values (…);
