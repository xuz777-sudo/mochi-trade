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
   r.mood:=greatest(5,least(100,75+round(delta/(r.position->>'reserve')::numeric*900)))::int;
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


-- V1.2-B migration. Requires v12/schema.sql. Apply only in a dedicated Supabase project.
-- Server-authoritative order timestamps, one position/order, sequential calendar settlement.
begin;
create table if not exists mochi_private.eod_account(
 id text primary key, cash numeric(20,2) not null default 1000000,
 realized numeric(20,2) not null default 0, position jsonb, pending jsonb,
 cursor date not null default ((now() at time zone 'Asia/Taipei')::date-1),
 version bigint not null default 0, mood int not null default 75, events jsonb not null default '[]'
);
alter table mochi_private.eod_account add column if not exists fees_paid numeric(20,2) not null default 0, add column if not exists tax_paid numeric(20,2) not null default 0, add column if not exists short_fees_paid numeric(20,2) not null default 0;
-- Do not silently reprice pre-fee active orders or holdings.
do $$ begin if exists(select 1 from mochi_private.eod_account where (position is not null and not(position?'entryCosts')) or (pending is not null and not(pending?'held'))) then raise exception 'Legacy active position/order requires explicit migration'; end if; end $$;
create or replace function mochi_private.eod_cost_v3(p_action text,p_price numeric,p_qty int,p_side text default null,p_type text default 'stock',p_day date default date '2026-12-13') returns jsonb
language sql immutable set search_path='' as $$
 select jsonb_build_object('fee',f,'tax',t,'shortFee',b,'total',f+t+b) from (
 select greatest(case when p_qty<1000 then 1 else 20 end,round(p_price*p_qty*.001425,2)) f,
 case when p_action='short' or (p_action='close' and p_side='long') then round(p_price*p_qty*case when p_type='stock' then .003 when p_type='bond_etf' and p_day<=date '2026-12-31' then 0 else .001 end,2) else 0 end t,
 case when p_action='short' then round(p_price*p_qty*.0008,2) else 0 end b
 ) c
$$;
insert into mochi_private.eod_account(id) values('mochi-public') on conflict do nothing;
alter table mochi_private.eod_account enable row level security;
revoke all on mochi_private.eod_account from public,anon,authenticated;
create or replace function mochi_private.eod_view(a mochi_private.eod_account) returns jsonb
language sql stable set search_path='' as $$
 select to_jsonb(a)||jsonb_build_object('available',a.cash-coalesce((a.pending->>'held')::numeric,0),'equity',a.cash+case when a.position is null then 0 else
 (a.position->>'reserve')::numeric+((a.position->>'mark')::numeric-(a.position->>'entry')::numeric)*(a.position->>'qty')::int*case when a.position->>'side'='long' then 1 else -1 end-(mochi_private.eod_cost_v3('close',(a.position->>'mark')::numeric,(a.position->>'qty')::int,a.position->>'side',coalesce(a.position->>'type','stock'),(a.position->>'markDay')::date)->>'total')::numeric end)
$$;
create or replace function public.mochi_eod_state() returns jsonb
language sql stable security definer set search_path='' as $$
 select mochi_private.eod_view(a) from mochi_private.eod_account a where id='mochi-public'
$$;
drop function if exists public.mochi_eod_queue(text,text,int);
drop function if exists public.mochi_eod_queue(text,text,int,numeric);
create or replace function public.mochi_eod_queue(p_action text,p_symbol text default null,p_qty int default null,p_reference numeric default null,p_type text default 'stock')
returns jsonb language plpgsql security definer set search_path='' as $$
declare a mochi_private.eod_account; local_now timestamp; first_day date; sym text; qty int; ref numeric; estimate jsonb; held numeric; product_type text;
begin
 if not public.mochi_is_owner() then raise exception 'owner only'; end if;
 if p_action is null or p_action not in ('long','short','close') then raise exception 'invalid action'; end if;
 select * into strict a from mochi_private.eod_account where id='mochi-public' for update;
 local_now:=clock_timestamp() at time zone 'Asia/Taipei';
 first_day:=local_now::date+case when local_now::time>=time '13:30' then 1 else 0 end;
 if first_day<=a.cursor then raise exception 'day already processed'; end if;
 if a.pending is not null then raise exception 'pending order exists'; end if;
 if p_action in ('long','short') then
   if a.position is not null or p_symbol is null or p_symbol !~ '^[0-9]{4,6}[A-Za-z]?$' or p_qty is null or p_qty<1 or p_qty>100000 or a.cash<=0 then raise exception 'invalid position or funds'; end if;
   sym:=upper(p_symbol);qty:=p_qty;
 else
   if a.position is null then raise exception 'no position'; end if;
   if first_day<=(a.position->>'opened')::date then raise exception 'no day trading'; end if;
   sym:=a.position->>'symbol';qty:=(a.position->>'qty')::int;
 end if;
 ref:=case when p_action='close' then (a.position->>'mark')::numeric else p_reference end;
 if ref is null or ref::text in ('NaN','Infinity','-Infinity') or ref<=0 or ref>1000000 or ref<>round(ref,2) then raise exception 'invalid fee estimate reference'; end if;
 product_type:=case when p_action='close' then coalesce(a.position->>'type','stock') else p_type end;
 if product_type is null or product_type not in ('stock','etf','bond_etf') then raise exception 'invalid instrument type'; end if;
 estimate:=mochi_private.eod_cost_v3(p_action,ref,qty,a.position->>'side',product_type,first_day);
 if p_action<>'close' and (estimate->>'total')::numeric>a.cash then raise exception 'insufficient cash for estimated costs'; end if;
 held:=least(greatest(0,a.cash),(estimate->>'total')::numeric);
 a.pending:=jsonb_build_object('action',p_action,'symbol',sym,'qty',qty,'submitted',clock_timestamp(),'earliest',first_day,'reference',ref,'type',product_type,'estimate',estimate,'held',held);
 a.version:=a.version+1;
 a.events:=jsonb_build_array(jsonb_build_object('day',local_now::date,'kind','order','text','已預約 '||p_action||' '||sym||'；最早 '||first_day||'；預扣 '||held||' MC'))||a.events;
 a.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(a.events) with ordinality t(e,ord) where ord<=100),'[]');
 update mochi_private.eod_account set pending=a.pending,version=a.version,events=a.events where id=a.id;
 return mochi_private.eod_view(a);
end;$$;
-- Trusted service only. A closed session requires a separately verified official closure.
-- No frontend input for trade dates or settlement prices. Exact day only, no skipped calendar dates.
-- Do not pass p_session=closed because of HTTP errors, stale data, suspended symbols, or missing quotes.
create or replace function public.mochi_eod_settle(p_day date,p_session text,p_quotes jsonb,p_source text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a mochi_private.eod_account; q jsonb; sym text; price numeric; pnl numeric; reserve numeric; c jsonb; net numeric; msg text; kind text:='mark'; local_now timestamp;
begin
 if auth.role() is distinct from 'service_role' then raise exception 'service only'; end if;
 if p_day is null or p_session is null or p_session not in ('open','closed') or p_source is null or length(p_source)<5 then raise exception 'unverified session'; end if;
 select * into strict a from mochi_private.eod_account where id='mochi-public' for update;
 if p_day<=a.cursor then return mochi_private.eod_view(a); end if;
 local_now:=clock_timestamp() at time zone 'Asia/Taipei';
 if p_day<>a.cursor+1 or p_day>local_now::date or (p_day=local_now::date and local_now::time<time '15:30') then raise exception 'missing preceding date or too early'; end if;
 q:=a.pending;
 if p_session='closed' then msg:='確認休市；委託順延';kind:='calendar';
 else
   if a.position is not null then sym:=a.position->>'symbol';
   elsif q is not null and (q->>'earliest')::date<=p_day then sym:=q->>'symbol'; end if;
   if sym is not null then
     if jsonb_typeof(p_quotes->sym) is distinct from 'number' then raise exception 'missing exact-day close for %',sym; end if;
     price:=(p_quotes->>sym)::numeric;
     if price<=0 or price>1000000 or price<>round(price,2) then raise exception 'invalid price'; end if;
   end if;
   if a.position is not null then
     a.position:=a.position||jsonb_build_object('mark',price,'markDay',p_day);
     pnl:=(price-(a.position->>'entry')::numeric)*(a.position->>'qty')::int*case when a.position->>'side'='long' then 1 else -1 end;
     net:=pnl-coalesce((a.position->'entryCosts'->>'total')::numeric,0)-(mochi_private.eod_cost_v3('close',price,(a.position->>'qty')::int,a.position->>'side',coalesce(a.position->>'type','stock'),p_day)->>'total')::numeric;
     a.mood:=greatest(5,least(100,75+round(net/(a.position->>'reserve')::numeric*900)))::int;
     msg:='收盤評價 '||sym||' @ '||price;
   else msg:='收盤結算，無部位'; end if;
   if q is not null and (q->>'earliest')::date<=p_day then
     if q->>'action'='close' then
       if a.position is null or (a.position->>'opened')::date>=p_day then raise exception 'no day trading'; end if;
       c:=mochi_private.eod_cost_v3('close',price,(a.position->>'qty')::int,a.position->>'side',coalesce(a.position->>'type','stock'),p_day);
       a.cash:=a.cash+(a.position->>'reserve')::numeric+pnl-(c->>'total')::numeric;a.realized:=a.realized+net;
       msg:='平倉 '||sym||' @ '||price||'；手續費 '||(c->>'fee')||'、交易稅 '||(c->>'tax')||'；淨損益 '||net;kind:='fill';a.position:=null;
     else
       reserve:=price*(q->>'qty')::int;c:=mochi_private.eod_cost_v3(q->>'action',price,(q->>'qty')::int,null,coalesce(q->>'type','stock'),p_day);
       if reserve>a.cash*.5 or reserve+(c->>'total')::numeric>a.cash then msg:='資金不足或超過50%測試資金上限，委託退回';kind:='reject';
       else
         a.cash:=a.cash-reserve-(c->>'total')::numeric;
         a.position:=jsonb_build_object('symbol',sym,'type',coalesce(q->>'type','stock'),'side',q->>'action','qty',(q->>'qty')::int,'entry',price,'mark',price,'reserve',reserve,'opened',p_day,'markDay',p_day,'entryCosts',c);
         a.mood:=greatest(5,least(100,75+round((-(c->>'total')::numeric-(mochi_private.eod_cost_v3('close',price,(q->>'qty')::int,q->>'action',coalesce(q->>'type','stock'),p_day)->>'total')::numeric)/reserve*900)))::int;msg:=case when q->>'action'='long' then '買進 ' else '放空 ' end||sym||' @ '||price||'；手續費 '||(c->>'fee')||'、交易稅 '||(c->>'tax')||'、融券費 '||(c->>'shortFee');kind:='fill';
       end if;
     end if;
     if kind='fill' then
       a.fees_paid:=a.fees_paid+(c->>'fee')::numeric;
       a.tax_paid:=a.tax_paid+(c->>'tax')::numeric;
       a.short_fees_paid:=a.short_fees_paid+(c->>'shortFee')::numeric;
       msg:=msg||'；預扣差額 '||((q->>'held')::numeric-(c->>'total')::numeric);
     end if;
     a.pending:=null;
   end if;
 end if;
 a.cursor:=p_day;a.version:=a.version+1;
 a.events:=jsonb_build_array(jsonb_build_object('day',p_day,'kind',kind,'text',msg,'source',p_source))||a.events;
 a.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(a.events) with ordinality t(e,ord) where ord<=100),'[]');
 update mochi_private.eod_account set cash=a.cash,realized=a.realized,position=a.position,pending=a.pending,cursor=a.cursor,version=a.version,mood=a.mood,events=a.events,fees_paid=a.fees_paid,tax_paid=a.tax_paid,short_fees_paid=a.short_fees_paid where id=a.id;
 if p_session='open' then update mochi_private.rooms set mood=a.mood,action=case when kind='fill' then 'trade' else action end,version=version+1,updated_at=clock_timestamp() where id='mochi-public'; end if;
 return mochi_private.eod_view(a);
end;$$;
revoke all on function public.mochi_eod_state(),public.mochi_eod_queue(text,text,int,numeric,text),public.mochi_eod_settle(date,text,jsonb,text) from public,anon,authenticated;
grant execute on function public.mochi_eod_state() to anon,authenticated,service_role;
grant execute on function public.mochi_eod_queue(text,text,int,numeric,text) to authenticated;
grant execute on function public.mochi_eod_settle(date,text,jsonb,text) to service_role;
-- Disable previous manual-price owner endpoint after this migration, to avoid two official accounts.
revoke execute on function public.mochi_order(text,text,numeric,int) from public,anon,authenticated;
commit;
-- No real brokerage; no competition eligibility; no corporate actions, interest, instrument-specific rates or margin liquidation yet.
-- This is a new virtual ledger; do not silently migrate the old browser/preview holdings.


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
