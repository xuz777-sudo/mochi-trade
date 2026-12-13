-- V1.6-A: bounded public recap from already-public event archive.
begin;
create or replace function public.mochi_daily_recap(p_day date) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare lo timestamptz; hi timestamptz; today date; result jsonb;
begin
 today:=(now() at time zone 'Asia/Taipei')::date;
 if p_day is null or p_day>today or p_day<today-365 then raise exception 'date outside recap range'; end if;
 lo:=p_day::timestamp at time zone 'Asia/Taipei';
 hi:=(p_day+1)::timestamp at time zone 'Asia/Taipei';
 with day_events as (
  select source,version,recorded_at,payload,case
   when source='trade' and payload->>'kind'='fill' then 'fill'
   when source='trade' and payload->>'kind' in ('order','cancel','reject','mark') then 'trade'
   when source='life' and payload->>'kind'='guest' then 'guest'
   when source='life' and payload->>'kind'='autonomous' and payload->>'action' in ('feed','drink','rest','play') then payload->>'action'
   else 'other' end as category
  from mochi_private.event_archive where recorded_at>=lo and recorded_at<hi
 ), ranked as (
  select *,row_number() over(partition by category order by recorded_at desc,version desc) rn from day_events
 ), chosen as (
  select * from ranked where rn=1 order by case category when 'fill' then 0 when 'trade' then 1 when 'guest' then 2 when 'feed' then 3 when 'drink' then 4 when 'play' then 5 when 'rest' then 6 else 7 end limit 6
 )
 select jsonb_build_object('day',p_day,'timezone','Asia/Taipei','partial',p_day=today,'generated_at',now(),
  'counts',jsonb_build_object('total',(select count(*) from day_events),'guests',(select count(*) from day_events where source='life' and payload->>'kind'='guest'),'autonomous',(select count(*) from day_events where source='life' and payload->>'kind'='autonomous'),'fills',(select count(*) from day_events where category='fill')),
  'events',coalesce((select jsonb_agg(jsonb_build_object('source',source,'category',category,'time',recorded_at,'text',left(payload->>'text',240),'action',payload->>'action','kind',payload->>'kind') order by recorded_at,source,version) from chosen),'[]'::jsonb))
 into result;
 return result;
end;$$;
revoke all on function public.mochi_daily_recap(date) from public,anon,authenticated;
grant execute on function public.mochi_daily_recap(date) to anon,authenticated;
commit;
