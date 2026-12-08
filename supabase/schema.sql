-- Makruk: accounts and daily play streak.
-- Run this whole file once in Supabase → SQL Editor → New query → Run.

-- One row per account.
create table if not exists public.profiles (
  id           uuid primary key references auth.users (id) on delete cascade,
  display_name text check (char_length(display_name) <= 20),
  avatar_url   text,
  streak       int  not null default 0,   -- consecutive days with a visit, ending today or yesterday
  best_streak  int  not null default 0,
  last_active  date,                      -- last visit day (Asia/Bangkok)
  created_at   timestamptz not null default now()
);

alter table public.profiles enable row level security;

drop policy if exists "profiles: read own" on public.profiles;
create policy "profiles: read own" on public.profiles
  for select to authenticated using ((select auth.uid()) = id);

drop policy if exists "profiles: update own" on public.profiles;
create policy "profiles: update own" on public.profiles
  for update to authenticated using ((select auth.uid()) = id) with check ((select auth.uid()) = id);

-- Players may only change their display name; streak columns are written by touch_streak() alone.
revoke insert, update, delete on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
grant update (display_name) on public.profiles to authenticated;

-- Create the profile automatically on sign-up (Google or email).
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name, avatar_url)
  values (
    new.id,
    left(coalesce(new.raw_user_meta_data ->> 'full_name',
                  new.raw_user_meta_data ->> 'name',
                  split_part(new.email, '@', 1)), 20),
    new.raw_user_meta_data ->> 'avatar_url'
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Record today's visit and return the updated profile.
-- Same day again: no change. Yesterday: streak + 1. Older gap or first visit: streak = 1.
create or replace function public.touch_streak()
returns public.profiles
language plpgsql
security definer set search_path = ''
as $$
declare
  uid   uuid := auth.uid();
  today date := (now() at time zone 'Asia/Bangkok')::date;
  p     public.profiles;
begin
  if uid is null then
    raise exception 'not signed in';
  end if;

  insert into public.profiles (id) values (uid) on conflict (id) do nothing;
  select * into p from public.profiles where id = uid for update;

  if p.last_active = today then
    return p;
  elsif p.last_active = today - 1 then
    p.streak := p.streak + 1;
  else
    p.streak := 1;
  end if;

  update public.profiles
     set streak = p.streak,
         best_streak = greatest(p.best_streak, p.streak),
         last_active = today
   where id = uid
  returning * into p;
  return p;
end;
$$;

revoke execute on function public.touch_streak() from public, anon;
grant execute on function public.touch_streak() to authenticated;


-- =====================================================================
-- Game history, synced to the account
-- =====================================================================
create table if not exists public.games (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null default auth.uid() references auth.users (id) on delete cascade,
  client_id     bigint,                     -- id the browser gave a bot/local game (dedupes uploads)
  played_at     timestamptz not null default now(),
  mode          text not null check (mode in ('bot', 'pvp', 'online')),
  level         int,
  human         text check (human in ('w', 'b')),
  tc            text not null default '0+0',
  winner        text check (winner in ('w', 'b')),
  reason        text check (char_length(reason) <= 80),
  line          jsonb not null default '[]',
  clock         jsonb,
  opponent_name text,
  online_id     uuid,
  unique (user_id, client_id)
);
create index if not exists games_user_played on public.games (user_id, played_at desc);

-- rating (Elo) for online games; changed only by the server when an online game ends
alter table public.profiles add column if not exists rating      int not null default 1200;
alter table public.profiles add column if not exists rated_games int not null default 0;
alter table public.games    add column if not exists rating_after int;
alter table public.games    add column if not exists rating_delta int;

alter table public.games enable row level security;

drop policy if exists "games: read own" on public.games;
create policy "games: read own" on public.games
  for select to authenticated using ((select auth.uid()) = user_id);

-- players can upload their own bot / same-device games; online results are written by the server
drop policy if exists "games: insert own local" on public.games;
create policy "games: insert own local" on public.games
  for insert to authenticated
  with check ((select auth.uid()) = user_id and mode in ('bot', 'pvp') and online_id is null);

drop policy if exists "games: delete own" on public.games;
create policy "games: delete own" on public.games
  for delete to authenticated using ((select auth.uid()) = user_id);

revoke all on public.games from anon;
grant select, insert, delete on public.games to authenticated;


-- =====================================================================
-- Online games between two accounts
-- Every change goes through the functions below; players can only read their own games.
-- =====================================================================
create table if not exists public.online_games (
  id              uuid primary key default gen_random_uuid(),
  code            text not null unique,
  is_private      boolean not null default false,
  created_by      uuid not null references auth.users (id) on delete cascade,
  white           uuid references auth.users (id) on delete set null,
  black           uuid references auth.users (id) on delete set null,
  white_name      text,
  black_name      text,
  base_sec        int not null check (base_sec between 60 and 3600),
  inc_sec         int not null default 0 check (inc_sec between 0 and 60),
  status          text not null default 'waiting' check (status in ('waiting', 'active', 'finished', 'aborted')),
  moves           jsonb not null default '[]',   -- [[from, to], ...]
  clock_w         numeric not null,              -- seconds left at the start of the current turn
  clock_b         numeric not null,
  turn_started_at timestamptz,
  draw_offer      text check (draw_offer in ('w', 'b')),
  winner          text check (winner in ('w', 'b')),
  reason          text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
create index if not exists online_games_waiting on public.online_games (status, is_private, base_sec, inc_sec, created_at);

alter table public.online_games add column if not exists white_rating  int;   -- ratings when the game started
alter table public.online_games add column if not exists black_rating  int;
alter table public.online_games add column if not exists white_delta   int;   -- rating change, set when it ends
alter table public.online_games add column if not exists black_delta   int;
alter table public.online_games add column if not exists rematch_offer text check (rematch_offer in ('w', 'b'));
alter table public.online_games add column if not exists rematch_id    uuid;  -- the follow-up game once both agree

alter table public.online_games enable row level security;

drop policy if exists "online: players read" on public.online_games;
create policy "online: players read" on public.online_games
  for select to authenticated
  using ((select auth.uid()) in (white, black) or (select auth.uid()) = created_by);

revoke all on public.online_games from anon, authenticated;
grant select on public.online_games to authenticated;

-- live updates for the two players
do $$
begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'online_games') then
    alter publication supabase_realtime add table public.online_games;
  end if;
end $$;

-- helpers ------------------------------------------------------------
create or replace function public._my_name()
returns text language sql stable security definer set search_path = '' as $$
  select coalesce((select display_name from public.profiles where id = auth.uid()), 'ผู้เล่น')
$$;

create or replace function public._rating_of(uid uuid)
returns int language sql stable security definer set search_path = '' as $$
  select coalesce((select rating from public.profiles where id = uid), 1200)
$$;

create or replace function public._new_code()
returns text language plpgsql volatile security definer set search_path = '' as $$
declare c text;
begin
  loop
    c := upper(substr(translate(md5(random()::text || clock_timestamp()::text), '01', ''), 1, 6));
    exit when char_length(c) = 6 and not exists (select 1 from public.online_games where code = c);
  end loop;
  return c;
end $$;

create or replace function public._color_of(g public.online_games, uid uuid)
returns text language sql immutable as $$
  select case when uid = g.white then 'w' when uid = g.black then 'b' end
$$;

create or replace function public._finish(gid uuid, p_winner text, p_reason text)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare g public.online_games;
begin
  update public.online_games
     set status = 'finished', winner = p_winner, reason = left(p_reason, 80),
         draw_offer = null, updated_at = now()
   where id = gid
  returning * into g;
  return g;
end $$;

-- start / join -------------------------------------------------------
create or replace function public.create_online_game(p_base int, p_inc int, p_private boolean)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare
  uid  uuid := auth.uid();
  g    public.online_games;
  c    text;
  me_w boolean := random() < 0.5;
begin
  if uid is null then raise exception 'not signed in'; end if;
  -- one waiting room per player
  update public.online_games set status = 'aborted', updated_at = now()
   where created_by = uid and status = 'waiting';
  c := public._new_code();
  insert into public.online_games (code, is_private, created_by, white, black, white_name, black_name,
                                   white_rating, black_rating, base_sec, inc_sec, clock_w, clock_b)
  values (c, p_private, uid,
          case when me_w then uid end, case when me_w then null else uid end,
          case when me_w then public._my_name() end, case when me_w then null else public._my_name() end,
          case when me_w then public._rating_of(uid) end, case when me_w then null else public._rating_of(uid) end,
          p_base, p_inc, p_base, p_base)
  returning * into g;
  return g;
end $$;

create or replace function public._join(gid uuid)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare g public.online_games; uid uuid := auth.uid();
begin
  update public.online_games
     set white      = coalesce(white, uid),
         black      = case when white is null then black else coalesce(black, uid) end,
         white_name = coalesce(white_name, public._my_name()),
         black_name = case when white is null then black_name else coalesce(black_name, public._my_name()) end,
         white_rating = coalesce(white_rating, public._rating_of(uid)),
         black_rating = case when white is null then black_rating else coalesce(black_rating, public._rating_of(uid)) end,
         status = 'active', turn_started_at = now(), updated_at = now()
   where id = gid
  returning * into g;
  return g;
end $$;

create or replace function public.quick_match(p_base int, p_inc int)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); g public.online_games; r int := public._rating_of(auth.uid());
begin
  if uid is null then raise exception 'not signed in'; end if;
  -- closest rating first, then whoever has waited longest
  select * into g from public.online_games
   where status = 'waiting' and not is_private and base_sec = p_base and inc_sec = p_inc
     and created_by <> uid and created_at > now() - interval '30 minutes'
   order by abs(coalesce(white_rating, black_rating, 1200) - r) / 100, created_at
   limit 1
   for update skip locked;
  if found then
    update public.online_games set status = 'aborted', updated_at = now()
     where created_by = uid and status = 'waiting';
    return public._join(g.id);
  end if;
  return public.create_online_game(p_base, p_inc, false);
end $$;

create or replace function public.join_online_game(p_code text)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); g public.online_games;
begin
  if uid is null then raise exception 'not signed in'; end if;
  select * into g from public.online_games where code = upper(trim(p_code)) for update;
  if not found then raise exception 'ไม่พบห้องนี้'; end if;
  if uid in (g.white, g.black) then return g; end if;            -- coming back to own game
  if g.status <> 'waiting' then raise exception 'ห้องนี้เริ่มเล่นไปแล้ว'; end if;
  return public._join(g.id);
end $$;

create or replace function public.cancel_online_game(p_id uuid)
returns void language sql security definer set search_path = '' as $$
  update public.online_games set status = 'aborted', updated_at = now()
   where id = p_id and created_by = auth.uid() and status = 'waiting'
$$;

-- playing ------------------------------------------------------------
-- Legality of the move itself is checked by both browsers; the server enforces turn order,
-- move numbering and the clock.
create or replace function public.make_online_move(p_id uuid, p_from int, p_to int, p_ply int)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare
  uid  uuid := auth.uid();
  g    public.online_games;
  ply  int;
  side text;
  left_sec numeric;
begin
  select * into g from public.online_games where id = p_id for update;
  if not found or g.status <> 'active' then raise exception 'เกมนี้จบไปแล้ว'; end if;
  ply  := jsonb_array_length(g.moves);
  side := case when ply % 2 = 0 then 'w' else 'b' end;
  if public._color_of(g, uid) is distinct from side then raise exception 'ยังไม่ถึงตาคุณ'; end if;
  if p_ply <> ply then raise exception 'out of sync'; end if;
  if p_from not between 0 and 63 or p_to not between 0 and 63 or p_from = p_to then raise exception 'bad move'; end if;

  -- white's first move is free; after that the mover's clock runs from turn_started_at
  if ply = 0 then
    left_sec := g.clock_w;
  else
    left_sec := (case side when 'w' then g.clock_w else g.clock_b end)
                - extract(epoch from now() - g.turn_started_at);
    if left_sec <= 0 then
      if side = 'w' then g.clock_w := 0; else g.clock_b := 0; end if;
      update public.online_games set clock_w = g.clock_w, clock_b = g.clock_b where id = p_id;
      return public._finish(p_id, case side when 'w' then 'b' else 'w' end,
                            case side when 'w' then 'ขาวหมดเวลา' else 'ดำหมดเวลา' end);
    end if;
    left_sec := left_sec + g.inc_sec;
  end if;

  update public.online_games
     set moves = moves || jsonb_build_array(jsonb_build_array(p_from, p_to)),
         clock_w = case side when 'w' then left_sec else clock_w end,
         clock_b = case side when 'b' then left_sec else clock_b end,
         turn_started_at = now(), draw_offer = null, updated_at = now()
   where id = p_id
  returning * into g;
  return g;
end $$;

-- either player may claim when the side to move has run out of time
create or replace function public.claim_online_timeout(p_id uuid)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); g public.online_games; ply int; side text; left_sec numeric;
begin
  select * into g from public.online_games where id = p_id for update;
  if not found or public._color_of(g, uid) is null then raise exception 'not a player'; end if;
  if g.status <> 'active' then return g; end if;
  ply := jsonb_array_length(g.moves);
  if ply = 0 then return g; end if;
  side := case when ply % 2 = 0 then 'w' else 'b' end;
  left_sec := (case side when 'w' then g.clock_w else g.clock_b end)
              - extract(epoch from now() - g.turn_started_at);
  if left_sec > 0 then return g; end if;
  update public.online_games set clock_w = case side when 'w' then 0 else clock_w end,
                                 clock_b = case side when 'b' then 0 else clock_b end
   where id = p_id;
  return public._finish(p_id, case side when 'w' then 'b' else 'w' end,
                        case side when 'w' then 'ขาวหมดเวลา' else 'ดำหมดเวลา' end);
end $$;

create or replace function public.resign_online_game(p_id uuid)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare g public.online_games; me text;
begin
  select * into g from public.online_games where id = p_id for update;
  me := public._color_of(g, auth.uid());
  if me is null then raise exception 'not a player'; end if;
  if g.status <> 'active' then return g; end if;
  return public._finish(p_id, case me when 'w' then 'b' else 'w' end,
                        case me when 'w' then 'ขาวยอมแพ้' else 'ดำยอมแพ้' end);
end $$;

create or replace function public.offer_online_draw(p_id uuid)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare g public.online_games; me text;
begin
  select * into g from public.online_games where id = p_id for update;
  me := public._color_of(g, auth.uid());
  if me is null then raise exception 'not a player'; end if;
  if g.status <> 'active' then return g; end if;
  update public.online_games set draw_offer = me, updated_at = now() where id = p_id returning * into g;
  return g;
end $$;

create or replace function public.answer_online_draw(p_id uuid, p_accept boolean)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare g public.online_games; me text;
begin
  select * into g from public.online_games where id = p_id for update;
  me := public._color_of(g, auth.uid());
  if me is null then raise exception 'not a player'; end if;
  if g.status <> 'active' or g.draw_offer is null or g.draw_offer = me then return g; end if;
  if p_accept then return public._finish(p_id, null, 'ตกลงเสมอ'); end if;
  update public.online_games set draw_offer = null, updated_at = now() where id = p_id returning * into g;
  return g;
end $$;

-- Checkmate, stalemate and counting results are detected in the browser and reported here.
create or replace function public.report_online_result(p_id uuid, p_winner text, p_reason text)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare g public.online_games;
begin
  select * into g from public.online_games where id = p_id for update;
  if public._color_of(g, auth.uid()) is null then raise exception 'not a player'; end if;
  if g.status <> 'active' or jsonb_array_length(g.moves) = 0 then return g; end if;
  if p_winner is not null and p_winner not in ('w', 'b') then raise exception 'bad winner'; end if;
  return public._finish(p_id, p_winner, p_reason);
end $$;

-- Elo update when an online game ends. A game counts once both sides have moved.
-- K = 40 for a player's first 30 rated games, then 20. The change is stored on the game row.
create or replace function public._online_game_rate()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  rw int; rb int; nw int; nb int; ew numeric; sw numeric; kw int; kb int;
begin
  if new.status = 'finished' and old.status is distinct from 'finished'
     and new.white is not null and new.black is not null and new.white <> new.black
     and jsonb_array_length(new.moves) >= 2 then
    select rating, rated_games into rw, nw from public.profiles where id = new.white for update;
    select rating, rated_games into rb, nb from public.profiles where id = new.black for update;
    rw := coalesce(rw, 1200); rb := coalesce(rb, 1200);
    kw := case when coalesce(nw, 0) < 30 then 40 else 20 end;
    kb := case when coalesce(nb, 0) < 30 then 40 else 20 end;
    ew := 1 / (1 + power(10::numeric, (rb - rw) / 400.0));
    sw := case new.winner when 'w' then 1 when 'b' then 0 else 0.5 end;
    new.white_delta := round(kw * (sw - ew));
    new.black_delta := round(kb * ((1 - sw) - (1 - ew)));
    update public.profiles set rating = greatest(100, rating + new.white_delta), rated_games = rated_games + 1
     where id = new.white;
    update public.profiles set rating = greatest(100, rating + new.black_delta), rated_games = rated_games + 1
     where id = new.black;
  end if;
  return new;
end $$;

drop trigger if exists online_game_rate on public.online_games;
create trigger online_game_rate
  before update on public.online_games
  for each row execute function public._online_game_rate();

-- write both players' history rows when an online game ends
create or replace function public._online_game_finished()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.status = 'finished' and old.status is distinct from 'finished' then
    insert into public.games (user_id, mode, human, tc, winner, reason, line, clock, opponent_name, online_id,
                              rating_after, rating_delta)
    select x.uid, 'online', x.col, new.base_sec || '+' || new.inc_sec, new.winner, new.reason, new.moves,
           jsonb_build_object('w', new.clock_w, 'b', new.clock_b), x.opp, new.id,
           case when x.delta is not null then (select rating from public.profiles where id = x.uid) end, x.delta
      from (values (new.white, 'w', new.black_name, new.white_delta),
                   (new.black, 'b', new.white_name, new.black_delta)) as x (uid, col, opp, delta)
     where x.uid is not null;
  end if;
  return new;
end $$;

drop trigger if exists online_game_finished on public.online_games;
create trigger online_game_finished
  after update on public.online_games
  for each row execute function public._online_game_finished();

-- Rematch: each player asks once the game is over; when both have asked, a new game starts
-- straight away with colours swapped, and the old row points to it.
create or replace function public.offer_rematch(p_id uuid)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare g public.online_games; me text; nid uuid;
begin
  select * into g from public.online_games where id = p_id for update;
  me := public._color_of(g, auth.uid());
  if me is null then raise exception 'not a player'; end if;
  if g.status <> 'finished' or g.rematch_id is not null then return g; end if;
  if g.rematch_offer is null or g.rematch_offer = me then
    update public.online_games set rematch_offer = me, updated_at = now() where id = p_id returning * into g;
    return g;
  end if;
  insert into public.online_games (code, is_private, created_by, white, black, white_name, black_name,
                                   white_rating, black_rating, base_sec, inc_sec, clock_w, clock_b,
                                   status, turn_started_at)
  values (public._new_code(), true, auth.uid(), g.black, g.white, g.black_name, g.white_name,
          public._rating_of(g.black), public._rating_of(g.white), g.base_sec, g.inc_sec, g.base_sec, g.base_sec,
          'active', now())
  returning id into nid;
  update public.online_games set rematch_id = nid, rematch_offer = null, updated_at = now()
   where id = p_id returning * into g;
  return g;
end $$;

create or replace function public.decline_rematch(p_id uuid)
returns public.online_games language plpgsql security definer set search_path = '' as $$
declare g public.online_games;
begin
  select * into g from public.online_games where id = p_id for update;
  if public._color_of(g, auth.uid()) is null then raise exception 'not a player'; end if;
  if g.rematch_id is not null then return g; end if;
  update public.online_games set rematch_offer = null, updated_at = now() where id = p_id returning * into g;
  return g;
end $$;

-- only signed-in players may call the game functions
do $$
declare f text;
begin
  foreach f in array array[
    'create_online_game(int,int,boolean)', 'quick_match(int,int)', 'join_online_game(text)',
    'cancel_online_game(uuid)', 'make_online_move(uuid,int,int,int)', 'claim_online_timeout(uuid)',
    'resign_online_game(uuid)', 'offer_online_draw(uuid)', 'answer_online_draw(uuid,boolean)',
    'report_online_result(uuid,text,text)', 'offer_rematch(uuid)', 'decline_rematch(uuid)']
  loop
    execute format('revoke execute on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array['_my_name()', '_finish(uuid,text,text)', '_join(uuid)', '_online_game_finished()',
                           '_online_game_rate()', '_rating_of(uuid)', '_new_code()']
  loop
    execute format('revoke execute on function public.%s from public, anon, authenticated', f);
  end loop;
end $$;
