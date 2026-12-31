-- The Hideout server. Safe to run more than once.
-- Browsers can only listen. Every person, message, move and vote goes through these
-- functions, which take the name and picture from the signed-in X account.

create table if not exists public.club_members (
  uid uuid primary key, name text not null, avatar text not null,
  x real not null default 0.5, y real not null default 0.6, pose text not null default '',
  emote text not null default '', emote_at timestamptz,
  moved_at timestamptz not null default 'epoch', said_at timestamptz not null default 'epoch',
  seen_at timestamptz not null default now()
);
create table if not exists public.club_messages (
  id bigint generated always as identity primary key,
  uid uuid not null, name text not null, body text not null, at timestamptz not null default now()
);
create table if not exists public.club_jukebox (
  one boolean primary key default true check (one),
  track int not null default 0, started timestamptz not null default now()
);
create table if not exists public.club_votes (uid uuid primary key, track int not null);
insert into public.club_jukebox default values on conflict do nothing;

alter table public.club_members enable row level security;
alter table public.club_messages enable row level security;
alter table public.club_jukebox enable row level security;
alter table public.club_votes enable row level security;
revoke all on public.club_members, public.club_messages, public.club_jukebox, public.club_votes from anon, authenticated;

-- the X identity comes from auth.identities, which users cannot edit
create or replace function public.club_who(out name text, out avatar text)
language plpgsql security definer set search_path = '' as $$
begin
  select left(coalesce(i.identity_data->>'user_name', i.identity_data->>'preferred_username'), 30),
         coalesce(i.identity_data->>'avatar_url', i.identity_data->>'picture', '')
    into name, avatar
    from auth.identities i where i.user_id = auth.uid() and i.provider in ('x', 'twitter') limit 1;
  if name is null then raise exception 'Sign in with X first'; end if;
end $$;

create or replace function public.club_can_listen() returns boolean
language sql security definer set search_path = '' as $$
  select exists (select 1 from auth.identities i where i.user_id = auth.uid() and i.provider in ('x', 'twitter'))
$$;

create or replace function public.club_person(m public.club_members) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('uid', m.uid, 'name', m.name, 'avatar', m.avatar, 'x', m.x, 'y', m.y, 'pose', m.pose,
    'emote', case when m.emote_at > now() - interval '4 seconds' then m.emote else '' end)
$$;

-- moves the playlist on when a track ends; the votes pick what comes next
create or replace function public.club_music() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  j public.club_jukebox;
  secs double precision[] := array[256 * 15.0 / 112, 256 * 15.0 / 104, 256 * 15.0 / 124, 256 * 15.0 / 140];
  winner int;
begin
  perform public.club_who();
  select * into j from public.club_jukebox for update;
  if now() - j.started > interval '10 minutes' then
    j.started := now(); delete from public.club_votes;
  end if;
  while now() >= j.started + make_interval(secs => secs[j.track + 1]) loop
    select v.track into winner from public.club_votes v group by v.track order by count(*) desc, v.track limit 1;
    j.started := j.started + make_interval(secs => secs[j.track + 1]);
    j.track := coalesce(winner, (j.track + 1) % 4);
    delete from public.club_votes;
  end loop;
  update public.club_jukebox set track = j.track, started = j.started;
  return jsonb_build_object('track', j.track,
    'started', extract(epoch from j.started) * 1000,
    'now', extract(epoch from clock_timestamp()) * 1000,
    'votes', (select jsonb_build_array(count(*) filter (where track = 0), count(*) filter (where track = 1),
      count(*) filter (where track = 2), count(*) filter (where track = 3)) from public.club_votes));
end $$;

create or replace function public.club_enter() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare who record; m public.club_members;
begin
  select * into who from public.club_who();
  insert into public.club_members (uid, name, avatar) values (auth.uid(), who.name, who.avatar)
    on conflict (uid) do update set name = excluded.name, avatar = excluded.avatar, seen_at = now(), pose = ''
    returning * into m;
  delete from public.club_messages where at < now() - interval '24 hours';
  perform realtime.send(public.club_person(m), 'person', 'hideout', true);
  return jsonb_build_object('me', public.club_person(m), 'music', public.club_music(),
    'people', (select coalesce(jsonb_agg(public.club_person(p)), '[]') from public.club_members p
               where p.seen_at > now() - interval '20 seconds' and p.uid <> m.uid),
    'messages', (select coalesce(jsonb_agg(jsonb_build_object('uid', h.uid, 'name', h.name, 'text', h.body) order by h.id), '[]')
                 from (select * from public.club_messages order by id desc limit 30) h));
end $$;

-- position and sitting; also the heartbeat that keeps you in the room
create or replace function public.club_move(px real, py real, ppose text) returns void
language plpgsql security definer set search_path = '' as $$
declare m public.club_members;
begin
  update public.club_members set
      x = least(greatest(px, 0.05), 0.95), y = least(greatest(py, 0.05), 0.95),
      pose = case when ppose = 'sit' then 'sit' else '' end, moved_at = now(), seen_at = now()
    where uid = auth.uid() and moved_at < now() - interval '100 milliseconds'
    returning * into m;
  if found then perform realtime.send(public.club_person(m), 'person', 'hideout', true); end if;
end $$;

create or replace function public.club_emote(kind text) returns void
language plpgsql security definer set search_path = '' as $$
declare m public.club_members;
begin
  if kind not in ('wave', 'dance', 'love', 'laugh') then return; end if;
  update public.club_members set emote = kind, emote_at = now(), seen_at = now()
    where uid = auth.uid() and (emote_at is null or emote_at < now() - interval '1 second')
    returning * into m;
  if found then perform realtime.send(public.club_person(m), 'person', 'hideout', true); end if;
end $$;

create or replace function public.club_say(body text) returns void
language plpgsql security definer set search_path = '' as $$
declare m public.club_members; words text := left(btrim(body), 120);
begin
  if words = '' or words is null then return; end if;
  update public.club_members set said_at = now(), seen_at = now()
    where uid = auth.uid() and said_at < now() - interval '1 second' returning * into m;
  if not found then return; end if;
  insert into public.club_messages (uid, name, body) values (m.uid, m.name, words);
  delete from public.club_messages where id <= (select max(id) - 50 from public.club_messages);
  perform realtime.send(jsonb_build_object('uid', m.uid, 'name', m.name, 'text', words), 'say', 'hideout', true);
end $$;

create or replace function public.club_vote(choice int) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.club_who();
  if choice between 0 and 3 then
    perform public.club_music();
    insert into public.club_votes values (auth.uid(), choice)
      on conflict (uid) do update set track = excluded.track;
  end if;
  return public.club_music();
end $$;

create or replace function public.club_leave() returns void
language plpgsql security definer set search_path = '' as $$
begin
  delete from public.club_members where uid = auth.uid();
  if found then perform realtime.send(jsonb_build_object('uid', auth.uid()), 'gone', 'hideout', true); end if;
end $$;

revoke execute on function public.club_who(), public.club_can_listen(), public.club_person(public.club_members),
  public.club_music(), public.club_enter(), public.club_move(real, real, text), public.club_emote(text),
  public.club_say(text), public.club_vote(int), public.club_leave() from public, anon, authenticated;
grant execute on function public.club_can_listen(), public.club_music(), public.club_enter(),
  public.club_move(real, real, text), public.club_emote(text), public.club_say(text),
  public.club_vote(int), public.club_leave() to authenticated;

-- listen only: there is deliberately no policy that lets a browser send
drop policy if exists "hideout listen" on realtime.messages;
create policy "hideout listen" on realtime.messages for select to authenticated
  using (realtime.topic() = 'hideout' and public.club_can_listen());
