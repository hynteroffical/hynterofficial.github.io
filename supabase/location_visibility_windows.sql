alter table hynter_private.lobbies add column if not exists location_window integer not null default 0 check(location_window between 0 and 3600);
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
elsif r.game_mode='ctf' then
if r.ctf_red_score>=3 then w:='Team Rot'; elsif r.ctf_blue_score>=3 then w:='Team Blau'; elsif now()>=finish then w:=case when r.ctf_red_score>r.ctf_blue_score then 'Team Rot' when r.ctf_blue_score>r.ctf_red_score then 'Team Blau' else 'Unentschieden' end; end if;
elsif not exists(select 1 from hynter_private.members where lobby=l and role='Gejagter') then w:='Jäger';
elsif not exists(select 1 from hynter_private.members where lobby=l and role='Jäger') or now()>=finish then w:='Gejagte'; end if;
if w is not null then
insert into hynter_private.round_rewards(lobby,round_start,owner,xp,coins) select l,st,e.user_id,10*(case when exists(select 1 from hynter_private.power_items pi where pi.owner=e.user_id and pi.lobby=l and pi.round_start=st and pi.kind='Doppel-XP' and pi.used) then 2 else 1 end),5*(case when exists(select 1 from hynter_private.power_items pi where pi.owner=e.user_id and pi.lobby=l and pi.round_start=st and pi.kind='Coin Boost' and pi.used) then 2 else 1 end) from hynter_private.members e where e.lobby=l on conflict do nothing;
update hynter_private.lobbies set winner=w where id=l; update hynter_private.members set lat=null,lon=null,seen=null,display_lat=null,display_lon=null,display_bucket=null where lobby=l; end if;
end if;
if op in ('mode_classic','mode_infection','mode_manhunt','mode_battle_royale','mode_ctf') then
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
update hynter_private.members set zone_outside_since=null,zone_eliminated_at=null where lobby=l;
select user_id into hunter from hynter_private.members where lobby=l order by random() limit 1;
update hynter_private.members set display_lat=null,display_lon=null,display_bucket=null,ready=false,role=case when r.game_mode='battle_royale' then 'Gejagter' when (user_id=hunter) <> (r.game_mode='manhunt') then 'Jäger' else 'Gejagter' end,lat=null,lon=null,seen=null where lobby=l;
if r.game_mode='ctf' then
if coalesce(jsonb_array_length(r.field_points),0)<3 then raise exception 'Spielfeld zuerst festlegen'; end if;
r.ctf_red:=r.field_points->0; r.ctf_blue:=r.field_points->(jsonb_array_length(r.field_points)/2);
if hynter_private.distance_m((r.ctf_red->>0)::float8,(r.ctf_red->>1)::float8,(r.ctf_blue->>0)::float8,(r.ctf_blue->>1)::float8)<60 then raise exception 'Basen mindestens 60 m auseinander'; end if;
update hynter_private.lobbies set ctf_red=r.ctf_red,ctf_blue=r.ctf_blue,ctf_red_score=0,ctf_blue_score=0 where id=l;
r.ctf_red_score:=0;r.ctf_blue_score:=0;
with ranked as (select user_id,row_number() over(order by random()) n from hynter_private.members where lobby=l) update hynter_private.members m set ctf_team=case when ranked.n%2=0 then 'Rot' else 'Blau' end,ctf_carry=false,role='Gejagter' from ranked where m.lobby=l and m.user_id=ranked.user_id;
end if;
st:=now(); w:=null; r.power_time_offset:=0; finish:=st+make_interval(secs=>r.headstart_sec+r.power_time_offset,mins=>r.duration_min);
update hynter_private.lobbies set starts_at=st,winner=null,power_time_offset=0 where id=l;
elsif op='stop' then
if h<>u then raise exception 'Nur Host'; end if;
update hynter_private.lobbies set starts_at=null,winner=null where id=l; update hynter_private.members set role=null,lat=null,lon=null,seen=null where lobby=l; st:=null; w:=null;
elsif op='hide' then update hynter_private.members set lat=null,lon=null,seen=null where lobby=l and user_id=u;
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
return jsonb_build_object('mode',r.game_mode,'ctf',case when r.game_mode='ctf' then jsonb_build_object('red',r.ctf_red,'blue',r.ctf_blue,'red_score',r.ctf_red_score,'blue_score',r.ctf_blue_score,'team',(select ctf_team from hynter_private.members where lobby=l and user_id=u),'carrying',(select ctf_carry from hynter_private.members where lobby=l and user_id=u)) else null end,'zone',case when r.game_mode='battle_royale' and st is not null then jsonb_build_object('lat',r.zone_center_lat,'lon',r.zone_center_lon,'radius',hynter_private.zone_radius(r.zone_initial_radius,extract(epoch from now()-st),r.duration_min*60)) else null end,'eliminated',(select zone_eliminated_at is not null from hynter_private.members where lobby=l and user_id=u),'outside_since',(select zone_outside_since from hynter_private.members where lobby=l and user_id=u),'active',st is not null and w is null,'host',h=u,'starts',st,'hunt_starts',st+make_interval(secs=>r.headstart_sec),'ends',finish,'server_now',now(),'winner',w,'xp',coalesce((select sum(xp) from hynter_private.round_rewards where owner=u),0),'coins',coalesce((select sum(coins) from hynter_private.round_rewards where owner=u),0),'location_window',r.location_window,'location_interval',r.location_interval,'duration',r.duration_min,'headstart',r.headstart_sec,'role',role_now,'players',coalesce((select jsonb_agg(jsonb_build_object('name',p.username,'role',m.role,'team',case when r.game_mode='ctf' then m.ctf_team else null end,'lat',case when m.user_id<>u and r.location_interval>0 and (r.game_mode='battle_royale' or (r.game_mode='ctf' and m.ctf_team is distinct from (select ctf_team from hynter_private.members where lobby=l and user_id=u)) or (r.game_mode not in ('ctf','battle_royale') and m.role<>role_now)) and r.location_window=0 then m.display_lat when m.user_id<>u then coalesce((select pi.lat from hynter_private.power_items pi where pi.owner=m.user_id and pi.lobby=l and pi.round_start=st and pi.kind in ('Radar-Frost','Täuschung','Fake GPS') and pi.effect_until>now() limit 1),m.lat) else m.lat end,'lon',case when m.user_id<>u and r.location_interval>0 and (r.game_mode='battle_royale' or (r.game_mode='ctf' and m.ctf_team is distinct from (select ctf_team from hynter_private.members where lobby=l and user_id=u)) or (r.game_mode not in ('ctf','battle_royale') and m.role<>role_now)) and r.location_window=0 then m.display_lon when m.user_id<>u then coalesce((select pi.lon from hynter_private.power_items pi where pi.owner=m.user_id and pi.lobby=l and pi.round_start=st and pi.kind='Radar-Frost' and pi.effect_until>now() limit 1),m.lon) else m.lon end)) from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l and m.zone_eliminated_at is null and m.seen>now()-interval '12 seconds' and (not (m.user_id<>u and r.location_interval>0 and (r.game_mode='battle_royale' or (r.game_mode='ctf' and m.ctf_team is distinct from (select ctf_team from hynter_private.members where lobby=l and user_id=u)) or (r.game_mode not in ('ctf','battle_royale') and m.role<>role_now))) or (r.location_window=0 and m.display_lat is not null) or (r.location_window>0 and mod(greatest(0,floor(extract(epoch from now()-st-make_interval(secs=>r.headstart_sec))))::bigint,greatest(1,r.location_interval))<r.location_window)) and m.role in ('Jäger','Gejagter') and (m.user_id=u or exists(select 1 from hynter_private.power_items x where x.owner=u and x.lobby=l and x.round_start=st and x.kind in ('Radar-Scan','Aufdecken','Satellit') and x.effect_until>now()) or not exists(select 1 from hynter_private.power_items pi where pi.owner=m.user_id and pi.lobby=l and pi.round_start=st and pi.kind in ('Unsichtbarkeit','Geistermodus','Skip','Silent Mode') and pi.effect_until>now())) and role_now is not null and st is not null and w is null and (now()>=st+make_interval(secs=>r.headstart_sec) or m.user_id=u)),'[]'::jsonb) || coalesce((select jsonb_agg(jsonb_build_object('name','Virtueller Doppelgänger','role','Gejagter','lat',pi.lat,'lon',pi.lon,'decoy',true)) from hynter_private.power_items pi join hynter_private.members mm on mm.user_id=pi.owner and mm.lobby=pi.lobby where pi.lobby=l and pi.round_start=st and pi.kind='Doppelgänger' and pi.effect_until>now() and mm.seen>now()-interval '12 seconds' and role_now='Jäger' and w is null and st is not null),'[]'::jsonb));
end $function$
;
create or replace function public.hynter_location_visibility(seconds integer, window_seconds integer) returns void language plpgsql security definer set search_path='' as $$ begin
if auth.uid() is null or seconds is null or window_seconds is null or seconds not between 0 and 3600 or window_seconds not between 0 and seconds or (window_seconds>0 and window_seconds=seconds) then raise exception 'Ungültige Sichtbarkeit'; end if;
perform pg_advisory_xact_lock(481923);
update hynter_private.lobbies set location_interval=seconds,location_window=window_seconds where host=auth.uid() and (starts_at is null or winner is not null);
if not found then raise exception 'Nur Host vor Spielstart'; end if;
end $$;
revoke all on function public.hynter_location_visibility(integer,integer) from public,anon;
grant execute on function public.hynter_location_visibility(integer,integer) to authenticated;
create or replace function public.hynter_location_interval(seconds integer) returns void language plpgsql security definer set search_path='' as $$ begin perform public.hynter_location_visibility(seconds,0); end $$;