-- V1.2-A / apply in a NEW dedicated Supabase project. No service-role key in browser.
begin;
create schema if not exists mochi_private;
revoke all on schema mochi_private from public, anon, authenticated;
create table if not exists mochi_private.owners (user_id uuid primary key references auth.users(id) on delete cascade);
create table if not exists mochi_private.rooms (
 id text primary key, pet_name text not null default 'Mochi',
 cash numeric(20,2) not null default 1000000, realized numeric(20,2) not null default 0,
 position jsonb, food int not null default 80, water int not null default 80, energy int not null default 85,
 mood int not null default 75, action text not null default 'idle',
 events jsonb not null default '[]', version bigint not null default 0,
 last_guest timestamptz not null default '2000-01-01', updated_at timestamptz not null default now()
);
insert into mochi_private.rooms(id) values ('mochi-public') on conflict do nothing;
alter table mochi_private.rooms enable row level security;
alter table mochi_private.owners enable row level security;
revoke all on all tables in schema mochi_private from public, anon, authenticated;
create or replace function mochi_private.snapshot(r mochi_private.rooms) returns jsonb
language sql stable set search_path='' as $$
 select jsonb_build_object('id',r.id,'pet_name',r.pet_name,'cash',r.cash,'realized',r.realized,'position',r.position,
 'food',r.food,'water',r.water,'energy',r.energy,'mood',r.mood,'action',r.action,'events',r.events,
 'version',r.version,'updated_at',r.updated_at,'price_mode','manual_test',
 'equity',r.cash+case when r.position is null then 0 else
 (r.position->>'reserve')::numeric+
 case when r.position->>'side'='long' then 1 else -1 end*
 ((r.position->>'mark')::numeric-(r.position->>'entry')::numeric)*(r.position->>'qty')::numeric end);
$$;
create or replace function public.mochi_state() returns jsonb language sql stable security definer set search_path='' as $$
 select mochi_private.snapshot(r) from mochi_private.rooms r where id='mochi-public';
$$;
create or replace function public.mochi_is_owner() returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from mochi_private.owners where user_id=auth.uid());
$$;
create or replace function public.mochi_guest(p_action text) returns jsonb language plpgsql security definer set search_path='' as $$
declare r mochi_private.rooms; msg text;
begin
 if p_action is null or p_action not in ('pet','feed','drink','play','love','rest') then raise exception 'invalid action'; end if;
 select * into strict r from mochi_private.rooms where id='mochi-public' for update;
 if clock_timestamp()-r.last_guest < interval '8 seconds' then raise exception 'cooldown: 8 seconds'; end if;
 r.food:=least(100,r.food+case when p_action='feed' then 8 else 0 end);
 r.water:=least(100,r.water+case when p_action='drink' then 10 else 0 end);
 r.energy:=greatest(0,least(100,r.energy+case when p_action='rest' then 6 when p_action='play' then -3 else 0 end));
 r.mood:=least(100,r.mood+case when p_action in ('pet','play','love') then 2 else 0 end);
 msg:=case p_action when 'pet' then '遊客摸摸 Mochi' when 'feed' then '遊客餵食' when 'drink' then '遊客補水' when 'play' then '遊客陪玩' when 'love' then '遊客送出愛心' else '遊客陪伴休息' end;
 r.action:=p_action; r.last_guest:=clock_timestamp();r.updated_at:=r.last_guest;r.version:=r.version+1;
 r.events:=jsonb_build_array(jsonb_build_object('at',r.updated_at,'kind','guest','action',p_action,'text',msg))||r.events;
 r.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(r.events) with ordinality a(e,ord) where ord<=100),'[]'::jsonb);
 update mochi_private.rooms set food=r.food,water=r.water,energy=r.energy,mood=r.mood,action=r.action,last_guest=r.last_guest,updated_at=r.updated_at,version=r.version,events=r.events where id=r.id;
 return mochi_private.snapshot(r);
end;$$;
create or replace function public.mochi_order(p_action text,p_symbol text default null,p_price numeric default null,p_qty int default null) returns jsonb language plpgsql security definer set search_path='' as $$
declare r mochi_private.rooms; v numeric; delta numeric; msg text; side text;
begin
 if not public.mochi_is_owner() then raise exception 'owner only'; end if;
 if p_action is null or p_action not in ('buy','short','mark','hold','close') then raise exception 'invalid action'; end if;
 select * into strict r from mochi_private.rooms where id='mochi-public' for update;
 if p_action in ('buy','short','mark','close') and (p_price is null or p_price::text in ('NaN','Infinity','-Infinity') or p_price<=0 or p_price>1000000 or p_price<>round(p_price,2)) then raise exception 'invalid test price'; end if;
 if p_action in ('buy','short') then
   if r.position is not null or p_symbol is null or p_symbol !~ '^[A-Za-z0-9]{1,12}$' or p_qty is null or p_qty<1 or p_qty>100000 then raise exception 'invalid position'; end if;
   v:=p_price*p_qty;
   if v>r.cash*0.5 then raise exception 'test position exceeds 50 percent of cash'; end if;
   side:=case when p_action='buy' then 'long' else 'short' end;
   r.cash:=r.cash-v;r.position:=jsonb_build_object('symbol',upper(p_symbol),'side',side,'qty',p_qty,'entry',p_price,'mark',p_price,'reserve',v);
   msg:=case when side='long' then '主人模擬買進 ' else '主人模擬賣空 ' end||upper(p_symbol);
 else
   if r.position is null then raise exception 'no position'; end if;
   if p_action in ('mark','close') then r.position:=jsonb_set(r.position,'{mark}',to_jsonb(p_price)); end if;
   delta:=((r.position->>'mark')::numeric-(r.position->>'entry')::numeric)*(r.position->>'qty')::numeric*case when r.position->>'side'='long' then 1 else -1 end;
   r.mood:=greatest(5,least(100,75+round(delta/(r.position->>'reserve')::numeric*900)::int));
   msg:=case p_action when 'hold' then '主人決定留倉' when 'mark' then '主人更新測試價格' else '主人模擬平倉' end||' '||(r.position->>'symbol');
   if p_action='close' then r.cash:=r.cash+(r.position->>'reserve')::numeric+delta;r.realized:=r.realized+delta;r.position:=null; end if;
 end if;
 r.action:='trade';r.updated_at:=clock_timestamp();r.version:=r.version+1;
 r.events:=jsonb_build_array(jsonb_build_object('at',r.updated_at,'kind','trade','action',p_action,'text',msg))||r.events;
 r.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(r.events) with ordinality a(e,ord) where ord<=100),'[]'::jsonb);
 update mochi_private.rooms set cash=r.cash,realized=r.realized,position=r.position,mood=r.mood,action=r.action,updated_at=r.updated_at,version=r.version,events=r.events where id=r.id;
 return mochi_private.snapshot(r);
end;$$;
revoke all on function public.mochi_state(),public.mochi_is_owner(),public.mochi_guest(text),public.mochi_order(text,text,numeric,int) from public,anon,authenticated;
grant execute on function public.mochi_state(),public.mochi_guest(text) to anon,authenticated;
grant execute on function public.mochi_is_owner(),public.mochi_order(text,text,numeric,int) to authenticated;
commit;
-- After creating the owner in Supabase Auth, provision only the verified UUID via SQL editor:
-- insert into mochi_private.owners(user_id) values ('VERIFIED-OWNER-UUID');
-- Do not enable open owner signup. No actual quote feed, brokerage, or cash conversion.
