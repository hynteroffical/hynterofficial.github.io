alter table hynter_private.members add column if not exists zone_outside_since timestamptz, add column if not exists zone_eliminated_at timestamptz;
alter table hynter_private.lobbies add column if not exists zone_center_lat double precision, add column if not exists zone_center_lon double precision, add column if not exists zone_initial_radius double precision;
create or replace function hynter_private.br_tick(l uuid, observed timestamptz) returns text language plpgsql set search_path='' as $$
declare r hynter_private.lobbies%rowtype; radius double precision; survivors integer; victor text;
begin
select * into r from hynter_private.lobbies where id=l for update;
if r.game_mode <> 'battle_royale' or r.starts_at is null or r.winner is not null or r.zone_initial_radius is null then return r.winner; end if;
radius:=hynter_private.zone_radius(r.zone_initial_radius,extract(epoch from observed-r.starts_at),r.duration_min*60);
update hynter_private.members set zone_outside_since=case when hynter_private.zone_outside(lat,lon,r.zone_center_lat,r.zone_center_lon,radius) then coalesce(zone_outside_since,observed) else null end where lobby=l and zone_eliminated_at is null and seen>observed-interval '12 seconds';
update hynter_private.members set zone_eliminated_at=observed where lobby=l and zone_eliminated_at is null and seen>observed-interval '12 seconds' and hynter_private.zone_eliminated(zone_outside_since,observed);
select count(*) into survivors from hynter_private.members where lobby=l and zone_eliminated_at is null;
if survivors=1 then select p.username into victor from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l and m.zone_eliminated_at is null; victor:=coalesce(victor,'Letzter Spieler');
elsif survivors=0 or observed>=r.starts_at+make_interval(mins=>r.duration_min) then victor:='Unentschieden'; end if;
if victor is not null then update hynter_private.lobbies set winner=victor where id=l; end if;
return victor;
end $$;
revoke all on function hynter_private.br_tick(uuid,timestamptz) from public,anon,authenticated;