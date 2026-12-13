-- V1.5-A. Autonomous life simulation with one private PostgreSQL job, no external API.
begin;
alter table mochi_private.rooms add column if not exists last_life_tick timestamptz not null default date_bin(interval '30 minutes',clock_timestamp(),timestamptz '2000-01-01 00:00+00');
create or replace function mochi_private.life_tick(p_now timestamptz default clock_timestamp()) returns integer
language plpgsql security definer set search_path='' as $$
declare r mochi_private.rooms; target timestamptz; step_at timestamptz; local_hour int; local_min int; nighttime boolean; activity text; msg text; n int:=0;
begin
 select * into strict r from mochi_private.rooms where id='mochi-public' for update;
 if p_now is null then raise exception 'missing time'; end if;
 target:=date_bin(interval '30 minutes',p_now,timestamptz '2000-01-01 00:00+00');
 if target<=r.last_life_tick or p_now-r.updated_at<interval '5 minutes' then return 0; end if;
 -- Limit catch-up to one day; never replay time before the latest human/trade interaction.
 step_at:=greatest(r.last_life_tick,target-interval '24 hours',date_bin(interval '30 minutes',r.updated_at,timestamptz '2000-01-01 00:00+00'))+interval '30 minutes';
 while step_at<=target and n<48 loop
   local_hour:=extract(hour from step_at at time zone 'Asia/Taipei')::int;
   local_min:=extract(minute from step_at at time zone 'Asia/Taipei')::int;
   nighttime:=local_hour>=23 or local_hour<7;
   r.food:=greatest(0,r.food-2);
   r.water:=greatest(0,r.water-3);
   r.energy:=greatest(0,r.energy-case when nighttime then 0 else 2 end);
   -- Mood gradually approaches neutral; trading effects persist and care can improve mood.
   r.mood:=greatest(5,least(100,r.mood+case when r.mood<75 then 1 when r.mood>75 then -1 else 0 end));
   if r.water<=45 then
     activity:='drink';msg:='Mochi 自己去喝水';r.water:=least(100,r.water+35);
   elsif r.food<=45 then
     activity:='feed';msg:='Mochi 自己去吃飯';r.food:=least(100,r.food+35);
   elsif nighttime or r.energy<=40 then
     activity:='rest';msg:=case when nighttime then 'Mochi 晚安，睡覺休息' else 'Mochi 累了，回床休息' end;r.energy:=least(100,r.energy+10);
   elsif r.energy>=60 and mod(local_hour,2)=0 and local_min=0 then
     activity:='play';msg:='Mochi 自己玩玩具';r.energy:=greatest(0,r.energy-6);r.mood:=least(100,r.mood+3);
   else
     activity:='idle';msg:='Mochi 在房間悠閒活動';
   end if;
   r.action:=activity;r.last_life_tick:=step_at;r.updated_at:=p_now;r.version:=r.version+1;
   r.events:=jsonb_build_array(jsonb_build_object('at',step_at,'kind','autonomous','action',activity,'text',msg,'food',r.food,'water',r.water,'energy',r.energy,'mood',r.mood))||r.events;
   r.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(r.events) with ordinality a(e,ord) where ord<=100),'[]'::jsonb);
   update mochi_private.rooms set food=r.food,water=r.water,energy=r.energy,mood=r.mood,action=r.action,last_life_tick=r.last_life_tick,updated_at=r.updated_at,version=r.version,events=r.events where id=r.id;
   n:=n+1;step_at:=step_at+interval '30 minutes';
 end loop;
 return n;
end;$$;
revoke all on function mochi_private.life_tick(timestamptz) from public,anon,authenticated,service_role;
create or replace function public.mochi_shared_state() returns jsonb
language sql stable security definer set search_path='' as $$
 select jsonb_build_object(
  'schema_version',13,'server_time',now(),
  'life',jsonb_build_object('id',r.id,'pet_name',r.pet_name,'food',r.food,'water',r.water,'energy',r.energy,'mood',r.mood,'action',r.action,'version',r.version,'updated_at',r.updated_at,'last_life_tick',r.last_life_tick,'next_life_tick',r.last_life_tick+interval '30 minutes'),
  'trade',mochi_private.eod_view(a)-'events',
  'events',coalesce((select jsonb_agg(jsonb_build_object('source',e.source,'version',e.version,'recorded_at',e.recorded_at,'payload',e.payload) order by e.recorded_at desc,e.source,e.version desc)
    from (select * from mochi_private.event_archive order by recorded_at desc,source,version desc limit 100) e),'[]'::jsonb)
 )
 from mochi_private.rooms r cross join mochi_private.eod_account a
 where r.id='mochi-public' and a.id='mochi-public';
$$;
revoke all on function public.mochi_shared_state() from public,anon,authenticated;
grant execute on function public.mochi_shared_state() to anon,authenticated;
commit;
