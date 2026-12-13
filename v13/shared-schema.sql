-- V1.3-A, after schema.sql and eod-schema.sql. Dedicated project only.
begin;
create table if not exists mochi_private.event_archive(
 source text not null check(source in ('life','trade')),
 version bigint not null,
 recorded_at timestamptz not null default clock_timestamp(),
 payload jsonb not null,
 primary key(source,version)
);
alter table mochi_private.event_archive enable row level security;
revoke all on mochi_private.event_archive from public,anon,authenticated;
create index if not exists mochi_event_archive_recent on mochi_private.event_archive(recorded_at desc);
create or replace function mochi_private.archive_event() returns trigger
language plpgsql security definer set search_path='' as $$
declare src text;
begin
 if new.version>old.version and new.events->0 is not null and (new.events->0) is distinct from (old.events->0) then
   src:=case when tg_table_name='rooms' then 'life' else 'trade' end;
   insert into mochi_private.event_archive(source,version,payload)
   values(src,new.version,new.events->0) on conflict do nothing;
 end if;
 return new;
end;$$;
revoke all on function mochi_private.archive_event() from public,anon,authenticated;
drop trigger if exists mochi_archive_life on mochi_private.rooms;
create trigger mochi_archive_life after update on mochi_private.rooms for each row execute function mochi_private.archive_event();
drop trigger if exists mochi_archive_trade on mochi_private.eod_account;
create trigger mochi_archive_trade after update on mochi_private.eod_account for each row execute function mochi_private.archive_event();
create or replace function public.mochi_shared_state() returns jsonb
language sql stable security definer set search_path='' as $$
 select jsonb_build_object(
  'schema_version',13,'server_time',now(),
  'life',jsonb_build_object('id',r.id,'pet_name',r.pet_name,'food',r.food,'water',r.water,'energy',r.energy,'mood',r.mood,'action',r.action,'version',r.version,'updated_at',r.updated_at),
  'trade',mochi_private.eod_view(a)-'events',
  'events',coalesce((select jsonb_agg(jsonb_build_object('source',e.source,'version',e.version,'recorded_at',e.recorded_at,'payload',e.payload) order by e.recorded_at desc,e.source,e.version desc)
    from (select * from mochi_private.event_archive order by recorded_at desc,source,version desc limit 100) e),'[]'::jsonb)
 )
 from mochi_private.rooms r cross join mochi_private.eod_account a
 where r.id='mochi-public' and a.id='mochi-public';
$$;
revoke all on function public.mochi_shared_state() from public,anon,authenticated;
grant execute on function public.mochi_shared_state() to anon,authenticated;
-- Owner-only cancel before the earliest candidate date reaches the closing cutoff.
-- Conservative: no cancellation once a candidate day has reached its close, even if data arrives later.
create or replace function public.mochi_eod_cancel() returns jsonb
language plpgsql security definer set search_path='' as $$
declare a mochi_private.eod_account; t timestamp; deadline timestamp;
begin
 if not public.mochi_is_owner() then raise exception 'owner only'; end if;
 select * into strict a from mochi_private.eod_account where id='mochi-public' for update;
 if a.pending is null then raise exception 'no pending order'; end if;
 t:=clock_timestamp() at time zone 'Asia/Taipei';
 deadline:=(a.pending->>'earliest')::date+time '13:30';
 if t>=deadline then raise exception 'cutoff passed; wait for settlement'; end if;
 a.events:=jsonb_build_array(jsonb_build_object('day',t::date,'kind','cancel','text','主人取消預約 '||(a.pending->>'symbol')||'；解除預扣 '||(a.pending->>'held')||' MC'))||a.events;
 a.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(a.events) with ordinality x(e,ord) where ord<=100),'[]');
 a.pending:=null;a.version:=a.version+1;
 update mochi_private.eod_account set pending=a.pending,version=a.version,events=a.events where id=a.id;
 return mochi_private.eod_view(a);
end;$$;
revoke all on function public.mochi_eod_cancel() from public,anon,authenticated;
grant execute on function public.mochi_eod_cancel() to authenticated;
commit;
-- Archive begins at V1.3 activation. Old bounded previews are not silently imported.
-- No scheduled autonomous decay yet; V1.5 will add server-authoritative life ticks.
