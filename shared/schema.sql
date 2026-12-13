-- V1.2 persistent official world. Run in a new free Supabase project's SQL editor.
-- No client access: only server-side service role may read/write.
create table if not exists public.mochi_world (id text primary key, state jsonb not null check(jsonb_typeof(state)='object'));
alter table public.mochi_world enable row level security;
revoke all on table public.mochi_world from anon, authenticated;
grant select, insert, update on table public.mochi_world to service_role;
-- Set SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, MOCHI_OWNER_PASSWORD (>=12 chars) only in Render's server environment.
-- Never commit keys. Restart loads state from DB. Preview memory data is intentionally not imported.
