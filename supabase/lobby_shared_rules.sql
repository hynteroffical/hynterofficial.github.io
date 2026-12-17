alter table hynter_private.lobbies add column if not exists round_name text not null default '', add column if not exists powerups_enabled boolean not null default false;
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
if not coalesce(r.powerups_enabled,false) or r.starts_at is null or r.winner is not null or now()<r.starts_at+make_interval(secs=>r.headstart_sec) or now()>=r.starts_at+make_interval(mins=>r.duration_min,secs=>r.headstart_sec+r.power_time_offset) or m.role not in ('Jäger','Gejagter') then return jsonb_build_object('points','[]'::jsonb,'inventory','[]'::jsonb); end if;
if op='status' and m.seen>now()-interval '12 seconds' and not exists(select 1 from hynter_private.power_items where lobby=r.id and round_start=r.starts_at and owner=u and kind in ('Zeitbonus','Verlängerung')) then
k:=case when m.role='Jäger' then 'Verlängerung' else 'Zeitbonus' end;
insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,k,m.lat,m.lon); if m.role='Gejagter' then insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,'Unsichtbarkeit',m.lat,m.lon), (r.id,r.starts_at,u,'Geistermodus',m.lat,m.lon); end if; if m.role='Gejagter' then insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,'Schutzschild',m.lat,m.lon); else insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,'Schildbrecher',m.lat,m.lon); end if;
end if;
if op='status' then
if m.seen>now()-interval '12 seconds' then
foreach k in array (case when m.role='Jäger' then array['Super-Fangradius','Radar-Scan','Aufdecken','Magnet','Mystery Box','Recharge','Doppelte Ladung','EMP','Satellit','Kompass','Signalortung','Zielmarkierung','Näherungsalarm','Spurensuche','Zeit-Booster','Joker','Jackpot','Upgrade','Power-up-Tausch','Diebstahl','Doppel-XP','Coin Boost'] else array['Magnet','Mystery Box','Recharge','Doppelte Ladung','Zweite Chance','Power Lock','Reflexion','Doppelgänger','Radar-Frost','Näherungsalarm','Zeit-Booster','Joker','Jackpot','Upgrade','Power-up-Tausch','Täuschung','Silent Mode','Skip','Immunität','Fake GPS','Team-Schild','Wiederbelebung','Team-Radar','Doppel-XP','Coin Boost'] end) loop
if not exists(select 1 from hynter_private.power_items where lobby=r.id and round_start=r.starts_at and owner=u and kind=k) then insert into hynter_private.power_items(lobby,round_start,owner,kind,lat,lon) values(r.id,r.starts_at,u,k,m.lat,m.lon); end if;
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
end $function$
;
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
update hynter_private.members set ready=not ready where lobby=l and user_id=u and exists(select 1 from hynter_private.lobbies where id=l and starts_at is null);
elsif action<>'status' then raise exception 'Ungültige Aktion'; end if;
if l is null then return null; end if;
update hynter_private.members set heartbeat=now() where lobby=l and user_id=u;
update hynter_private.lobbies set host=u where id=l and not exists(select 1 from hynter_private.members m where m.lobby=l and m.user_id=host and m.heartbeat>now()-interval '90 seconds');
select code,host,starts_at is not null into c,h,active from hynter_private.lobbies where id=l;
select jsonb_build_object('code',c,'round_name',(select round_name from hynter_private.lobbies where id=l),'powerups_enabled',(select powerups_enabled from hynter_private.lobbies where id=l),'host',h=u,'active',active,'ready',bool_or(m.user_id=u and m.ready),'all_ready',bool_and(m.ready and m.heartbeat>now()-interval '90 seconds'),'players',coalesce(jsonb_agg(jsonb_build_object('name',p.username,'host',m.user_id=h,'ready',m.ready,'online',m.heartbeat>now()-interval '90 seconds')),'[]'::jsonb)) into result from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l;
return result;
end $function$
;
create or replace function public.hynter_lobby_rules(round_title text, enable_powerups boolean) returns void language plpgsql security definer set search_path='' as $$
begin
if auth.uid() is null or round_title is null or char_length(trim(round_title))>40 or enable_powerups is null then raise exception 'Ungültige Spielregeln'; end if;
perform pg_advisory_xact_lock(481923);
update hynter_private.lobbies set round_name=trim(round_title),powerups_enabled=enable_powerups where host=auth.uid() and (starts_at is null or winner is not null);
if not found then raise exception 'Nur Host vor Spielstart'; end if;
end $$;
revoke all on function public.hynter_lobby_rules(text,boolean) from public,anon;
grant execute on function public.hynter_lobby_rules(text,boolean) to authenticated;