-- Delay an inspection: hides the property from Due until this date
alter table properties add column if not exists delay_until date;
alter table properties add column if not exists delay_note text;
