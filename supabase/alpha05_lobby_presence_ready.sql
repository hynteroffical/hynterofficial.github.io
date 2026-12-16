alter table hynter_private.members add column if not exists ready boolean not null default false, add column if not exists heartbeat timestamptz not null default now();
create or replace function public.hynter_lobby(action text, invite text default '') returns jsonb language plpgsql security definer set search_path='' as $$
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
select jsonb_build_object('code',c,'host',h=u,'active',active,'ready',bool_or(m.user_id=u and m.ready),'all_ready',bool_and(m.ready and m.heartbeat>now()-interval '90 seconds'),'players',coalesce(jsonb_agg(jsonb_build_object('name',p.username,'host',m.user_id=h,'ready',m.ready,'online',m.heartbeat>now()-interval '90 seconds')),'[]'::jsonb)) into result from hynter_private.members m join public.hynter_profiles p on p.user_id=m.user_id where m.lobby=l;
return result;
end $$;
revoke execute on function public.hynter_lobby(text,text) from public,anon;
grant execute on function public.hynter_lobby(text,text) to authenticated;