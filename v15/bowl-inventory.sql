-- V1.5-B: separate finite bowls; one unit of bowl stock restores one percentage point.
begin;
alter table mochi_private.rooms
 add column if not exists food_bowl int not null default 100 check(food_bowl between 0 and 100),
 add column if not exists water_bowl int not null default 100 check(water_bowl between 0 and 100),
 add column if not exists meal_kind text check(meal_kind in ('feed','drink'));
create or replace function mochi_private.life_tick(p_now timestamptz default clock_timestamp()) returns integer
language plpgsql security definer set search_path='' as $$
declare r mochi_private.rooms; target timestamptz; step_at timestamptz; h int; m int; night boolean; activity text; msg text; n int:=0; amount int; halfhour boolean; previous text;
begin
 select * into strict r from mochi_private.rooms where id='mochi-public' for update;
 if p_now is null then raise exception 'missing time'; end if;
 target:=date_bin(interval '5 minutes',p_now,timestamptz '2000-01-01 00:00+00');
 if target<=r.last_life_tick then return 0; end if;
 -- Resume after pauses without applying historical consumption to newly replenished supplies.
 step_at:=greatest(r.last_life_tick,target-interval '24 hours')+interval '5 minutes';
 if target-step_at>interval '10 minutes' then
   step_at:=greatest(step_at,date_bin(interval '5 minutes',r.updated_at,timestamptz '2000-01-01 00:00+00')+interval '5 minutes');
 end if;
 if step_at>target then
   update mochi_private.rooms set last_life_tick=target where id=r.id;
   return 0;
 end if;
 while step_at<=target and n<288 loop
   h:=extract(hour from step_at at time zone 'Asia/Taipei')::int;
   m:=extract(minute from step_at at time zone 'Asia/Taipei')::int;
   night:=h>=23 or h<7;halfhour:=m in (0,30);previous:=r.action;msg:=null;
   if halfhour then
     r.food:=greatest(0,r.food-2);r.water:=greatest(0,r.water-3);
     r.energy:=greatest(0,r.energy-case when night then 0 else 2 end);
     r.mood:=greatest(5,least(100,r.mood+case when r.mood<75 then 1 when r.mood>75 then -1 else 0 end));
     if (r.food<=45 and r.food_bowl=0) or (r.water<=45 and r.water_bowl=0) then r.mood:=greatest(5,r.mood-2); end if;
   end if;
   if r.meal_kind='drink' and (r.water=100 or r.water_bowl=0) then r.meal_kind:=null; end if;
   if r.meal_kind='feed' and (r.food=100 or r.food_bowl=0) then r.meal_kind:=null; end if;
   if r.meal_kind is null then
     if r.water<=45 and r.water_bowl>0 then r.meal_kind:='drink';
     elsif r.food<=45 and r.food_bowl>0 then r.meal_kind:='feed';end if;
   end if;
   if r.meal_kind='drink' then
     amount:=least(15,100-r.water,r.water_bowl);r.water:=r.water+amount;r.water_bowl:=r.water_bowl-amount;
     activity:='drink';msg:='Mochi 自己喝水 +'||amount||'%；水盆剩餘 '||r.water_bowl||'%';
     if r.water=100 or r.water_bowl=0 then r.meal_kind:=null;end if;
   elsif r.meal_kind='feed' then
     amount:=least(15,100-r.food,r.food_bowl);r.food:=r.food+amount;r.food_bowl:=r.food_bowl-amount;
     activity:='feed';msg:='Mochi 自己吃飯 +'||amount||'%；飼料盆剩餘 '||r.food_bowl||'%';
     if r.food=100 or r.food_bowl=0 then r.meal_kind:=null;end if;
   elsif night or r.energy<=40 or (previous='rest' and r.energy<85) then
     activity:='rest';
     if halfhour then r.energy:=least(100,r.energy+10);end if;
     if previous<>activity or halfhour then msg:=case when night then 'Mochi 夜間睡眠' else 'Mochi 休息恢復活力' end;end if;
   elsif halfhour and r.energy>=60 and mod(h,2)=0 and m=0 then
     activity:='play';msg:='Mochi 自己玩玩具';r.energy:=greatest(0,r.energy-6);r.mood:=least(100,r.mood+3);
   elsif not halfhour and previous in ('idle','play','pet','love','trade','rest') then
     activity:=previous;
   else
     activity:='idle';
     if previous<>activity or halfhour then msg:='Mochi 在房間悠閒活動';end if;
   end if;
   if halfhour and r.food<=45 and r.food_bowl=0 then msg:=coalesce(msg,'Mochi 需要照顧')||'；飼料盆已空，需要補充';end if;
   if halfhour and r.water<=45 and r.water_bowl=0 then msg:=coalesce(msg,'Mochi 需要照顧')||'；水盆已空，需要補充';end if;
   r.action:=activity;r.last_life_tick:=step_at;
   if msg is not null then
     r.version:=r.version+1;r.updated_at:=p_now;
     r.events:=jsonb_build_array(jsonb_build_object('at',step_at,'kind','autonomous','action',activity,'text',msg,'food',r.food,'water',r.water,'energy',r.energy,'mood',r.mood,'food_bowl',r.food_bowl,'water_bowl',r.water_bowl))||r.events;
     r.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(r.events) with ordinality a(e,ord) where ord<=100),'[]'::jsonb);
   elsif previous is distinct from activity then r.version:=r.version+1;r.updated_at:=p_now;end if;
   update mochi_private.rooms set food=r.food,water=r.water,energy=r.energy,mood=r.mood,action=r.action,meal_kind=r.meal_kind,food_bowl=r.food_bowl,water_bowl=r.water_bowl,last_life_tick=r.last_life_tick,updated_at=r.updated_at,version=r.version,events=r.events where id=r.id;
   n:=n+1;step_at:=step_at+interval '5 minutes';
 end loop;
 return n;
end;$$;
revoke all on function mochi_private.life_tick(timestamptz) from public,anon,authenticated,service_role;
create or replace function public.mochi_guest(p_action text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r mochi_private.rooms; msg text; t timestamptz;
begin
 if p_action is null or p_action not in ('pet','feed','drink','play','love','rest') then raise exception 'invalid action';end if;
 select * into strict r from mochi_private.rooms where id='mochi-public' for update;
 t:=clock_timestamp();
 if t-r.last_guest<interval '8 seconds' then raise exception 'cooldown: 8 seconds';end if;
 if p_action='feed' and r.food_bowl=100 then raise exception '飼料盆已滿';end if;
 if p_action='drink' and r.water_bowl=100 then raise exception '水盆已滿';end if;
 if p_action='feed' then r.food_bowl:=100;msg:='遊客補滿飼料盆';
 elsif p_action='drink' then r.water_bowl:=100;msg:='遊客補滿水盆';
 else
   r.energy:=greatest(0,least(100,r.energy+case when p_action='rest' then 6 when p_action='play' then -3 else 0 end));
   r.mood:=least(100,r.mood+case when p_action in ('pet','play','love') then 2 else 0 end);
   msg:=case p_action when 'pet' then '遊客摸摸 Mochi' when 'play' then '遊客陪玩' when 'love' then '遊客送出愛心' else '遊客陪伴休息' end;
   if r.meal_kind is null then r.action:=p_action;end if;
 end if;
 r.last_guest:=t;r.updated_at:=t;r.version:=r.version+1;
 r.events:=jsonb_build_array(jsonb_build_object('at',t,'kind','guest','action',case when p_action='feed' then 'refill_food' when p_action='drink' then 'refill_water' else p_action end,'text',msg,'food_bowl',r.food_bowl,'water_bowl',r.water_bowl))||r.events;
 r.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(r.events) with ordinality a(e,ord) where ord<=100),'[]'::jsonb);
 update mochi_private.rooms set food_bowl=r.food_bowl,water_bowl=r.water_bowl,energy=r.energy,mood=r.mood,action=r.action,last_guest=r.last_guest,updated_at=r.updated_at,version=r.version,events=r.events where id=r.id;
 return mochi_private.snapshot(r)||jsonb_build_object('food_bowl',r.food_bowl,'water_bowl',r.water_bowl,'meal_kind',r.meal_kind);
end;$$;
revoke all on function public.mochi_guest(text) from public,anon,authenticated;
grant execute on function public.mochi_guest(text) to anon,authenticated;
create or replace function public.mochi_shared_state() returns jsonb
language sql stable security definer set search_path='' as $$
 select jsonb_build_object(
  'schema_version',13,'server_time',now(),
  'life',jsonb_build_object('id',r.id,'pet_name',r.pet_name,'food',r.food,'water',r.water,'energy',r.energy,'mood',r.mood,'action',r.action,'version',r.version,'updated_at',r.updated_at,'last_life_tick',r.last_life_tick,'next_life_tick',r.last_life_tick+interval '5 minutes','food_bowl',r.food_bowl,'water_bowl',r.water_bowl,'meal_kind',r.meal_kind),
  'trade',mochi_private.eod_view(a)-'events',
  'events',coalesce((select jsonb_agg(jsonb_build_object('source',e.source,'version',e.version,'recorded_at',e.recorded_at,'payload',e.payload) order by e.recorded_at desc,e.source,e.version desc)
    from (select * from mochi_private.event_archive order by recorded_at desc,source,version desc limit 100) e),'[]'::jsonb)
 )
 from mochi_private.rooms r cross join mochi_private.eod_account a
 where r.id='mochi-public' and a.id='mochi-public';
$$;
revoke all on function public.mochi_shared_state() from public,anon,authenticated;
grant execute on function public.mochi_shared_state() to anon,authenticated;
select cron.schedule('mochi-life-v15','*/5 * * * *','select mochi_private.life_tick()');
commit;
