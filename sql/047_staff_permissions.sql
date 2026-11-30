-- Staff, logins & permissions
-- * inspectors is now the one staff table (office staff too). admin_staff rows move in; admin_staff is dropped.
-- * Permissions are ticks on the staff row (perms): inspect · office · accounts · staff · owner (owner = everything).
-- * A login reaches a company only with BOTH a membership and an active, linked staff row.
--   Removing access (untick Active) deletes the membership → locked out on the next request. The staff row stays for history.
-- * Logins are linked only by accepting an invite (accept_invite), never chosen by the user.
-- * RLS uses perm_companies('{office}') etc. inside "company_id in (select …)" so Postgres works it out once per query, not per row.

begin;

-- ===== 1. staff columns =====
alter table inspectors add column if not exists perms text[] not null default '{inspect}';
alter table inspectors drop constraint if exists inspectors_perms_check;
alter table inspectors add constraint inspectors_perms_check
  check (perms <@ array['inspect','office','accounts','staff','owner']);
create unique index if not exists inspectors_one_login_per_company on inspectors (company_id, user_id) where user_id is not null;

-- ===== 2. move admin_staff in, then drop it =====
do $$ begin
  if to_regclass('public.admin_staff') is not null then
    insert into inspectors (company_id, name, first_name, last_name, email, phone, active, user_id, perms, created_at)
    select a.company_id, trim(a.first_name || ' ' || coalesce(a.last_name, '')), a.first_name, a.last_name, a.email, a.phone,
           a.active, a.user_id, '{office}', a.created_at
    from admin_staff a
    where not exists (select 1 from inspectors i where i.company_id = a.company_id and a.user_id is not null and i.user_id = a.user_id);
    drop table admin_staff;
  end if;
end $$;

-- ===== 3. every existing login gets a staff row (by role), so nobody is locked out =====
update inspectors s set perms = case m.role when 'owner' then '{owner,office,accounts,staff}'::text[]
                                            when 'admin' then '{office,accounts,staff}' when 'scheduler' then '{office}' else '{inspect}' end
                                || case when m.role in ('owner','admin','scheduler') and s.perms @> '{inspect}' then '{inspect}'::text[] else '{}' end
from memberships m where m.company_id = s.company_id and m.user_id = s.user_id and s.perms = '{inspect}';
insert into inspectors (company_id, user_id, name, first_name, last_name, email, active, perms)
select m.company_id, m.user_id, coalesce(nullif(trim(m.full_name), ''), split_part(u.email, '@', 1)),
       split_part(coalesce(nullif(trim(m.full_name), ''), split_part(u.email, '@', 1)), ' ', 1),
       nullif(trim(substr(trim(coalesce(m.full_name, '')), length(split_part(trim(coalesce(m.full_name, '')), ' ', 1)) + 1)), ''),
       u.email, true,
       case m.role when 'owner' then '{owner,office,accounts,staff}'::text[] when 'admin' then '{office,accounts,staff}'
                   when 'scheduler' then '{office}' else '{inspect}' end
from memberships m join auth.users u on u.id = m.user_id
where not exists (select 1 from inspectors s where s.company_id = m.company_id and s.user_id = m.user_id);

-- ===== 4. permission helpers =====
-- companies where I have any of these permissions (owner counts as all)
create or replace function perm_companies(ps text[]) returns setof uuid
language sql stable security definer set search_path = public as $$
  select s.company_id from inspectors s
  join memberships m on m.company_id = s.company_id and m.user_id = s.user_id
  where s.user_id = auth.uid() and s.active and s.perms && (ps || '{owner}'::text[])
$$;
-- my permissions in one company (empty if no access)
create or replace function perms_in(c uuid) returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce((select s.perms from inspectors s join memberships m on m.company_id = s.company_id and m.user_id = s.user_id
                   where s.company_id = c and s.user_id = auth.uid() and s.active), '{}')
$$;
create or replace function has_perm(c uuid, p text) returns boolean
language sql stable security definer set search_path = public as $$
  select c in (select perm_companies(array[p]))
$$;
-- my own staff row(s) – used for "inspectors see only their own jobs"
create or replace function my_staff_ids() returns setof uuid
language sql stable security definer set search_path = public as $$
  select s.id from inspectors s
  join memberships m on m.company_id = s.company_id and m.user_id = s.user_id
  where s.user_id = auth.uid() and s.active
$$;
grant execute on function perm_companies(text[]), perms_in(uuid), has_perm(uuid, text), my_staff_ids() to authenticated;

-- ===== 5. row level security, by permission =====
do $$
declare t text; p record;
begin
  -- clear the old "any member can do anything" policies
  for p in select tablename, policyname from pg_policies where schemaname = 'public'
    and tablename in ('clients','properties','alarms','jobs','alarm_checks','certificates','invoices','tenancies','inspectors',
                      'inspector_days','suburb_areas','messages','templates','price_items','tenant_changes','companies','memberships')
  loop execute format('drop policy %I on %I', p.policyname, p.tablename); end loop;
end $$;

-- readable by any member of the company
create policy read on clients        for select using (company_id in (select my_company_ids()));
create policy read on inspectors     for select using (company_id in (select my_company_ids()));
create policy read on inspector_days for select using (company_id in (select my_company_ids()));
create policy read on suburb_areas   for select using (company_id in (select my_company_ids()));
create policy read on price_items    for select using (company_id in (select my_company_ids()));
create policy read on templates      for select using (company_id in (select my_company_ids()));
create policy read on companies      for select using (id in (select my_company_ids()));

-- office / accounts read everything; inspectors only what belongs to their own jobs
create policy read on jobs for select using (company_id in (select perm_companies('{office,accounts}'))
  or inspector_id in (select my_staff_ids()));
create policy read on properties for select using (company_id in (select perm_companies('{office,accounts}'))
  or id in (select j.property_id from jobs j where j.inspector_id in (select my_staff_ids())));
create policy read on alarms for select using (company_id in (select perm_companies('{office,accounts}'))
  or property_id in (select j.property_id from jobs j where j.inspector_id in (select my_staff_ids())));
create policy read on tenancies for select using (company_id in (select perm_companies('{office,accounts}'))
  or property_id in (select j.property_id from jobs j where j.inspector_id in (select my_staff_ids())));
create policy read on alarm_checks for select using (company_id in (select perm_companies('{office,accounts}'))
  or job_id in (select j.id from jobs j where j.inspector_id in (select my_staff_ids())));
create policy read on certificates for select using (company_id in (select perm_companies('{office,accounts}'))
  or job_id in (select j.id from jobs j where j.inspector_id in (select my_staff_ids())));
create policy read on invoices       for select using (company_id in (select perm_companies('{office,accounts}')));
create policy read on messages       for select using (company_id in (select perm_companies('{office}')));
create policy read on tenant_changes for select using (company_id in (select perm_companies('{office}')));

-- Office work: booking, clients, properties, tenants, messages, approving
do $$
declare t text;
begin
  foreach t in array array['clients','properties','alarms','jobs','alarm_checks','certificates','tenancies','suburb_areas','messages'] loop
    execute format($p$create policy office_write on %I for all
      using (company_id in (select perm_companies('{office}'))) with check (company_id in (select perm_companies('{office}')))$p$, t);
  end loop;
end $$;
-- inspectors may update their own jobs (route order, no access) – which columns is limited by a trigger below
create policy own_jobs on jobs for update using (inspector_id in (select my_staff_ids())) with check (inspector_id in (select my_staff_ids()));
-- availability: office (booking) or staff managers
create policy write on inspector_days for all using (company_id in (select perm_companies('{office,staff}')))
  with check (company_id in (select perm_companies('{office,staff}')));
-- message templates = office; document wording (channel 'doc') = accounts
create policy write on templates for all
  using ((channel = 'doc' and company_id in (select perm_companies('{accounts}'))) or (channel <> 'doc' and company_id in (select perm_companies('{office}'))))
  with check ((channel = 'doc' and company_id in (select perm_companies('{accounts}'))) or (channel <> 'doc' and company_id in (select perm_companies('{office}'))));
-- Accounts & settings: invoices, prices, company details
create policy accounts_write on invoices for all using (company_id in (select perm_companies('{accounts}'))) with check (company_id in (select perm_companies('{accounts}')));
create policy accounts_write on price_items for all using (company_id in (select perm_companies('{accounts}'))) with check (company_id in (select perm_companies('{accounts}')));
create policy accounts_update on companies for update using (id in (select perm_companies('{accounts}'))) with check (id in (select perm_companies('{accounts}')));
-- Manage staff: add / edit staff rows (rules on who may change what are in the trigger below). No deleting – history.
create policy staff_insert on inspectors for insert with check (company_id in (select perm_companies('{staff}')));
create policy staff_update on inspectors for update using (company_id in (select perm_companies('{staff}'))) with check (company_id in (select perm_companies('{staff}')));
-- memberships: your own, or all of the company's if you manage staff. Written only by the functions here.
create policy read on memberships for select using (user_id = auth.uid() or company_id in (select perm_companies('{staff}')));
revoke insert, update, delete on memberships from authenticated;

-- ===== 6. staff rules (only for requests from the app – our own functions run as the owner and skip the checks) =====
-- is there another owner who can log in?
create or replace function other_owner_exists(c uuid, not_staff uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from inspectors o join memberships m on m.company_id = o.company_id and m.user_id = o.user_id
                 where o.company_id = c and o.id <> not_staff and o.active and o.perms @> '{owner}')
$$;
-- runs as the caller: current_user is 'authenticated' for app requests, the owner inside our own security-definer functions
create or replace function staff_guard() returns trigger
language plpgsql set search_path = public as $$
declare mine text[]; owner boolean; added text[];
begin
  if tg_op = 'UPDATE' and new.company_id <> old.company_id then raise exception 'Staff can''t be moved to another company'; end if;
  -- never leave a company without an owner who can log in
  if tg_op = 'UPDATE' and old.active and old.user_id is not null and old.perms @> '{owner}'
     and not (new.active and new.perms @> '{owner}' and new.user_id is not distinct from old.user_id)
     and not other_owner_exists(old.company_id, old.id) then
    raise exception 'You can''t remove the last owner';
  end if;
  if current_user not in ('authenticated', 'anon') then return new; end if;

  mine := perms_in(new.company_id); owner := mine @> '{owner}';
  if not (owner or mine @> '{staff}') then raise exception 'You don''t have permission to manage staff'; end if;
  if tg_op = 'INSERT' and new.user_id is not null or tg_op = 'UPDATE' and new.user_id is distinct from old.user_id then
    raise exception 'Logins are linked by sending an invite';
  end if;
  if tg_op = 'UPDATE' and old.user_id = auth.uid() and old.active and not new.active then
    raise exception 'You can''t remove your own access';
  end if;
  if not owner and (new.perms && '{owner,staff}' or tg_op = 'UPDATE' and old.perms && '{owner,staff}') then
    raise exception 'Only an owner can change owners or staff managers';
  end if;
  added := array(select unnest(new.perms) except select unnest(case when tg_op = 'UPDATE' then old.perms else '{}' end));
  if not owner and not (mine @> added) then raise exception 'You can''t give a permission you don''t have'; end if;
  return new;
end $$;
drop trigger if exists staff_guard on inspectors;
create trigger staff_guard before insert or update on inspectors for each row execute function staff_guard();

-- untick Active = remove access: delete the login's membership and any unused invites
create or replace function staff_deactivated() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.active and not new.active then
    if new.user_id is not null then delete from memberships where company_id = new.company_id and user_id = new.user_id; end if;
    delete from staff_invites where staff_id = new.id and accepted_at is null;
  end if;
  return new;
end $$;

-- inspectors editing their own jobs: only route order and "no access"
create or replace function jobs_inspector_limits() returns trigger
language plpgsql set search_path = public as $$
declare keep text[] := array['route_order','status','outcome','outcome_notes'];
begin
  if current_user not in ('authenticated', 'anon') then return new; end if;
  if has_perm(old.company_id, 'office') then return new; end if;
  if (to_jsonb(new) - keep) <> (to_jsonb(old) - keep) or new.status not in ('booked','in_progress','no_access') then
    raise exception 'Only the office can change this job';
  end if;
  return new;
end $$;
drop trigger if exists jobs_inspector_limits on jobs;
create trigger jobs_inspector_limits before update on jobs for each row execute function jobs_inspector_limits();

-- ===== 7. invites =====
create table if not exists staff_invites (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references companies on delete cascade,
  staff_id uuid not null references inspectors on delete cascade,
  email text not null,
  perms text[] not null,
  token uuid not null unique default gen_random_uuid(),
  expires_at timestamptz not null default now() + interval '7 days',
  created_by uuid references auth.users default auth.uid(),
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  accepted_by uuid references auth.users
);
alter table staff_invites enable row level security;
drop policy if exists read on staff_invites;
create policy read on staff_invites for select using (company_id in (select perm_companies('{staff}')));
grant select on staff_invites to authenticated;     -- written only by the functions below

drop trigger if exists staff_deactivated on inspectors;
create trigger staff_deactivated after update of active on inspectors for each row execute function staff_deactivated();

-- Send invite: checks the sender may give this person's permissions, returns the one-off token for the email link
create or replace function send_staff_invite(p_staff uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare s inspectors; mine text[]; tok uuid;
begin
  select * into s from inspectors where id = p_staff;
  if s.id is null or not has_perm(s.company_id, 'staff') then raise exception 'You don''t have permission to manage staff'; end if;
  if not s.active then raise exception 'Tick Active before sending an invite'; end if;
  if coalesce(trim(s.email), '') = '' then raise exception 'Add an email address first'; end if;
  if s.user_id = auth.uid() then raise exception 'You''re already signed in as this person'; end if;
  mine := perms_in(s.company_id);
  if not mine @> '{owner}' and (s.perms && '{owner,staff}' or not mine @> s.perms) then
    raise exception 'You can''t give a permission you don''t have';
  end if;
  delete from staff_invites where staff_id = s.id and accepted_at is null;
  insert into staff_invites (company_id, staff_id, email, perms) values (s.company_id, s.id, lower(trim(s.email)), s.perms)
    returning token into tok;
  return tok;
end $$;

-- Accept: token must be unused and in date, and the signed-in (verified) email must match. Company comes from the invite only.
create or replace function accept_invite(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare i staff_invites; s inspectors; e text;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  select * into i from staff_invites where token = p_token for update;
  if i.id is null or i.accepted_at is not null then raise exception 'This invite has already been used or was cancelled – ask the office to send a new one'; end if;
  if i.expires_at < now() then raise exception 'This invite has expired – ask the office to send a new one'; end if;
  select lower(email) into e from auth.users where id = auth.uid() and email_confirmed_at is not null;
  if e is distinct from i.email then raise exception 'This invite was sent to %, but you are signed in as %', i.email, coalesce(e, 'an unconfirmed email'); end if;
  select * into s from inspectors where id = i.staff_id and company_id = i.company_id;
  if s.id is null or not s.active then raise exception 'This invite was cancelled – ask the office to send a new one'; end if;
  if exists (select 1 from inspectors where company_id = i.company_id and user_id = auth.uid() and id <> s.id) then
    raise exception 'This login is already linked to another staff member in this company';
  end if;
  update inspectors set user_id = auth.uid() where id = s.id;
  insert into memberships (company_id, user_id, role, full_name)
    values (i.company_id, auth.uid(), case when s.perms @> '{owner}' then 'owner' when s.perms @> '{staff}' then 'admin'
                                         when s.perms @> '{office}' then 'scheduler' else 'technician' end::member_role, s.name)
    on conflict (company_id, user_id) do nothing;
  update staff_invites set accepted_at = now(), accepted_by = auth.uid() where id = i.id;
  return jsonb_build_object('company', (select name from companies where id = i.company_id), 'perms', s.perms);
end $$;
revoke execute on function send_staff_invite(uuid), accept_invite(uuid) from public;
grant execute on function send_staff_invite(uuid), accept_invite(uuid) to authenticated;

-- ===== 8. new companies: the creator becomes an owner staff member =====
create or replace function create_company(company_name text, your_name text)
returns uuid language plpgsql security definer set search_path = public as $$
declare new_id uuid;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  insert into companies (name) values (company_name) returning id into new_id;
  insert into memberships (company_id, user_id, role, full_name) values (new_id, auth.uid(), 'owner', your_name);
  insert into inspectors (company_id, user_id, name, first_name, last_name, email, perms)
  values (new_id, auth.uid(), trim(your_name), split_part(trim(your_name), ' ', 1),
          nullif(trim(substr(trim(your_name), length(split_part(trim(your_name), ' ', 1)) + 1)), ''),
          (select email from auth.users where id = auth.uid()), '{owner,office,accounts,staff}');
  return new_id;
end $$;

-- ===== 9. certificate numbers: office or inspectors only =====
create or replace function next_cert_number(p_company uuid) returns text
language plpgsql security definer set search_path = public as $$
declare n int; code text;
begin
  if p_company not in (select perm_companies('{office,inspect}')) then raise exception 'Not your company'; end if;
  update companies set cert_seq = cert_seq + 1 where id = p_company returning cert_seq, upper(coalesce(sender_code, 'C')) into n, code;
  return code || '-' || lpad(n::text, 5, '0');
end $$;

-- ===== 10. complete_job now runs with full rights but checks it's the office or the job's own inspector =====
create or replace function complete_job(p_job uuid, p_items jsonb, p_outcome text, p_extra jsonb)
returns text language plpgsql security definer set search_path = public as $$
declare j record; it jsonb; aid uuid; cert text;
begin
  select * into j from jobs where id = p_job;
  if j.id is null then raise exception 'Job not found'; end if;
  if not (has_perm(j.company_id, 'office') or j.inspector_id in (select my_staff_ids())) then
    raise exception 'This job isn''t yours'; end if;
  if j.locked or j.approved_at is not null then raise exception 'This job has been approved by the office and can no longer be changed'; end if;
  -- editing a completed (not yet approved) job: replace what was recorded before
  if (p_extra->>'inspected_on')::date > (now() at time zone 'Australia/Brisbane')::date then
    raise exception 'The inspection date can''t be in the future'; end if;
  delete from alarm_checks where job_id = p_job;
  if p_outcome not in ('compliant', 'non_compliant') then raise exception 'Outcome must be compliant or non_compliant'; end if;

  for it in select * from jsonb_array_elements(coalesce(p_items, '[]')) loop
    aid := nullif(it->>'alarm_id', '')::uuid;
    if aid is null then                                  -- newly added item
      insert into alarms (company_id, property_id, location, sensor_type, power_source, manufacture_date, active)
      values (j.company_id, j.property_id, it->>'location', it->>'device_type', nullif(it->>'power_source', ''),
              nullif(it->>'manufacture_date', '')::date, coalesce(it->>'action', '') <> 'Missing')
      returning id into aid;
    else
      update alarms set
        sensor_type      = coalesce(nullif(it->>'device_type', ''), sensor_type),
        manufacture_date = coalesce(nullif(it->>'manufacture_date', '')::date, manufacture_date),
        power_source     = coalesce(nullif(it->>'power_source', ''), power_source),
        active           = coalesce(it->>'action', '') <> 'Missing'
      where id = aid and property_id = j.property_id;
    end if;
    insert into alarm_checks (company_id, job_id, alarm_id, tested_ok, cleaned, replaced_alarm, in_date, photo_path,
                              action, replace_reason, action_price, quote, quote_price)
    select j.company_id, p_job, al.id, it->>'action' in ('Serviced','Replaced','Moved'), it->>'action' in ('Serviced','Replaced','Moved'),
           it->>'action' = 'Replaced', al.expiry_date >= current_date, it->>'photo_path',
           nullif(it->>'action', ''), nullif(it->>'replace_reason', ''),
           coalesce((select price from price_items where company_id = j.company_id and kind = 'replace_reason' and name = it->>'replace_reason' and it->>'action' = 'Replaced'),
                    (select price from price_items where company_id = j.company_id and kind = 'action' and name = it->>'action')),
           nullif(it->>'quote', ''),  (select price from price_items where company_id = j.company_id and kind = 'quote' and name = it->>'quote')
    from alarms al where al.id = aid;
  end loop;

  update properties set
    ceiling_access = coalesce(nullif(p_extra->>'ceiling_access', ''), ceiling_access),
    storeys        = coalesce(nullif(p_extra->>'storeys', '')::int, storeys),
    bedrooms       = coalesce(nullif(p_extra->>'bedrooms', '')::int, bedrooms)
  where id = j.property_id;

  update jobs set status = 'completed', completed_at = case when nullif(p_extra->>'inspected_on', '') is not null       -- date chosen by the inspector
        then ((p_extra->>'inspected_on')::date + (now() at time zone 'Australia/Brisbane')::time) at time zone 'Australia/Brisbane'
        else coalesce(case when j.status = 'completed' then j.completed_at end, now()) end,
    outcome = p_outcome,
    outcome_notes = nullif(p_extra->>'comment', ''), comment_photo = nullif(p_extra->>'comment_photo', ''),
    blind_cleats = nullif(p_extra->>'blind_cleats', ''), blind_cleats_needed = nullif(p_extra->>'blind_cleats_needed', '')::int,
    safety_switch = nullif(p_extra->>'safety_switch', ''), safety_switch_notes = nullif(p_extra->>'safety_switch_notes', '')
  where id = p_job;

  select number into cert from certificates where job_id = p_job;
  if cert is null then
    cert := next_cert_number(j.company_id);
    insert into certificates (company_id, job_id, number, compliant) values (j.company_id, p_job, cert, p_outcome = 'compliant');
  else
    update certificates set compliant = p_outcome = 'compliant', issued_at = now() where job_id = p_job;
  end if;
  return cert;
end $$;
revoke execute on function complete_job(uuid, jsonb, text, jsonb) from public;
grant execute on function complete_job(uuid, jsonb, text, jsonb) to authenticated;

commit;
