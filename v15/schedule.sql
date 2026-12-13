-- Schedule only within the existing project. No network calls, no paid compute add-ons.
create extension if not exists pg_cron with schema pg_catalog;
grant usage on schema cron to postgres;
grant all privileges on all tables in schema cron to postgres;
select cron.schedule('mochi-life-v15','*/30 * * * *','select mochi_private.life_tick()');
