# AlarmRun – office web app

Scheduling and compliance software for Queensland smoke alarm checking companies.

- `index.html` – page layout
- `css/app.css` – styling
- `js/app.js` – app logic (vanilla JS + supabase-js)
- `config.js` – public Supabase URL and publishable key
- `sql/` – database changes, run in number order in the Supabase SQL Editor
- `tests/smoke.py` – clicks through every page in headless Chrome against a fake database; runs automatically on every push (GitHub Actions)

## Staff & permissions (sql/047)
- `inspectors` is the one staff table (office staff too). `perms` ticks: inspect · office · accounts · staff · owner (owner = everything).
- A login reaches a company only with a membership **and** an active staff row linked to it. Unticking Active deletes the membership.
- Logins are linked only by `accept_invite(token)` (invite email → `index.html?invite=…`). RLS uses `perm_companies('{office}')` / `has_perm()`; inspectors see only their own jobs.
