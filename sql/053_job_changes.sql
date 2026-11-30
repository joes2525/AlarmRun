-- Change history for completed jobs (office edits on behalf of inspectors, or inspector re-edits).
-- One row per save: who, when, what changed (+ optional note). Kept on the job; never on certificates.
create table if not exists job_changes (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references companies on delete cascade,
  job_id uuid not null references jobs on delete cascade,
  at timestamptz not null default now(),
  by_user uuid default auth.uid(),
  by_name text,
  what text not null
);
create index if not exists job_changes_job on job_changes (job_id, at);
alter table job_changes enable row level security;
drop policy if exists read on job_changes;
create policy read on job_changes for select
  using (company_id in (select my_company_ids()) and exists (select 1 from jobs j where j.id = job_id));
drop policy if exists add on job_changes;
create policy add on job_changes for insert
  with check (company_id in (select my_company_ids()) and by_user = auth.uid() and exists (select 1 from jobs j where j.id = job_id));
grant select, insert on job_changes to authenticated;      -- no update/delete: history can't be rewritten

-- who: always the logged-in person (name looked up from their staff row)
create or replace function job_changes_who() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.by_user := auth.uid();
  select name into new.by_name from inspectors where user_id = auth.uid() and company_id = new.company_id limit 1;
  new.at := now();
  return new;
end $$;
drop trigger if exists job_changes_who on job_changes;
create trigger job_changes_who before insert on job_changes for each row execute function job_changes_who();
