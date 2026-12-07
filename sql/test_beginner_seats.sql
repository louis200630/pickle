-- Test page: remember WHICH seats are beginners (1 = participant, 2.. = companions), like dupr_slots_test.
-- is_beginner / companion_beginner_count stay the source for capacity rules and the production page;
-- beginner_slots_test is kept consistent with them by a trigger, and the _test functions below set it exactly.
-- Additive only: no existing function is changed, and no existing booking or waitlist row is rewritten.
-- Rows that predate this column (including settled, read-only history) are read through the canonical
-- fallback below, so they never need to be updated.

alter table public.bookings add column if not exists beginner_slots_test integer[] not null default '{}';
alter table public.session_waitlist add column if not exists beginner_slots_test integer[] not null default '{}';

-- Seats implied by the counts: participant first, then the first N companions.
create or replace function private.canonical_beginner_slots_test(p_is_beginner boolean, p_companions integer, p_party_size integer)
returns integer[] language sql immutable set search_path = '' as $$
  select coalesce(array_agg(n order by n), '{}')
  from (
    select 1 as n where coalesce(p_is_beginner, false)
    union all
    select generate_series(2, least(coalesce(p_companions, 0) + 1, greatest(coalesce(p_party_size, 1), 1)))
  ) s
$$;

-- Does a seat list agree with the counts and the party size?
create or replace function private.beginner_slots_match_test(p_slots integer[], p_is_beginner boolean, p_companions integer, p_party_size integer)
returns boolean language sql immutable set search_path = '' as $$
  select (1 = any(coalesce(p_slots, '{}'))) = coalesce(p_is_beginner, false)
     and (select count(*) from unnest(coalesce(p_slots, '{}')) n where n > 1) = coalesce(p_companions, 0)
     and not exists (select 1 from unnest(coalesce(p_slots, '{}')) n where n < 1 or n > greatest(coalesce(p_party_size, 1), 1))
$$;

-- Any write that changes the counts outside the _test seat functions (production page, substitute,
-- party-size edit, promotion) falls back to the canonical seats, so the list never contradicts the counts.
create or replace function private.sync_beginner_slots_test() returns trigger language plpgsql set search_path = '' as $$
begin
  if exists (select 1 from public.sessions s where s.id = new.session_id and s.status = 'settled') then
    return new; -- settled history: leave the row exactly as the protection trigger expects
  end if;
  if (to_jsonb(new)->>'status') = 'cancelled' then -- bookings only; the waitlist has no status column
    new.beginner_slots_test := '{}';
  elsif tg_op = 'UPDATE' and new.player_id is distinct from old.player_id then
    new.beginner_slots_test := private.canonical_beginner_slots_test(new.is_beginner, new.companion_beginner_count, new.party_size);
  elsif not private.beginner_slots_match_test(new.beginner_slots_test, new.is_beginner, new.companion_beginner_count, new.party_size) then
    new.beginner_slots_test := private.canonical_beginner_slots_test(new.is_beginner, new.companion_beginner_count, new.party_size);
  end if;
  return new;
end $$;

drop trigger if exists sync_beginner_slots_test on public.bookings;
create trigger sync_beginner_slots_test before insert or update of is_beginner, companion_beginner_count, party_size, player_id, status
  on public.bookings for each row execute function private.sync_beginner_slots_test();
drop trigger if exists sync_beginner_slots_test on public.session_waitlist;
create trigger sync_beginner_slots_test before insert or update of is_beginner, companion_beginner_count, party_size, player_id
  on public.session_waitlist for each row execute function private.sync_beginner_slots_test();

-- Seats to show for a row: the stored list when it agrees with the counts, otherwise what the counts imply.
create or replace function private.effective_beginner_slots_test(p_slots integer[], p_is_beginner boolean, p_companions integer, p_party_size integer)
returns integer[] language sql immutable set search_path = '' as $$
  select case when private.beginner_slots_match_test(p_slots, p_is_beginner, p_companions, p_party_size)
              then coalesce(p_slots, '{}')
              else private.canonical_beginner_slots_test(p_is_beginner, p_companions, p_party_size) end
$$;

-- Book (or join the waitlist) with exact seats. The counts are derived from the seat list on the server.
create or replace function public.book_with_seats_test(p_session_id uuid, p_player_id uuid, p_phone text, p_nickname text,
  p_party_size integer, p_slots integer[], p_beginner_slots integer[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  seats integer[] := array(select distinct n from unnest(coalesce(p_beginner_slots, '{}')) n order by n);
  result jsonb; target uuid;
begin
  if exists (select 1 from unnest(seats) n where n is null or n not between 1 and p_party_size) then raise exception '新手人數有誤'; end if;
  result := public.book_with_dupr_test(p_session_id => p_session_id, p_player_id => p_player_id, p_phone => p_phone,
    p_nickname => p_nickname, p_party_size => p_party_size, p_is_beginner => 1 = any(seats),
    p_companion_beginner_count => (select count(*)::int from unnest(seats) n where n > 1), p_slots => p_slots);
  target := p_player_id;
  if target is null then select id into strict target from public.players where phone = public.normalize_tw_phone(p_phone); end if;
  if result->>'status' = 'booked' then
    update public.bookings set beginner_slots_test = seats where session_id = p_session_id and player_id = target and status = 'active';
  else
    update public.session_waitlist set beginner_slots_test = seats where session_id = p_session_id and player_id = target;
  end if;
  return result;
end $$;

-- Toggle one seat after booking. Capacity and permission checks stay in update_booking_beginners.
create or replace function public.edit_beginner_slot_test(p_booking_id uuid, p_slot integer, p_selected boolean, p_expected_player uuid)
returns integer[] language plpgsql security definer set search_path = '' as $$
declare b public.bookings%rowtype; seats integer[];
begin
  select * into strict b from public.bookings where id = p_booking_id for update;
  if b.player_id is distinct from p_expected_player or b.status <> 'active' or p_slot is null or p_slot not between 1 and b.party_size then
    raise exception '報名資料已變更，請重新載入';
  end if;
  seats := array_remove(private.effective_beginner_slots_test(b.beginner_slots_test, b.is_beginner, b.companion_beginner_count, b.party_size), p_slot);
  if p_selected then seats := array_append(seats, p_slot); end if;
  seats := array(select distinct n from unnest(seats) n order by n);
  perform public.update_booking_beginners(p_booking_id => p_booking_id, p_is_beginner => 1 = any(seats),
    p_companion_beginner_count => (select count(*)::int from unnest(seats) n where n > 1));
  update public.bookings set beginner_slots_test = seats where id = p_booking_id;
  return seats;
end $$;

-- Promotion keeps the waitlist seats.
create or replace function public.promote_with_seats_test(p_session_id uuid, p_player_id uuid)
returns uuid language plpgsql security definer set search_path = '' as $$
declare seats integer[]; bid uuid;
begin
  select beginner_slots_test into seats from public.session_waitlist where session_id = p_session_id and player_id = p_player_id;
  bid := public.promote_with_dupr_test(p_session_id, p_player_id);
  if seats is not null then
    update public.bookings b set beginner_slots_test = seats
      where b.id = bid and private.beginner_slots_match_test(seats, b.is_beginner, b.companion_beginner_count, b.party_size);
  end if;
  return bid;
end $$;

-- Reads: the existing DUPR reads plus the beginner seats.
create or replace function public.my_seat_bookings_test(p_limit integer, p_offset integer)
returns setof jsonb language sql stable security definer set search_path = '' as $$
  select r.v || jsonb_build_object('beginner_slots',
    private.effective_beginner_slots_test(b.beginner_slots_test, b.is_beginner, b.companion_beginner_count, b.party_size))
  from public.my_dupr_bookings_test(p_limit, p_offset) with ordinality r(v, n)
  join public.bookings b on b.id = (r.v->>'booking_id')::uuid
  order by r.n
$$;
create or replace function public.admin_seat_party_test(p_session_id uuid)
returns setof jsonb language sql stable security definer set search_path = '' as $$
  select r.v || jsonb_build_object('beginner_slots',
    private.effective_beginner_slots_test(b.beginner_slots_test, b.is_beginner, b.companion_beginner_count, b.party_size))
  from public.admin_dupr_party_test(p_session_id) with ordinality r(v, n)
  join public.bookings b on b.id = (r.v->>'booking_id')::uuid
  order by r.n
$$;

revoke all on function public.book_with_seats_test(uuid, uuid, text, text, integer, integer[], integer[]),
  public.edit_beginner_slot_test(uuid, integer, boolean, uuid), public.promote_with_seats_test(uuid, uuid),
  public.my_seat_bookings_test(integer, integer), public.admin_seat_party_test(uuid) from public, anon;
grant execute on function public.book_with_seats_test(uuid, uuid, text, text, integer, integer[], integer[]),
  public.edit_beginner_slot_test(uuid, integer, boolean, uuid), public.promote_with_seats_test(uuid, uuid),
  public.my_seat_bookings_test(integer, integer), public.admin_seat_party_test(uuid) to authenticated;
revoke all on function private.canonical_beginner_slots_test(boolean, integer, integer),
  private.effective_beginner_slots_test(integer[], boolean, integer, integer),
  private.beginner_slots_match_test(integer[], boolean, integer, integer), private.sync_beginner_slots_test() from public, anon;