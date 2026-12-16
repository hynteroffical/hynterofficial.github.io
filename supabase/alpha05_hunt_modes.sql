alter table hynter_private.lobbies add column if not exists game_mode text not null default 'classic' check(game_mode in ('classic','infection','manhunt'));
CREATE OR REPLACE FUNCTION public.hynter_match(op text, latitude double precision DEFAULT NULL::double precision, longitude double precision DEFAULT NULL::double precision)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare u uuid:=auth.uid(); l uuid; h uuid; st timestamptz; hunter uuid; r hynter_private.lobbies%rowtype; role_now text; finish timestamptz; w text; result jsonb;
begin
if u is null then raise exception 'Anmeldung erforderlich'; end if;
perform pg_advisory_xact_lock(481923);
select lobby,role into l,role_now from hynter_private.members where user_id=u limit 1;
if l is null then return null; end if;
select * into r from hynter_private.lobbies where id=l; h:=r.host; st:=r.starts_at; w:=r.winner;
finish:=st+make_interval(secs=>r.headstart_sec+r.power_time_offset,mins=>r.duration_min);
if st is not null and w is null then
if not exists(select 1 from hynter_private.members where lobby=l and role='Gejagter') then w:='Jäger';
elsif not exists(select 1 from hynter_private.members where lobby=l and role='Jäger') or now()>=finish then w:='Gejagte'; end if;
if w is not null then
insert into hynter_private.round_rewards(lobby,round_start,owner,xp,coins) select l,st,e.user_id,10*(case when exists(select 1 from hynter_private.power_items pi where pi.owner=e.user_id and pi.lobby=l and pi.round_start=st and pi.kind='Doppel-XP' and pi.used) then 2 else 1 end),5*(case when exists(select 1 from hynter_private.power_items pi where pi.owner=e.user_id and pi.lobby=l and pi.round_start=st and pi.kind='Coin Boost' and pi.used) then 2 else 1 end) from hynter_private.members e where e.lobby=l on conflict do nothing;
update hynter_private.lobbies set winner=w where id=l; update hynter_private.members set lat=null,lon=null,seen=null where lobby=l; end if;
end if;
if op in ('mode_classic','mode_infection','mode_manhunt') then
if h<>u or (st is not null and w is null) then raise exception 'Modus nicht änderbar'; end if;
r.game_mode:=substring(op from 6); update hynter_private.lobbies set game_mode=r.game_mode where id=l; update hynter_private.members set ready=false where lobby=l;
elsif op='start' then
if h<>u or (select count(*) from hynter_private.members where lobby=l)<2 then raise exception 'Nur Host, mindestens zwei Spieler'; end if;
if st is not null and w is null then raise exception 'Spiel läuft bereits'; end if;
if exists(select 1 from hynter_private.members where lobby=l and (not ready or heartbeat<=now()-interval '90 seconds')) then raise exception 'Alle Spieler müssen online und bereit sein'; end if;
select user_id into hunter from hynter_private.members where lobby=l order by random() limit 1;
update hynter_private.members set ready=false,role=case when (user_id=hunter) <> (r.game_mode='manhunt') then 'Jäger' else 'Gejagter' end,lat=null,lon=null,seen=null where lobby=l;
st:=now(); w:=null; r.power_time_offset:=0; finish:=st+make_interval(secs=>r.headstart_sec+r.power_time_offset,mins=>r.duration_min);
update hynter_private.lobbies set starts_at=st,winner=null,power_time_offset=0 where id=l;
elsif op='stop' then
if h<>u then raise exception 'Nur Host'; end if;
update hynter_private.lobbies set starts_at=null,winner=null where id=l; update hynter_private.members set role=null,lat=null,lon=null,seen=null where lobby=l; st:=null; w:=null;
elsif op='hide' then update hynter_private.members set lat=null,lon=null,seen=null where lobby=l and user_id=u;
elsif op='position' then
if st is not null and w is null and role_now in ('Jäger','Gejagter') then
if latitude is null or longitude is null or not(latitude between -90 and 90 and longitude between -180 and 180) then raise exception 'GPS ungültig'; end if;
update hynter_private.members set lat=latitude,lon=longitude,seen=now() where lobby=l and user_id=u;
end if;
elsif op<>'status' then raise exception 'Ungültige Aktion'; end if;
select role into role_now from hynter_private.members where lobby=l and user_id=u;
return jsonb_build_object('mode',r.game_mode,'active',st is not null and w is null,'host',h=u,'starts',st,'hunt_starts',st+make_interval(secs=>r.headstart_sec),'ends',finish,'server_now',now(),'winner',w,'xp',coalesce((select sum(xp) from hynter_private.round_rewards where owner=u),0),'coins',coalesce((select sum(coins) from hynter_private.round_rewards where owner=u),0),'duration',r.duration_min,'headstart',r.headstart_sec,'role',role_now,'players',coalesce((select jsonb_agg(jsonb_build_object('name',p.username,'role',m.role,'lat',case when m.user_id<>u then coalesce((select pi.lat from hynter_private.power_items pi where pi.owner=m.user_id and pi.lobby=l and pi.round_start=st and pi.kind in ('Radar-Frost','Täuschung','Fake GPS') and pi.effect_until>now() limit 1),m.lat) else m.lat end,'lon',case when m.user_id<>u then coalesce((select pi.lon from hynter_private.power_items pi where pi.owner=m.user_id and pi.lobby=l and pi.round_start=st and pi.kind='Radar-Frost' and pi.effect_until>now() limit 1),m.lon) else m.lon end)) from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l and m.seen>now()-interval '12 seconds' and m.role in ('Jäger','Gejagter') and (m.user_id=u or exists(select 1 from hynter_private.power_items x where x.owner=u and x.lobby=l and x.round_start=st and x.kind in ('Radar-Scan','Aufdecken','Satellit') and x.effect_until>now()) or not exists(select 1 from hynter_private.power_items pi where pi.owner=m.user_id and pi.lobby=l and pi.round_start=st and pi.kind in ('Unsichtbarkeit','Geistermodus','Skip','Silent Mode') and pi.effect_until>now())) and role_now is not null and st is not null and w is null and (now()>=st+make_interval(secs=>r.headstart_sec) or m.user_id=u)),'[]'::jsonb) || coalesce((select jsonb_agg(jsonb_build_object('name','Virtueller Doppelgänger','role','Gejagter','lat',pi.lat,'lon',pi.lon,'decoy',true)) from hynter_private.power_items pi join hynter_private.members mm on mm.user_id=pi.owner and mm.lobby=pi.lobby where pi.lobby=l and pi.round_start=st and pi.kind='Doppelgänger' and pi.effect_until>now() and mm.seen>now()-interval '12 seconds' and role_now='Jäger' and w is null and st is not null),'[]'::jsonb));
end $function$
;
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
if h<>u or (st is not null and now()<st+interval '30 minutes') or radius_m is null or radius_m not in (10,15,20,30) then raise exception 'Radius nicht änderbar'; end if;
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
