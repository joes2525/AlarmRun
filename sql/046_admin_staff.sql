-- ALREADY RUN (30 Nov) – kept so the repo matches the database. 047 moves these rows into inspectors and drops this table.
-- Office / admin staff who don't inspect.
create table if not exists admin_staff (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references companies on delete cascade,
  first_name text not null,
  last_name text,
  position text,
  email text,
  phone text,
  active boolean not null default true,
  user_id uuid references auth.users,
  created_at timestamptz default now()
);
alter table admin_staff enable row level security;
drop policy if exists company_isolation on admin_staff;
create policy company_isolation on admin_staff
  using (company_id in (select my_company_ids()))
  with check (company_id in (select my_company_ids()));
grant select, insert, update, delete on admin_staff to authenticated;
