alter table hynter_private.lobbies drop constraint lobbies_catch_radius_check, add constraint lobbies_catch_radius_check check (catch_radius in (5,10,15,20,30));
CREATE OR REPLACE FUNCTION public.hynter_capture(op text, target_id uuid DEFAULT NULL::uuid, radius_m integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare u uuid:=auth.uid(); l uuid; h uuid; st timestamptz; r integer; me hynter_private.members%rowtype; other hynter_private.members%rowtype; d double precision; shield uuid; breaker uuid; req hynter_private.catches%rowtype;
begin
if u is null then raise exception 'Anmeldung erforderlich'; end if;
perform pg_advisory_xact_lock(481923);
select * into me from hynter_private.members where user_id=u limit 1;
l:=me.lobby;
if l is null then return null; end if;
select host,starts_at,catch_radius into h,st,r from hynter_private.lobbies where id=l;
if op='radius' then
if h<>u or (st is not null and now()<st+interval '30 minutes') or radius_m is null or radius_m not in (5,10,15,20,30) then raise exception 'Radius nicht änderbar'; end if;
update hynter_private.lobbies set catch_radius=radius_m where id=l; r:=radius_m;
elsif op in ('request','accept','reject') then
if st is null or now()<st or now()>=st+interval '30 minutes' then raise exception 'Kein aktives Spiel'; end if;
if op='request' then
select * into other from hynter_private.members where lobby=l and user_id=target_id;
if me.role is distinct from 'Jäger' or other.role is distinct from 'Gejagter' or me.seen is null or other.seen is null or me.seen<now()-interval '12 seconds' or other.seen<now()-interval '12 seconds' or me.lat is null or other.lat is null or me.lon is null or other.lon is null then raise exception 'GPS oder Rolle ungültig'; end if;
d:=6371000*2*asin(sqrt(least(1.0,power(sin(radians(other.lat-me.lat)/2),2)+cos(radians(me.lat))*cos(radians(other.lat))*power(sin(radians(other.lon-me.lon)/2),2))));
if d>r+(case when exists(select 1 from hynter_private.power_items where owner=u and lobby=l and round_start=st and kind='Super-Fangradius' and effect_until>now()) then 10 else 0 end) then raise exception 'Ausserhalb Fangradius'; end if; select id into shield from hynter_private.power_items where lobby=l and round_start=st and owner=target_id and kind='Schutzschild' and effect_until>now() order by effect_until limit 1; if shield is not null then select id into breaker from hynter_private.power_items where lobby=l and round_start=st and owner=u and kind='Schildbrecher' and effect_until>now() order by effect_until limit 1; update hynter_private.power_items set effect_until=null where id=shield; if breaker is null then return jsonb_build_object('radius',r,'host',h=u,'role',me.role,'active',true,'targets','[]'::jsonb,'incoming',null,'blocked',true); end if; update hynter_private.power_items set effect_until=null where id=breaker; end if;
insert into hynter_private.catches(lobby,round_start,hunter,target) values(l,st,u,target_id) on conflict(lobby,round_start,target) do update set hunter=excluded.hunter,requested=now() where hynter_private.catches.requested<now()-interval '30 seconds';
else
select * into req from hynter_private.catches where lobby=l and round_start=st and target=u and requested>now()-interval '30 seconds';
if not found or me.role is distinct from 'Gejagter' then raise exception 'Keine gültige Anfrage'; end if;
if op='accept' then
if not exists(select 1 from hynter_private.members where lobby=l and user_id=req.hunter and role='Jäger') then raise exception 'Jäger nicht mehr aktiv'; end if;
if exists(select 1 from hynter_private.power_items where owner=u and lobby=l and round_start=st and kind='Zweite Chance' and effect_until>now()) then update hynter_private.power_items set effect_until=null where owner=u and lobby=l and round_start=st and kind='Zweite Chance'; else update hynter_private.members set role=case when (select game_mode from hynter_private.lobbies where id=l)='infection' then 'Jäger' else 'Zuschauer' end,lat=null,lon=null,seen=null where lobby=l and user_id=u; end if;
end if;
delete from hynter_private.catches where lobby=l and round_start=st and target=u;
end if;
elsif op<>'status' then raise exception 'Ungültige Aktion'; end if;
return jsonb_build_object('radius',r,'host',h=u,'role',(select role from hynter_private.members where lobby=l and user_id=u),'active',coalesce(now()>=st and now()<st+interval '30 minutes',false),'targets',coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',p.username)) from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l and m.role='Gejagter' and me.role='Jäger' and m.seen>now()-interval '12 seconds'),'[]'::jsonb),'incoming', (select p.username from hynter_private.catches c join public.hynter_profiles p on p.user_id=c.hunter where c.lobby=l and c.round_start=st and c.target=u and c.requested>now()-interval '30 seconds'));
end $function$
;