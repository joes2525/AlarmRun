-- 057: Client card – details, emails by purpose, sending preferences
-- Emails are one column per purpose so a property-manager override (later) can use the same purposes.
alter table clients
  add column if not exists address text,
  add column if not exists abn text,
  add column if not exists general_email text,        -- reception / general – fallback for every blank email below
  add column if not exists cert_email text,           -- compliance certificates
  add column if not exists work_order_email text,     -- work orders / maintenance
  add column if not exists email_invoices boolean not null default true,
  add column if not exists invoice_mode text not null default 'per_job' check (invoice_mode in ('per_job', 'monthly')),
  add column if not exists email_certs boolean not null default true,
  add column if not exists certs_with text not null default 'invoice' check (certs_with in ('invoice', 'separate')),
  add column if not exists send_key_lists boolean not null default true,
  add column if not exists copy_entry_notices boolean not null default false;

-- Key list messages: honour "send key lists" and use key list → general → billing email
create or replace function messages_client_prefs() returns trigger language plpgsql as $$
declare cl clients; addr text;
begin
  if new.kind like 'key_list%' and new.client_id is not null then
    select * into cl from clients where id = new.client_id;
    if not cl.send_key_lists then return null; end if;          -- skip the insert
    addr := coalesce(nullif(cl.key_list_email, ''), nullif(cl.general_email, ''), nullif(cl.billing_email, ''));
    new.to_address := addr;
    if addr is null then new.status := 'failed'; new.error := 'No key list, general or billing email for this agency';
    elsif new.status = 'failed' and new.error like 'No key list%' then new.status := 'queued'; new.error := null; end if;
  end if;
  return new;
end $$;
drop trigger if exists messages_client_prefs on messages;
create trigger messages_client_prefs before insert on messages for each row execute function messages_client_prefs();

-- When a client's key list settings change: drop or rebuild its unsent key lists
create or replace function clients_key_list_prefs() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.send_key_lists is distinct from old.send_key_lists
     or coalesce(new.key_list_email, '') <> coalesce(old.key_list_email, '')
     or coalesce(new.general_email, '') <> coalesce(old.general_email, '')
     or coalesce(new.billing_email, '') <> coalesce(old.billing_email, '') then
    delete from messages where client_id = new.id and kind like 'key_list%' and status in ('queued', 'failed') and sent_at is null;
    perform refresh_key_list(g.company_id, new.id, g.inspector_id, g.d)
    from (select distinct j.company_id, j.inspector_id, j.scheduled_start::date as d
          from jobs j join properties pr on pr.id = j.property_id
          where pr.client_id = new.id and j.inspector_id is not null
            and j.status not in ('to_book', 'cancelled') and j.scheduled_start::date >= current_date) g;
  end if;
  return new;
end $$;
drop trigger if exists clients_key_list_prefs on clients;
create trigger clients_key_list_prefs after update on clients for each row execute function clients_key_list_prefs();
