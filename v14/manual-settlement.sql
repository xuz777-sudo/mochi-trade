-- V1.4-A: dedicated manual-test shared ledger; official settlement stays disabled.
begin;
alter table mochi_private.eod_account add column if not exists settlement_mode text not null default 'manual_test' check(settlement_mode in ('manual_test','official'));
create or replace function mochi_private.eod_settle_core(p_day date,p_session text,p_quotes jsonb,p_source text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a mochi_private.eod_account; q jsonb; sym text; price numeric; pnl numeric; reserve numeric; c jsonb; net numeric; msg text; kind text:='mark'; local_now timestamp;
begin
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
     if price::text in ('NaN','Infinity','-Infinity') or price<=0 or price>1000000 or price<>round(price,2) then raise exception 'invalid price'; end if;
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
revoke all on function mochi_private.eod_settle_core(date,text,jsonb,text) from public,anon,authenticated,service_role;
create or replace function public.mochi_eod_settle(p_day date,p_session text,p_quotes jsonb,p_source text)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if auth.role() is distinct from 'service_role' then raise exception 'service only'; end if;
 if (select settlement_mode from mochi_private.eod_account where id='mochi-public' for update) is distinct from 'official' then raise exception 'official settlement disabled in manual test mode'; end if;
 return mochi_private.eod_settle_core(p_day,p_session,p_quotes,p_source);
end;$$;
revoke all on function public.mochi_eod_settle(date,text,jsonb,text) from public,anon,authenticated;
grant execute on function public.mochi_eod_settle(date,text,jsonb,text) to service_role;
create or replace function public.mochi_manual_settle(p_day date,p_session text,p_symbol text default null,p_price numeric default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a mochi_private.eod_account; sym text; quotes jsonb:='{}'; t timestamp;
begin
 if not public.mochi_is_owner() then raise exception 'owner only'; end if;
 select * into strict a from mochi_private.eod_account where id='mochi-public' for update;
 if a.settlement_mode<>'manual_test' then raise exception 'manual mode disabled'; end if;
 t:=clock_timestamp() at time zone 'Asia/Taipei';
 if p_day is null or p_day<>a.cursor+1 or p_day>t::date or (p_day=t::date and t::time<time '15:30') then raise exception 'settle consecutive days after 15:30 only'; end if;
 if p_session is null or p_session not in ('open','closed') then raise exception 'invalid session'; end if;
 if extract(isodow from p_day) in (6,7) and p_session='open' then raise exception 'weekend closed'; end if;
 if p_session='open' then
   if a.position is not null then sym:=a.position->>'symbol';
   elsif a.pending is not null and (a.pending->>'earliest')::date<=p_day then sym:=a.pending->>'symbol'; end if;
   if sym is not null then
     if upper(trim(p_symbol)) is distinct from sym then raise exception 'symbol changed; refresh before settlement'; end if;
     if p_price is null or p_price::text in ('NaN','Infinity','-Infinity') or p_price<=0 or p_price>1000000 or p_price<>round(p_price,2) then raise exception 'valid manual close required'; end if;
     quotes:=jsonb_build_object(sym,p_price);
   end if;
 end if;
 return mochi_private.eod_settle_core(p_day,p_session,quotes,'manual_test / 主人手動模擬結算，非官方行情');
end;$$;
revoke all on function public.mochi_manual_settle(date,text,text,numeric) from public,anon,authenticated;
grant execute on function public.mochi_manual_settle(date,text,text,numeric) to authenticated;
commit;
