-- V1.2-B migration. Requires v12/schema.sql. Apply only in a dedicated Supabase project.
-- Server-authoritative order timestamps, one position/order, sequential calendar settlement.
begin;
create table if not exists mochi_private.eod_account(
 id text primary key, cash numeric(20,2) not null default 1000000,
 realized numeric(20,2) not null default 0, position jsonb, pending jsonb,
 cursor date not null default ((now() at time zone 'Asia/Taipei')::date-1),
 version bigint not null default 0, mood int not null default 75, events jsonb not null default '[]'
);
insert into mochi_private.eod_account(id) values('mochi-public') on conflict do nothing;
alter table mochi_private.eod_account enable row level security;
revoke all on mochi_private.eod_account from public,anon,authenticated;
create or replace function mochi_private.eod_view(a mochi_private.eod_account) returns jsonb
language sql stable set search_path='' as $$
 select to_jsonb(a)||jsonb_build_object('equity',a.cash+case when a.position is null then 0 else
 (a.position->>'reserve')::numeric+((a.position->>'mark')::numeric-(a.position->>'entry')::numeric)*(a.position->>'qty')::int*case when a.position->>'side'='long' then 1 else -1 end end)
$$;
create or replace function public.mochi_eod_state() returns jsonb
language sql stable security definer set search_path='' as $$
 select mochi_private.eod_view(a) from mochi_private.eod_account a where id='mochi-public'
$$;
create or replace function public.mochi_eod_queue(p_action text,p_symbol text default null,p_qty int default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a mochi_private.eod_account; local_now timestamp; first_day date; sym text; qty int;
begin
 if not public.mochi_is_owner() then raise exception 'owner only'; end if;
 if p_action is null or p_action not in ('long','short','close') then raise exception 'invalid action'; end if;
 select * into strict a from mochi_private.eod_account where id='mochi-public' for update;
 local_now:=clock_timestamp() at time zone 'Asia/Taipei';
 first_day:=local_now::date+case when local_now::time>=time '13:30' then 1 else 0 end;
 if first_day<=a.cursor then raise exception 'day already processed'; end if;
 if a.pending is not null then raise exception 'pending order exists'; end if;
 if p_action in ('long','short') then
   if a.position is not null or p_symbol is null or p_symbol !~ '^[0-9]{4}[A-Za-z]?$' or p_qty is null or p_qty<1 or p_qty>100000 or a.cash<=0 then raise exception 'invalid position or funds'; end if;
   sym:=upper(p_symbol);qty:=p_qty;
 else
   if a.position is null then raise exception 'no position'; end if;
   if first_day<=(a.position->>'opened')::date then raise exception 'no day trading'; end if;
   sym:=a.position->>'symbol';qty:=(a.position->>'qty')::int;
 end if;
 a.pending:=jsonb_build_object('action',p_action,'symbol',sym,'qty',qty,'submitted',clock_timestamp(),'earliest',first_day);
 a.version:=a.version+1;
 a.events:=jsonb_build_array(jsonb_build_object('day',local_now::date,'kind','order','text','已預約 '||p_action||' '||sym||'；最早 '||first_day))||a.events;
 a.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(a.events) with ordinality t(e,ord) where ord<=100),'[]');
 update mochi_private.eod_account set pending=a.pending,version=a.version,events=a.events where id=a.id;
 return mochi_private.eod_view(a);
end;$$;
-- Trusted service only. A closed session requires a separately verified official closure.
-- No frontend input for trade dates or settlement prices. Exact day only, no skipped calendar dates.
-- Do not pass p_session=closed because of HTTP errors, stale data, suspended symbols, or missing quotes.
create or replace function public.mochi_eod_settle(p_day date,p_session text,p_quotes jsonb,p_source text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a mochi_private.eod_account; q jsonb; sym text; price numeric; pnl numeric; reserve numeric; msg text; kind text:='mark'; local_now timestamp;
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
     a.mood:=greatest(5,least(100,75+round(pnl/(a.position->>'reserve')::numeric*900)))::int;
     msg:='收盤評價 '||sym||' @ '||price;
   else msg:='收盤結算，無部位'; end if;
   if q is not null and (q->>'earliest')::date<=p_day then
     if q->>'action'='close' then
       if a.position is null or (a.position->>'opened')::date>=p_day then raise exception 'no day trading'; end if;
       a.cash:=a.cash+(a.position->>'reserve')::numeric+pnl;a.realized:=a.realized+pnl;
       msg:='平倉 '||sym||' @ '||price||'；損益 '||pnl;kind:='fill';a.position:=null;
     else
       reserve:=price*(q->>'qty')::int;
       if reserve>a.cash*.5 then msg:='資金不足或超過50%測試資金上限，委託退回';kind:='reject';
       else
         a.cash:=a.cash-reserve;
         a.position:=jsonb_build_object('symbol',sym,'side',q->>'action','qty',(q->>'qty')::int,'entry',price,'mark',price,'reserve',reserve,'opened',p_day,'markDay',p_day);
         a.mood:=75;msg:=case when q->>'action'='long' then '買進 ' else '放空 ' end||sym||' @ '||price;kind:='fill';
       end if;
     end if;
     a.pending:=null;
   end if;
 end if;
 a.cursor:=p_day;a.version:=a.version+1;
 a.events:=jsonb_build_array(jsonb_build_object('day',p_day,'kind',kind,'text',msg,'source',p_source))||a.events;
 a.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(a.events) with ordinality t(e,ord) where ord<=100),'[]');
 update mochi_private.eod_account set cash=a.cash,realized=a.realized,position=a.position,pending=a.pending,cursor=a.cursor,version=a.version,mood=a.mood,events=a.events where id=a.id;
 if p_session='open' then update mochi_private.rooms set mood=a.mood,action=case when kind='fill' then 'trade' else action end,version=version+1,updated_at=clock_timestamp() where id='mochi-public'; end if;
 return mochi_private.eod_view(a);
end;$$;
revoke all on function public.mochi_eod_state(),public.mochi_eod_queue(text,text,int),public.mochi_eod_settle(date,text,jsonb,text) from public,anon,authenticated;
grant execute on function public.mochi_eod_state() to anon,authenticated,service_role;
grant execute on function public.mochi_eod_queue(text,text,int) to authenticated;
grant execute on function public.mochi_eod_settle(date,text,jsonb,text) to service_role;
-- Disable previous manual-price owner endpoint after this migration, to avoid two official accounts.
revoke execute on function public.mochi_order(text,text,numeric,int) from public,anon,authenticated;
commit;
-- No real brokerage; no competition eligibility; no costs, corporate actions or margin liquidation yet.
-- This is a new virtual ledger; do not silently migrate the old browser/preview holdings.
