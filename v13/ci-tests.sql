\set ON_ERROR_STOP on
begin;
insert into mochi_private.owners values ('00000000-0000-0000-0000-000000000001');
set local role anon;
do $$ begin
 if (public.mochi_shared_state()->>'schema_version')::int<>13 then raise exception 'snapshot missing'; end if;
 if has_table_privilege(current_user,'mochi_private.eod_account','UPDATE') then raise exception 'public update access'; end if;
 if has_function_privilege(current_user,'public.mochi_eod_queue(text,text,int,numeric,text)','EXECUTE') then raise exception 'anon order access'; end if;
end $$;
select public.mochi_guest('feed');
do $$ begin
 if (public.mochi_shared_state()->'life'->>'food')::int<>88 then raise exception 'food not shared'; end if;
 if jsonb_array_length(public.mochi_shared_state()->'events')<>1 then raise exception 'guest archive'; end if;
 begin perform public.mochi_guest('feed'); raise exception 'cooldown not enforced'; exception when others then if sqlerrm not like 'cooldown:%' then raise; end if; end;
end $$;
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000002',true);
do $$ begin
 begin perform public.mochi_eod_queue('long','0050',1000,100,'etf'); raise exception 'guest traded'; exception when others then if sqlerrm<>'owner only' then raise; end if; end;
end $$;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000001',true);
select public.mochi_eod_queue('short','0050',1000,100,'etf');
do $$ begin
 if (public.mochi_shared_state()->'trade'->'pending'->>'held')::numeric<>322.50 then raise exception 'incorrect ETF prehold'; end if;
 if (public.mochi_shared_state()->'trade'->>'available')::numeric<>999677.50 then raise exception 'incorrect free cash'; end if;
 if jsonb_array_length(public.mochi_shared_state()->'events')<>2 then raise exception 'order archive'; end if;
end $$;
reset role;
-- Simulate a prior-day order with the next session also in the past.
update mochi_private.eod_account set cursor=(now() at time zone 'Asia/Taipei')::date-2,
 pending=jsonb_set(pending,'{earliest}',to_jsonb((now() at time zone 'Asia/Taipei')::date-1));
set local role service_role;
select set_config('request.jwt.claim.role','service_role',true);
select public.mochi_eod_settle((now() at time zone 'Asia/Taipei')::date-1,'open','{"0050":100}','CI simulated close');
reset role;
do $$ begin
 if (public.mochi_eod_state()->'position'->>'type')<>'etf' then raise exception 'wrong type'; end if;
 if (public.mochi_eod_state()->>'tax_paid')::numeric<>100 then raise exception 'ETF tax wrong'; end if;
 if (public.mochi_eod_state()->>'cash')::numeric<>899677.50 then raise exception 'cash mismatch'; end if;
 if (select count(*) from mochi_private.event_archive)<>3 then raise exception 'archive mismatch'; end if;
end $$;
rollback;
