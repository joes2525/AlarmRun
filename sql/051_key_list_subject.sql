-- Key list subject: "Evolve/SAAU Key List - 23/07/2026" (+ " - UPDATED"), no inspector name
update templates set subject = '{Agency}/{Sender code} Key List - {Visit date short}'
where kind = 'key_list' and subject = '{Agency}/{Sender code} Key List - {Visit date short} - {Inspector}';
update templates set subject = '{Agency}/{Sender code} Key List - {Visit date short} - UPDATED'
where kind = 'key_list_updated' and subject = '{Agency}/{Sender code} Key List - {Visit date short} - {Inspector} - UPDATED';
-- rebuild unsent lists with the new subject
select refresh_key_list(g.company_id, g.client_id, g.inspector_id, g.d)
from (select distinct j.company_id, pr.client_id, j.inspector_id, j.scheduled_start::date as d
      from jobs j join properties pr on pr.id = j.property_id
      where j.inspector_id is not null and j.status = 'booked' and j.scheduled_start::date >= current_date) g;
