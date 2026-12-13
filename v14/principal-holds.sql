-- V1.4-B. Holds are reservations, never a second cash debit.
begin;
create or replace function public.mochi_eod_queue(p_action text,p_symbol text default null,p_qty int default null,p_reference numeric default null,p_type text default 'stock')
returns jsonb language plpgsql security definer set search_path='' as $$
declare a mochi_private.eod_account; local_now timestamp; first_day date; sym text; qty int; ref numeric; estimate jsonb; held numeric; principal numeric; fee_hold numeric; product_type text;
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
 principal:=case when p_action in ('long','short') then round(ref*qty,2) else 0 end;
 if p_action<>'close' and (principal>a.cash*.5 or principal+(estimate->>'total')::numeric>a.cash) then raise exception 'insufficient cash or exceeds 50 percent position limit'; end if;
 fee_hold:=least(greatest(0,a.cash-principal),(estimate->>'total')::numeric);
 held:=principal+fee_hold;
 a.pending:=jsonb_build_object('action',p_action,'symbol',sym,'qty',qty,'submitted',clock_timestamp(),'earliest',first_day,'reference',ref,'type',product_type,'estimate',estimate,'principalHeld',principal,'feeHeld',fee_hold,'lockedQty',case when p_action='close' then qty else 0 end,'held',held);
 a.version:=a.version+1;
 a.events:=jsonb_build_array(jsonb_build_object('day',local_now::date,'kind','order','text','已預約 '||p_action||' '||sym||'；最早 '||first_day||'；本金凍結 '||principal||'、費用凍結 '||fee_hold||' MC'))||a.events;
 a.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(a.events) with ordinality t(e,ord) where ord<=100),'[]');
 update mochi_private.eod_account set pending=a.pending,version=a.version,events=a.events where id=a.id;
 return mochi_private.eod_view(a);
end;$$;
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
       if reserve>a.cash*.5 or reserve+(c->>'total')::numeric>a.cash then msg:='資金不足或超過50%測試資金上限，委託退回，全部預扣解除';kind:='reject';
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
       msg:=msg||'；凍結與實際支出差額 '||((q->>'held')::numeric-(c->>'total')::numeric-case when q->>'action' in ('long','short') then reserve else 0 end);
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
-- Reconcile existing reservations without changing cash, realized P&L or holdings.
do $$
declare a mochi_private.eod_account; principal numeric; fee_hold numeric; need numeric; q jsonb; msg text;
begin
 select * into strict a from mochi_private.eod_account where id='mochi-public' for update;
 q:=a.pending;
 if q is not null and not(q?'principalHeld') then
   principal:=case when q->>'action' in ('long','short') then round((q->>'reference')::numeric*(q->>'qty')::int,2) else 0 end;
   need:=(q->'estimate'->>'total')::numeric;
   if q->>'action' in ('long','short') and (principal>a.cash*.5 or principal+need>a.cash) then
     raise exception 'Existing pending reservation exceeds available cash or position limit; owner must cancel it before migrating';
   end if;
   fee_hold:=least(greatest(0,a.cash-principal),need);
   a.pending:=q||jsonb_build_object('principalHeld',principal,'feeHeld',fee_hold,'lockedQty',case when q->>'action'='close' then (q->>'qty')::int else 0 end,'held',principal+fee_hold);
   a.version:=a.version+1;
   msg:='原預約 '||(q->>'symbol')||' 補足本金凍結 '||principal||' MC；合計凍結 '||(principal+fee_hold)||' MC';
   a.events:=jsonb_build_array(jsonb_build_object('day',(clock_timestamp() at time zone 'Asia/Taipei')::date,'kind','hold_upgrade','text',msg))||a.events;
   a.events:=coalesce((select jsonb_agg(e order by ord) from jsonb_array_elements(a.events) with ordinality x(e,ord) where ord<=100),'[]');
   update mochi_private.eod_account set pending=a.pending,version=a.version,events=a.events where id=a.id;
 end if;
end;$$;
revoke all on function mochi_private.eod_settle_core(date,text,jsonb,text) from public,anon,authenticated,service_role;
revoke all on function public.mochi_eod_queue(text,text,int,numeric,text) from public,anon,authenticated;
grant execute on function public.mochi_eod_queue(text,text,int,numeric,text) to authenticated;
commit;
