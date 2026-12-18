-- HYNTER Alpha 0.6: preserve existing user accounts and match history.
-- Apply as one transaction after review. Requires an authorized Supabase migration.
alter table hynter_private.lobbies drop constraint lobbies_game_mode_check;
alter table hynter_private.lobbies add constraint lobbies_game_mode_check check(game_mode in ('classic','infection','manhunt','battle_royale','ctf','team_hunt'));
CREATE OR REPLACE FUNCTION public.hynter_lobby(action text, invite text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare u uuid:=auth.uid(); l uuid; c text; h uuid; result jsonb; active boolean;
begin
if u is null or not exists(select 1 from public.hynter_profiles where user_id=u) then raise exception 'HYNTER-Profil erforderlich'; end if;
perform pg_advisory_xact_lock(481923);
select m.lobby into l from hynter_private.members m where m.user_id=u limit 1;
if action='create' then
if l is not null then raise exception 'Verlasse zuerst deine Lobby'; end if;
insert into hynter_private.lobbies(code,host) values(upper(substr(replace(gen_random_uuid()::text,'-',''),1,8)),u) returning id into l;
insert into hynter_private.members(lobby,user_id) values(l,u);
elsif action='join' then
if l is not null then raise exception 'Verlasse zuerst deine Lobby'; end if;
select id into l from hynter_private.lobbies where code=upper(trim(invite)) and starts_at is null;
if l is null then raise exception 'Code ungültig oder Spiel läuft'; end if;
if (select count(*) from hynter_private.members where lobby=l)>=20 then raise exception 'Lobby voll'; end if;
insert into hynter_private.members(lobby,user_id) values(l,u);
elsif action='leave' then
delete from hynter_private.members where lobby=l and user_id=u;
update hynter_private.lobbies set host=(select user_id from hynter_private.members where lobby=l order by heartbeat desc,user_id limit 1) where id=l and host=u and exists(select 1 from hynter_private.members where lobby=l);
delete from hynter_private.lobbies where id=l and not exists(select 1 from hynter_private.members where lobby=l);
return null;
elsif action='ready' then
update hynter_private.members set ready=not ready where lobby=l and user_id=u and exists(select 1 from hynter_private.lobbies where id=l and (starts_at is null or winner is not null));
elsif action<>'status' then raise exception 'Ungültige Aktion'; end if;
if l is null then return null; end if;
update hynter_private.members set heartbeat=now() where lobby=l and user_id=u;
update hynter_private.lobbies set host=u where id=l and not exists(select 1 from hynter_private.members m where m.lobby=l and m.user_id=host and m.heartbeat>now()-interval '90 seconds');
select code,host,(starts_at is not null and winner is null) into c,h,active from hynter_private.lobbies where id=l;
select jsonb_build_object('code',c,'round_name',(select round_name from hynter_private.lobbies where id=l),'powerups_enabled',(select powerups_enabled from hynter_private.lobbies where id=l),'host',h=u,'active',active,'ready',bool_or(m.user_id=u and m.ready),'all_ready',count(*)>=2 and bool_and(m.ready and m.heartbeat>now()-interval '90 seconds'),'players',coalesce(jsonb_agg(jsonb_build_object('name',p.username,'host',m.user_id=h,'ready',m.ready,'online',m.heartbeat>now()-interval '90 seconds')),'[]'::jsonb)) into result from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l;
return result;
end $function$;

CREATE OR REPLACE FUNCTION hynter_private.guard_capture()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
if not exists(select 1 from hynter_private.lobbies l where l.id=new.lobby and l.winner is null and now()>=l.starts_at+make_interval(secs=>l.headstart_sec) and now()<l.starts_at+make_interval(secs=>l.headstart_sec+l.power_time_offset,mins=>l.duration_min)) then raise exception 'Fang erst während der Jagd möglich'; end if;
return new; end $function$;

CREATE OR REPLACE FUNCTION hynter_private.br_tick(l uuid, observed timestamp with time zone)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare r hynter_private.lobbies%rowtype; radius double precision; survivors integer; victor text;
begin
select * into r from hynter_private.lobbies where id=l for update;
if r.game_mode <> 'battle_royale' or r.starts_at is null or r.winner is not null or r.zone_initial_radius is null then return r.winner; end if;
if observed<r.starts_at+make_interval(secs=>r.headstart_sec) then return null; end if;
radius:=hynter_private.zone_radius(r.zone_initial_radius,extract(epoch from observed-r.starts_at)-r.headstart_sec,greatest(1,r.duration_min*60+r.power_time_offset));
update hynter_private.members set zone_outside_since=case when hynter_private.zone_outside(lat,lon,r.zone_center_lat,r.zone_center_lon,radius) then coalesce(zone_outside_since,observed) else null end where lobby=l and zone_eliminated_at is null and seen>observed-interval '12 seconds';
update hynter_private.members set zone_eliminated_at=observed where lobby=l and zone_eliminated_at is null and seen>observed-interval '12 seconds' and hynter_private.zone_eliminated(zone_outside_since,observed);
update hynter_private.members set zone_eliminated_at=observed where lobby=l and zone_eliminated_at is null and observed>=r.starts_at+make_interval(secs=>r.headstart_sec+90) and (seen is null or seen<observed-interval '90 seconds');
select count(*) into survivors from hynter_private.members where lobby=l and zone_eliminated_at is null;
if survivors=1 then select p.username into victor from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l and m.zone_eliminated_at is null; victor:=coalesce(victor,'Letzter Spieler');
elsif survivors=0 or observed>=r.starts_at+make_interval(mins=>r.duration_min,secs=>r.headstart_sec+r.power_time_offset) then victor:='Unentschieden'; end if;
if victor is not null then update hynter_private.lobbies set winner=victor where id=l; end if;
return victor;
end $function$;

CREATE OR REPLACE FUNCTION public.hynter_capture(op text, target_id uuid DEFAULT NULL::uuid, radius_m integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare u uuid:=auth.uid(); l uuid; h uuid; st timestamptz; r integer; me hynter_private.members%rowtype; other hynter_private.members%rowtype; d double precision; shield uuid; breaker uuid; req hynter_private.catches%rowtype; game hynter_private.lobbies%rowtype; playing boolean;
begin
if u is null then raise exception 'Anmeldung erforderlich'; end if;
perform pg_advisory_xact_lock(481923);
select * into me from hynter_private.members where user_id=u limit 1;
l:=me.lobby;
if l is null then return null; end if;
select * into game from hynter_private.lobbies where id=l; h:=game.host; st:=game.starts_at; r:=game.catch_radius; playing:=coalesce(game.winner is null and now()>=st+make_interval(secs=>game.headstart_sec) and now()<st+make_interval(secs=>game.headstart_sec+game.power_time_offset,mins=>game.duration_min) and game.game_mode not in ('battle_royale','ctf'),false);
if op='radius' then
if h<>u or (st is not null and game.winner is null) or radius_m is null or radius_m not in (5,10,15,20,30) then raise exception 'Radius nicht änderbar'; end if;
update hynter_private.lobbies set catch_radius=radius_m where id=l; r:=radius_m;
elsif op in ('request','accept','reject') then
if not playing then raise exception 'Kein aktives Spiel'; end if;
if op='request' then
select * into other from hynter_private.members where lobby=l and user_id=target_id;
if other.user_id is null or other.user_id=u or not coalesce((case when game.game_mode='team_hunt' then me.ctf_team<>other.ctf_team and me.role='Jäger' and other.role='Jäger' else me.role='Jäger' and other.role='Gejagter' end),false) or me.seen is null or other.seen is null or me.seen<now()-interval '12 seconds' or other.seen<now()-interval '12 seconds' or me.lat is null or other.lat is null or me.lon is null or other.lon is null then raise exception 'GPS oder Rolle ungültig'; end if;
d:=6371000*2*asin(sqrt(least(1.0,power(sin(radians(other.lat-me.lat)/2),2)+cos(radians(me.lat))*cos(radians(other.lat))*power(sin(radians(other.lon-me.lon)/2),2))));
if d>r+(case when exists(select 1 from hynter_private.power_items where owner=u and lobby=l and round_start=st and kind='Super-Fangradius' and effect_until>now()) then 10 else 0 end) then raise exception 'Ausserhalb Fangradius'; end if; select id into shield from hynter_private.power_items where lobby=l and round_start=st and owner=target_id and kind='Schutzschild' and effect_until>now() order by effect_until limit 1; if shield is not null then select id into breaker from hynter_private.power_items where lobby=l and round_start=st and owner=u and kind='Schildbrecher' and effect_until>now() order by effect_until limit 1; update hynter_private.power_items set effect_until=null where id=shield; if breaker is null then return jsonb_build_object('radius',r,'host',h=u,'role',me.role,'active',true,'targets','[]'::jsonb,'incoming',null,'blocked',true); end if; update hynter_private.power_items set effect_until=null where id=breaker; end if;
insert into hynter_private.catches(lobby,round_start,hunter,target) values(l,st,u,target_id) on conflict(lobby,round_start,target) do update set hunter=excluded.hunter,requested=now() where hynter_private.catches.requested<now()-interval '30 seconds';
else
select * into req from hynter_private.catches where lobby=l and round_start=st and target=u and requested>now()-interval '30 seconds';
if not found or me.role='Zuschauer' then raise exception 'Keine gültige Anfrage'; end if;
if op='accept' then
if not exists(select 1 from hynter_private.members where lobby=l and user_id=req.hunter and role='Jäger' and (game.game_mode<>'team_hunt' or ctf_team<>me.ctf_team)) then raise exception 'Jäger nicht mehr aktiv'; end if;
if exists(select 1 from hynter_private.power_items where owner=u and lobby=l and round_start=st and kind='Zweite Chance' and effect_until>now()) then update hynter_private.power_items set effect_until=null where owner=u and lobby=l and round_start=st and kind='Zweite Chance'; else update hynter_private.members set role=case when (select game_mode from hynter_private.lobbies where id=l)='infection' then 'Jäger' else 'Zuschauer' end,lat=null,lon=null,seen=null,display_lat=null,display_lon=null,display_bucket=null where lobby=l and user_id=u; end if;
end if;
delete from hynter_private.catches where lobby=l and round_start=st and target=u;
end if;
elsif op<>'status' then raise exception 'Ungültige Aktion'; end if;
return jsonb_build_object('radius',r,'host',h=u,'role',(select role from hynter_private.members where lobby=l and user_id=u),'active',playing,'targets',coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'name',p.username)) from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l and playing and m.user_id<>u and (case when game.game_mode='team_hunt' then m.ctf_team<>me.ctf_team and m.role='Jäger' and me.role='Jäger' else m.role='Gejagter' and me.role='Jäger' end) and me.seen>now()-interval '12 seconds' and m.seen>now()-interval '12 seconds' and hynter_private.distance_m(me.lat,me.lon,m.lat,m.lon)<=r+(case when exists(select 1 from hynter_private.power_items where owner=u and lobby=l and round_start=st and kind='Super-Fangradius' and effect_until>now()) then 10 else 0 end)),'[]'::jsonb),'incoming', (select p.username from hynter_private.catches c join public.hynter_profiles p on p.user_id=c.hunter where c.lobby=l and c.round_start=st and c.target=u and c.requested>now()-interval '30 seconds'));
end $function$;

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
if r.game_mode='battle_royale' then w:=hynter_private.br_tick(l,now());
elsif r.game_mode='team_hunt' then
if not exists(select 1 from hynter_private.members where lobby=l and ctf_team='Rot' and role='Jäger') then w:='Team Blau'; elsif not exists(select 1 from hynter_private.members where lobby=l and ctf_team='Blau' and role='Jäger') then w:='Team Rot'; elsif now()>=finish then
select case when count(*) filter(where ctf_team='Rot' and role='Jäger')>count(*) filter(where ctf_team='Blau' and role='Jäger') then 'Team Rot' when count(*) filter(where ctf_team='Blau' and role='Jäger')>count(*) filter(where ctf_team='Rot' and role='Jäger') then 'Team Blau' else 'Unentschieden' end into w from hynter_private.members where lobby=l; end if;
elsif r.game_mode='ctf' then
if r.ctf_red_score>=3 then w:='Team Rot'; elsif r.ctf_blue_score>=3 then w:='Team Blau'; elsif now()>=finish then w:=case when r.ctf_red_score>r.ctf_blue_score then 'Team Rot' when r.ctf_blue_score>r.ctf_red_score then 'Team Blau' else 'Unentschieden' end; end if;
elsif not exists(select 1 from hynter_private.members where lobby=l and role='Gejagter') then w:='Jäger';
elsif not exists(select 1 from hynter_private.members where lobby=l and role='Jäger') or now()>=finish then w:='Gejagte'; end if;
if w is not null then
insert into hynter_private.round_rewards(lobby,round_start,owner,xp,coins) select l,st,e.user_id,10*(case when exists(select 1 from hynter_private.power_items pi where pi.owner=e.user_id and pi.lobby=l and pi.round_start=st and pi.kind='Doppel-XP' and pi.used) then 2 else 1 end),5*(case when exists(select 1 from hynter_private.power_items pi where pi.owner=e.user_id and pi.lobby=l and pi.round_start=st and pi.kind='Coin Boost' and pi.used) then 2 else 1 end) from hynter_private.members e where e.lobby=l on conflict do nothing;
update hynter_private.lobbies set winner=w where id=l; update hynter_private.members set lat=null,lon=null,seen=null,display_lat=null,display_lon=null,display_bucket=null where lobby=l; end if;
end if;
if op in ('mode_classic','mode_infection','mode_manhunt','mode_battle_royale','mode_ctf','mode_team_hunt') then
if h<>u or (st is not null and w is null) then raise exception 'Modus nicht änderbar'; end if;
r.game_mode:=substring(op from 6); update hynter_private.lobbies set game_mode=r.game_mode where id=l; update hynter_private.members set ready=false where lobby=l;
elsif op='start' then
if h<>u or (select count(*) from hynter_private.members where lobby=l)<2 then raise exception 'Nur Host, mindestens zwei Spieler'; end if;
if st is not null and w is null then raise exception 'Spiel läuft bereits'; end if;
if exists(select 1 from hynter_private.members where lobby=l and (not ready or heartbeat<=now()-interval '90 seconds')) then raise exception 'Alle Spieler müssen online und bereit sein'; end if;
if r.game_mode='battle_royale' then
if coalesce(jsonb_array_length(r.field_points),0)<3 then raise exception 'Spielfeld zuerst festlegen'; end if;
select avg((p->>0)::double precision),avg((p->>1)::double precision) into r.zone_center_lat,r.zone_center_lon from jsonb_array_elements(r.field_points) p;
select min(hynter_private.distance_m(r.zone_center_lat,r.zone_center_lon,(p->>0)::double precision,(p->>1)::double precision)) into r.zone_initial_radius from jsonb_array_elements(r.field_points) p;
if r.zone_initial_radius<20 then raise exception 'Spielfeld zu klein'; end if;
update hynter_private.lobbies set zone_center_lat=r.zone_center_lat,zone_center_lon=r.zone_center_lon,zone_initial_radius=r.zone_initial_radius where id=l;
end if;
update hynter_private.members set zone_outside_since=null,zone_eliminated_at=null,ctf_team=null,ctf_carry=false where lobby=l;
select user_id into hunter from hynter_private.members where lobby=l order by random() limit 1;
update hynter_private.members set display_lat=null,display_lon=null,display_bucket=null,ready=false,role=case when r.game_mode='battle_royale' then 'Gejagter' when (user_id=hunter) <> (r.game_mode='manhunt') then 'Jäger' else 'Gejagter' end,lat=null,lon=null,seen=null where lobby=l;
if r.game_mode='ctf' then
if coalesce(jsonb_array_length(r.field_points),0)<3 then raise exception 'Spielfeld zuerst festlegen'; end if;
r.ctf_red:=r.field_points->0; r.ctf_blue:=r.field_points->(jsonb_array_length(r.field_points)/2);
if hynter_private.distance_m((r.ctf_red->>0)::float8,(r.ctf_red->>1)::float8,(r.ctf_blue->>0)::float8,(r.ctf_blue->>1)::float8)<60 then raise exception 'Basen mindestens 60 m auseinander'; end if;
update hynter_private.lobbies set ctf_red=r.ctf_red,ctf_blue=r.ctf_blue,ctf_red_score=0,ctf_blue_score=0 where id=l;
r.ctf_red_score:=0;r.ctf_blue_score:=0;
with ranked as (select user_id,row_number() over(order by random()) n from hynter_private.members where lobby=l) update hynter_private.members m set ctf_team=case when ranked.n%2=0 then 'Rot' else 'Blau' end,ctf_carry=false,role='Gejagter' from ranked where m.lobby=l and m.user_id=ranked.user_id;
elsif r.game_mode='team_hunt' then
with ranked as (select user_id,row_number() over(order by random()) n from hynter_private.members where lobby=l) update hynter_private.members m set ctf_team=case when ranked.n%2=0 then 'Rot' else 'Blau' end,role='Jäger' from ranked where m.lobby=l and m.user_id=ranked.user_id;
end if;
st:=now(); w:=null; r.power_time_offset:=0; finish:=st+make_interval(secs=>r.headstart_sec+r.power_time_offset,mins=>r.duration_min);
update hynter_private.lobbies set starts_at=st,winner=null,power_time_offset=0 where id=l;
elsif op='stop' then
if h<>u then raise exception 'Nur Host'; end if;
update hynter_private.lobbies set starts_at=null,winner=null where id=l; update hynter_private.members set role=null,lat=null,lon=null,seen=null,display_lat=null,display_lon=null,display_bucket=null,ready=false,ctf_carry=false where lobby=l; st:=null; w:=null;
elsif op='hide' then update hynter_private.members set lat=null,lon=null,seen=null,display_lat=null,display_lon=null,display_bucket=null where lobby=l and user_id=u;
elsif op='position' then
if st is not null and w is null and role_now in ('Jäger','Gejagter') and exists(select 1 from hynter_private.members where lobby=l and user_id=u and zone_eliminated_at is null) then
if latitude is null or longitude is null or not(latitude between -90 and 90 and longitude between -180 and 180) then raise exception 'GPS ungültig'; end if;
update hynter_private.members set lat=latitude,lon=longitude,seen=now(),display_lat=case when display_bucket is distinct from floor(extract(epoch from now()-st)/greatest(1,r.location_interval))::bigint then latitude else display_lat end,display_lon=case when display_bucket is distinct from floor(extract(epoch from now()-st)/greatest(1,r.location_interval))::bigint then longitude else display_lon end,display_bucket=floor(extract(epoch from now()-st)/greatest(1,r.location_interval))::bigint where lobby=l and user_id=u;
if r.game_mode='ctf' and now()>=st+make_interval(secs=>r.headstart_sec) then
declare team text; carrying boolean; own_base jsonb; enemy_base jsonb;
begin
select ctf_team,ctf_carry into team,carrying from hynter_private.members where lobby=l and user_id=u;
own_base:=case when team='Rot' then r.ctf_red else r.ctf_blue end; enemy_base:=case when team='Rot' then r.ctf_blue else r.ctf_red end;
if carrying and hynter_private.distance_m(latitude,longitude,(own_base->>0)::float8,(own_base->>1)::float8)<=15 then
update hynter_private.members set ctf_carry=false where lobby=l and user_id=u;
update hynter_private.lobbies set ctf_red_score=ctf_red_score+(case when team='Rot' then 1 else 0 end),ctf_blue_score=ctf_blue_score+(case when team='Blau' then 1 else 0 end) where id=l returning ctf_red_score,ctf_blue_score into r.ctf_red_score,r.ctf_blue_score;
elsif not carrying and hynter_private.distance_m(latitude,longitude,(enemy_base->>0)::float8,(enemy_base->>1)::float8)<=15 and not exists(select 1 from hynter_private.members where lobby=l and ctf_team=team and ctf_carry) then
update hynter_private.members set ctf_carry=true where lobby=l and user_id=u;
end if;
end;
end if;
end if;
elsif op<>'status' then raise exception 'Ungültige Aktion'; end if;
select role into role_now from hynter_private.members where lobby=l and user_id=u;
return jsonb_build_object('mode',r.game_mode,'team',(select ctf_team from hynter_private.members where lobby=l and user_id=u),'ctf',case when r.game_mode='ctf' then jsonb_build_object('red',r.ctf_red,'blue',r.ctf_blue,'red_score',r.ctf_red_score,'blue_score',r.ctf_blue_score,'team',(select ctf_team from hynter_private.members where lobby=l and user_id=u),'carrying',(select ctf_carry from hynter_private.members where lobby=l and user_id=u)) else null end,'zone',case when r.game_mode='battle_royale' and st is not null then jsonb_build_object('lat',r.zone_center_lat,'lon',r.zone_center_lon,'radius',hynter_private.zone_radius(r.zone_initial_radius,greatest(0,extract(epoch from now()-st)-r.headstart_sec),greatest(1,r.duration_min*60+r.power_time_offset))) else null end,'eliminated',(select zone_eliminated_at is not null from hynter_private.members where lobby=l and user_id=u),'outside_since',(select zone_outside_since from hynter_private.members where lobby=l and user_id=u),'active',st is not null and w is null,'host',h=u,'starts',st,'hunt_starts',st+make_interval(secs=>r.headstart_sec),'ends',finish,'server_now',now(),'winner',w,'xp',coalesce((select sum(xp) from hynter_private.round_rewards where owner=u),0),'coins',coalesce((select sum(coins) from hynter_private.round_rewards where owner=u),0),'location_window',r.location_window,'location_interval',r.location_interval,'duration',r.duration_min,'headstart',r.headstart_sec,'role',role_now,'players',coalesce((select jsonb_agg(jsonb_build_object('name',p.username,'role',m.role,'team',case when r.game_mode in ('ctf','team_hunt') then m.ctf_team else null end,'lat',case when m.user_id<>u and r.location_interval>0 and (r.game_mode='battle_royale' or (r.game_mode in ('ctf','team_hunt') and m.ctf_team is distinct from (select ctf_team from hynter_private.members where lobby=l and user_id=u)) or (r.game_mode not in ('ctf','team_hunt','battle_royale') and m.role<>role_now)) and r.location_window=0 then m.display_lat when m.user_id<>u then coalesce((select pi.lat from hynter_private.power_items pi where pi.owner=m.user_id and pi.lobby=l and pi.round_start=st and pi.kind in ('Radar-Frost','Täuschung','Fake GPS') and pi.effect_until>now() limit 1),m.lat) else m.lat end,'lon',case when m.user_id<>u and r.location_interval>0 and (r.game_mode='battle_royale' or (r.game_mode in ('ctf','team_hunt') and m.ctf_team is distinct from (select ctf_team from hynter_private.members where lobby=l and user_id=u)) or (r.game_mode not in ('ctf','team_hunt','battle_royale') and m.role<>role_now)) and r.location_window=0 then m.display_lon when m.user_id<>u then coalesce((select pi.lon from hynter_private.power_items pi where pi.owner=m.user_id and pi.lobby=l and pi.round_start=st and pi.kind in ('Radar-Frost','Täuschung','Fake GPS') and pi.effect_until>now() limit 1),m.lon) else m.lon end)) from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l and m.zone_eliminated_at is null and m.lat is not null and m.lon is not null and m.seen>now()-interval '12 seconds' and (not (m.user_id<>u and r.location_interval>0 and (r.game_mode='battle_royale' or (r.game_mode in ('ctf','team_hunt') and m.ctf_team is distinct from (select ctf_team from hynter_private.members where lobby=l and user_id=u)) or (r.game_mode not in ('ctf','team_hunt','battle_royale') and m.role<>role_now))) or (r.location_window=0 and m.display_lat is not null) or (r.location_window>0 and mod(greatest(0,floor(extract(epoch from now()-st-make_interval(secs=>r.headstart_sec))))::bigint,greatest(1,r.location_interval))<r.location_window)) and m.role in ('Jäger','Gejagter') and (m.user_id=u or exists(select 1 from hynter_private.power_items x where x.owner=u and x.lobby=l and x.round_start=st and x.kind in ('Radar-Scan','Aufdecken','Satellit') and x.effect_until>now()) or not exists(select 1 from hynter_private.power_items pi where pi.owner=m.user_id and pi.lobby=l and pi.round_start=st and pi.kind in ('Unsichtbarkeit','Geistermodus','Skip','Silent Mode') and pi.effect_until>now())) and role_now is not null and st is not null and w is null and (now()>=st+make_interval(secs=>r.headstart_sec) or m.user_id=u)),'[]'::jsonb) || coalesce((select jsonb_agg(jsonb_build_object('name','Virtueller Doppelgänger','role','Gejagter','lat',pi.lat,'lon',pi.lon,'decoy',true)) from hynter_private.power_items pi join hynter_private.members mm on mm.user_id=pi.owner and mm.lobby=pi.lobby where pi.lobby=l and pi.round_start=st and pi.kind='Doppelgänger' and pi.effect_until>now() and mm.lat is not null and m.lon is not null and m.seen>now()-interval '12 seconds' and role_now='Jäger' and w is null and st is not null),'[]'::jsonb));
end $function$;

CREATE OR REPLACE FUNCTION public.hynter_power(op text, item uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare u uuid:=auth.uid(); m hynter_private.members%rowtype; r hynter_private.lobbies%rowtype; p hynter_private.power_items%rowtype; k text;
begin
if u is null then raise exception 'Anmeldung erforderlich'; end if;
perform pg_advisory_xact_lock(481923);
select * into m from hynter_private.members where user_id=u limit 1;
select * into r from hynter_private.lobbies where id=m.lobby;
if not coalesce(r.powerups_enabled,false) or r.starts_at is null or r.winner is not null or now()<r.starts_at+make_interval(secs=>r.headstart_sec) or now()>=r.starts_at+make_interval(mins=>r.duration_min,secs=>r.headstart_sec+r.power_time_offset) or m.zone_eliminated_at is not null or m.role not in ('Jäger','Gejagter') then return jsonb_build_object('points','[]'::jsonb,'inventory','[]'::jsonb); end if;
if op='status' and m.seen>now()-interval '12 seconds' and not exists(select 1 from hynter_private.power_items where lobby=r.id and round_start=r.starts_at and owner=u and kind in ('Zeitbonus','Verlängerung')) then
k:=case when m.role='Jäger' then 'Verlängerung' else 'Zeitbonus' end;
insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,k,m.lat,m.lon); if m.role='Gejagter' then insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,'Unsichtbarkeit',m.lat,m.lon), (r.id,r.starts_at,u,'Geistermodus',m.lat,m.lon); end if; if m.role='Gejagter' then insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,'Schutzschild',m.lat,m.lon); else insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,'Schildbrecher',m.lat,m.lon); end if;
end if;
if op='status' then
if m.seen>now()-interval '12 seconds' then
foreach k in array (case when m.role='Jäger' then array['Super-Fangradius','Radar-Scan','Aufdecken','Magnet','Mystery Box','Recharge','Doppelte Ladung','EMP','Satellit','Kompass','Signalortung','Zielmarkierung','Näherungsalarm','Spurensuche','Zeit-Booster','Joker','Jackpot','Upgrade','Power-up-Tausch','Diebstahl','Doppel-XP','Coin Boost'] else array['Magnet','Mystery Box','Recharge','Doppelte Ladung','Zweite Chance','Power Lock','Reflexion','Doppelgänger','Radar-Frost','Näherungsalarm','Zeit-Booster','Joker','Jackpot','Upgrade','Power-up-Tausch','Täuschung','Silent Mode','Skip','Immunität','Fake GPS','Team-Schild','Wiederbelebung','Team-Radar','Doppel-XP','Coin Boost'] end) loop
if k not in ('Team-Schild','Wiederbelebung','Team-Radar','Immunität','Fake GPS','Täuschung','Reflexion','Skip','Silent Mode','Joker') and (r.game_mode not in ('ctf','battle_royale','team_hunt') or k not in ('Zweite Chance','Diebstahl','Super-Fangradius','Radar-Frost','Doppelgänger','EMP','Schutzschild','Schildbrecher')) and not exists(select 1 from hynter_private.power_items where lobby=r.id and round_start=r.starts_at and owner=u and kind=k) then insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,k,m.lat,m.lon); end if;
end loop; end if;
elsif op in ('collect','use') then
select * into p from hynter_private.power_items where id=item and owner=u and lobby=r.id and round_start=r.starts_at and not used;
if not found then raise exception 'Power-up nicht verfügbar'; end if;
if op='collect' then
if p.collected or m.seen is null or m.seen<=now()-interval '12 seconds' or m.lat is null or m.lon is null or 6371000*2*asin(sqrt(least(1.0,power(sin(radians(m.lat-p.lat)/2),2)+cos(radians(m.lat))*cos(radians(p.lat))*power(sin(radians(m.lon-p.lon)/2),2)))) > (case when exists(select 1 from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and kind='Magnet' and effect_until>now()) then 40 else 15 end) then raise exception 'GPS-Nähe erforderlich'; end if;
if (select count(*) from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and collected and not used)>=3 then raise exception 'Inventar voll'; end if;
update hynter_private.power_items set collected=true where id=p.id;
elsif p.collected then
if (p.kind='Verlängerung' and m.role<>'Jäger') or (p.kind='Zeitbonus' and m.role<>'Gejagter') then raise exception 'Rolle nicht kompatibel'; end if;
if exists(select 1 from hynter_private.power_items x join hynter_private.members e on e.lobby=x.lobby and e.user_id=x.owner where x.lobby=r.id and x.round_start=r.starts_at and x.kind='EMP' and x.effect_until>now() and e.role<>m.role) and not exists(select 1 from hynter_private.power_items where lobby=r.id and round_start=r.starts_at and owner=u and kind in ('Power Lock','Reflexion','Immunität') and effect_until>now()) then raise exception 'EMP aktiv – Power-ups gesperrt'; end if;
update hynter_private.power_items set used=true where id=p.id;
if p.kind='Upgrade' then
update hynter_private.power_items set effect_until=effect_until+interval '30 seconds' where owner=u and lobby=r.id and round_start=r.starts_at and effect_until>now();
if not found then raise exception 'Aktiviere zuerst ein anderes Power-up'; end if;
elsif p.kind='Power-up-Tausch' then
select kind into k from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and kind in ('Zeitbonus','Verlängerung','Schutzschild','Schildbrecher','Magnet') group by kind order by random() limit 1;
if k is null then raise exception 'Kein Tausch verfügbar'; end if;
insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon,collected) values(r.id,r.starts_at,u,k,p.lat,p.lon,true);
elsif p.kind in ('Doppel-XP','Coin Boost') then update hynter_private.power_items set effect_until=r.starts_at+interval '24 hours' where id=p.id;
elsif p.kind='Team-Radar' then insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon,collected,used,effect_until) select r.id,r.starts_at,e.user_id,'Radar-Scan',p.lat,p.lon,true,true,now()+interval '20 seconds' from hynter_private.members e where e.lobby=r.id and e.role=m.role;
elsif p.kind='Team-Schild' then
insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon,collected,used,effect_until) select r.id,r.starts_at,e.user_id,'Schutzschild',p.lat,p.lon,true,true,now()+interval '20 seconds' from hynter_private.members e where e.lobby=r.id and e.role='Gejagter';
elsif p.kind='Wiederbelebung' then
select user_id into item from hynter_private.members where lobby=r.id and role='Zuschauer' order by user_id limit 1;
if item is null then raise exception 'Kein ausgeschiedener Spieler vorhanden'; end if;
update hynter_private.members set role='Gejagter',lat=null,lon=null,seen=null where lobby=r.id and user_id=item;
elsif p.kind='Diebstahl' then
select x.id into item from hynter_private.power_items x join hynter_private.members e on e.user_id=x.owner and e.lobby=x.lobby where x.lobby=r.id and x.round_start=r.starts_at and e.role='Gejagter' and x.collected and not x.used and x.kind in ('Magnet','Mystery Box','Joker','Jackpot') and not exists(select 1 from hynter_private.power_items y where y.owner=x.owner and y.lobby=r.id and y.round_start=r.starts_at and y.kind='Power Lock' and y.effect_until>now()) order by random() limit 1;
if item is null then raise exception 'Kein verfügbares Power-up'; end if;
update hynter_private.power_items set owner=u where id=item;
elsif p.kind in ('Täuschung','Silent Mode','Skip','Immunität','Fake GPS') then update hynter_private.power_items set effect_until=now()+make_interval(secs=>case when p.kind='Skip' then 10 else 30 end),lat=coalesce(m.lat,p.lat),lon=coalesce(m.lon,p.lon) where id=p.id;
elsif p.kind in ('Upgrade','Power-up-Tausch') then
select id into item from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and collected and not used and kind in ('Zeitbonus','Verlängerung','Schutzschild','Schildbrecher','Magnet') order by id limit 1;
if item is null then raise exception 'Weiteres Power-up erforderlich'; end if;
update hynter_private.power_items set kind=case when p.kind='Upgrade' then 'Zeit-Booster' else case when m.role='Jäger' then 'Radar-Scan' else 'Schutzschild' end end where id=item;
elsif p.kind='Zeit-Booster' then update hynter_private.lobbies set power_time_offset=power_time_offset+case when m.role='Jäger' then 60 else -60 end where id=r.id;
elsif p.kind in ('Joker','Jackpot') then
for k in select kind from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and kind in ('Zeitbonus','Verlängerung','Schutzschild','Schildbrecher','Magnet') group by kind order by random() limit (case when p.kind='Jackpot' then 2 else 1 end) loop
if (select count(*) from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and collected and not used)<3 then insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon,collected) values(r.id,r.starts_at,u,k,p.lat,p.lon,true); end if;
end loop;
elsif p.kind in ('EMP','Power Lock','Reflexion','Satellit','Kompass','Signalortung','Zielmarkierung','Näherungsalarm','Spurensuche','Doppelgänger','Radar-Frost','Magnet','Super-Fangradius','Radar-Scan','Aufdecken','Zweite Chance') then update hynter_private.power_items set effect_until=now()+interval '30 seconds',lat=coalesce(m.lat,p.lat),lon=coalesce(m.lon,p.lon) where id=p.id;
elsif p.kind in ('Mystery Box','Recharge','Doppelte Ladung') then
if p.kind='Mystery Box' then select kind into k from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and kind in ('Zeitbonus','Verlängerung','Schutzschild','Schildbrecher','Magnet') order by random() limit 1;
elsif p.kind='Recharge' then select kind into k from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and used and kind in ('Zeitbonus','Verlängerung','Schutzschild','Schildbrecher','Magnet','Unsichtbarkeit','Geistermodus') order by id limit 1;
else select kind into k from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and collected and not used and kind in ('Zeitbonus','Verlängerung','Schutzschild','Schildbrecher','Magnet','Unsichtbarkeit','Geistermodus') order by id limit 1; end if;
if k is null then raise exception 'Kein passendes Power-up vorhanden'; end if;
insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon,collected) values(r.id,r.starts_at,u,k,p.lat,p.lon,true);
elsif p.kind in ('Schutzschild','Schildbrecher') then if (p.kind='Schutzschild' and m.role<>'Gejagter') or (p.kind='Schildbrecher' and m.role<>'Jäger') then raise exception 'Rolle nicht kompatibel'; end if; update hynter_private.power_items set effect_until=now()+interval '30 seconds' where id=p.id; elsif p.kind in ('Unsichtbarkeit','Geistermodus') then if m.role<>'Gejagter' then raise exception 'Rolle nicht kompatibel'; end if; update hynter_private.power_items set effect_until=now()+make_interval(secs=>case when p.kind='Unsichtbarkeit' then 30 else 60 end) where id=p.id; else update hynter_private.lobbies set power_time_offset=power_time_offset+case when p.kind='Verlängerung' then 30 else -30 end where id=r.id; end if;
else raise exception 'Zuerst einsammeln'; end if;
elsif op<>'status' then raise exception 'Ungültige Aktion'; end if;
return jsonb_build_object('effects',coalesce((select jsonb_agg(jsonb_build_object('kind',kind,'until',effect_until)) from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and effect_until>now()),'[]'::jsonb),'points',coalesce((select jsonb_agg(jsonb_build_object('id',id,'kind',kind,'lat',lat,'lon',lon)) from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and not collected),'[]'::jsonb),'inventory',coalesce((select jsonb_agg(jsonb_build_object('id',id,'kind',kind)) from hynter_private.power_items where owner=u and lobby=r.id and round_start=r.starts_at and collected and not used),'[]'::jsonb));
end $function$;
create or replace function public.hynter_game_capabilities() returns jsonb language sql stable security invoker set search_path='' as $$ select jsonb_build_object('team_hunt',true) $$;
revoke all on function public.hynter_game_capabilities() from public;
grant execute on function public.hynter_game_capabilities() to anon,authenticated;
