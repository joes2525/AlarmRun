-- Key list subject: "Evolve/SAAU Key List - 23/07/2026 - Liam" (+ " - Updated")
update templates set subject = '{Agency}/{Sender code} Key List - {Visit date short} - {Inspector}'
where kind = 'key_list' and subject like '{Agency}/{Sender code} Key List - {Visit date short}%';
update templates set subject = '{Agency}/{Sender code} Key List - {Visit date short} - {Inspector} - Updated'
where kind = 'key_list_updated' and subject like '{Agency}/{Sender code} Key List - {Visit date short}%';
-- rebuild unsent lists with the new subject
select refresh_key_list(g.company_id, g.client_id, g.inspector_id, g.d)
from (select distinct j.company_id, pr.client_id, j.inspector_id, j.scheduled_start::date as d
      from jobs j join properties pr on pr.id = j.property_id
      where j.inspector_id is not null and j.status = 'booked' and j.scheduled_start::date >= current_date) g;
