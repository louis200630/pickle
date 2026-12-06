alter table public.session_waitlist add column is_beginner boolean not null default false, add column companion_beginner_count integer not null default 0 check (companion_beginner_count >= 0 and companion_beginner_count < party_size);
CREATE OR REPLACE FUNCTION public.book_or_waitlist_test(p_session_id uuid, p_player_id uuid, p_phone text, p_nickname text, p_party_size integer, p_is_beginner boolean, p_companion_beginner_count integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid;
  v_session public.sessions%ROWTYPE;
  v_registered integer;
  v_phone text;
  v_nickname text;
  v_player uuid;
  v_player_status text;
  v_position integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION '請先登入';
  END IF;
  v_actor := private.current_player_id();
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Linked active player profile required.';
  END IF;
  IF p_party_size IS NULL OR p_party_size < 1 OR p_party_size > 20 THEN
    RAISE EXCEPTION '報名人數必須介於 1 到 20 人';
  END IF;

  IF p_is_beginner IS NULL OR p_companion_beginner_count IS NULL OR p_companion_beginner_count < 0 OR p_companion_beginner_count >= p_party_size THEN
    RAISE EXCEPTION '同行新手人數必須介於 0 與同行人數之間';
  END IF;
  -- who is being booked
  IF p_player_id IS NOT NULL THEN
    SELECT id, phone, nickname, account_status INTO v_player, v_phone, v_nickname, v_player_status
    FROM public.players WHERE id = p_player_id;
    IF v_player IS NULL THEN
      RAISE EXCEPTION '找不到這位球友';
    END IF;
    IF v_player_status = 'disabled' THEN
      RAISE EXCEPTION 'This player account is disabled.';
    END IF;
  ELSE
    v_phone := public.normalize_tw_phone(p_phone);
    v_nickname := nullif(trim(p_nickname), '');
    IF v_nickname IS NULL THEN
      RAISE EXCEPTION 'Nickname is required.';
    END IF;
  END IF;

  -- lock the session so capacity and waitlist decisions are serialized
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Session not found.';
  END IF;
  IF v_session.status <> 'open' THEN
    RAISE EXCEPTION 'Session is not open for booking.';
  END IF;
  IF v_session.registration_deadline IS NOT NULL AND now() > v_session.registration_deadline THEN
    RAISE EXCEPTION 'Registration deadline has passed.';
  END IF;

  SELECT coalesce(sum(b.party_size), 0)::integer INTO v_registered
  FROM public.bookings b
  WHERE b.session_id = p_session_id AND b.status = 'active';

  -- spots remain: book through the existing functions (same rules as today)
  IF v_registered + p_party_size <= v_session.capacity THEN
    IF p_party_size >= 2 AND v_phone IS DISTINCT FROM (SELECT phone FROM public.players WHERE id = v_actor) THEN
      PERFORM public.create_friend_group_booking_test(
        p_session_id, v_phone, v_nickname, p_party_size, p_is_beginner, p_companion_beginner_count);
    ELSE
      PERFORM public.create_booking_with_beginners(
        p_session_id => p_session_id, p_phone => v_phone, p_nickname => v_nickname,
        p_party_size => p_party_size, p_is_beginner => p_is_beginner,
        p_companion_beginner_count => p_companion_beginner_count);
    END IF;
    RETURN jsonb_build_object('status', 'booked');
  END IF;

  -- full: waitlist (no booking, no financial entry)
  IF v_player IS NULL THEN
    SELECT id, account_status INTO v_player, v_player_status
    FROM public.players WHERE phone = v_phone LIMIT 1;
    IF v_player IS NULL THEN
      INSERT INTO public.players(phone, nickname, role, account_status)
      VALUES (v_phone, v_nickname, 'player', 'active')
      RETURNING id INTO v_player;
    ELSIF v_player_status = 'disabled' THEN
      RAISE EXCEPTION 'This player account is disabled.';
    END IF;
  END IF;

  IF EXISTS (SELECT 1 FROM public.bookings
             WHERE session_id = p_session_id AND player_id = v_player AND status = 'active') THEN
    RAISE EXCEPTION 'This player is already booked for this session.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.session_waitlist
             WHERE session_id = p_session_id AND player_id = v_player) THEN
    RAISE EXCEPTION '已在候補名單中';
  END IF;

  INSERT INTO public.session_waitlist(session_id, player_id, added_by_player_id, party_size, is_beginner, companion_beginner_count)
  VALUES (p_session_id, v_player, v_actor, p_party_size, p_is_beginner, p_companion_beginner_count);

  SELECT count(*)::integer INTO v_position FROM public.session_waitlist WHERE session_id = p_session_id;
  RETURN jsonb_build_object('status', 'waitlisted', 'position', v_position);
END;
$function$
;
CREATE OR REPLACE FUNCTION public.admin_promote_waitlist_test(p_session_id uuid, p_player_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid;
  v_session public.sessions%ROWTYPE;
  v_wait public.session_waitlist%ROWTYPE;
  v_registered integer;
  v_player_status text;
  v_auth_user uuid;
  v_booking uuid;
  v_balance integer;
  v_reserved integer;
  v_amount integer;
  v_delta integer;
  v_required_units integer;
BEGIN
  IF NOT private.is_active_admin_test() THEN
    RAISE EXCEPTION 'Admin permission required';
  END IF;
  v_actor := private.current_player_id();

  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Session not found.';
  END IF;
  IF v_session.status <> 'open' THEN
    RAISE EXCEPTION '場次已結算或取消，無法遞補';
  END IF;

  SELECT * INTO v_wait FROM public.session_waitlist
  WHERE session_id = p_session_id AND player_id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION '這位球友不在候補名單中';
  END IF;

  SELECT coalesce(sum(b.party_size), 0)::integer INTO v_registered
  FROM public.bookings b
  WHERE b.session_id = p_session_id AND b.status = 'active';
  IF v_registered + v_wait.party_size > v_session.capacity THEN
    RAISE EXCEPTION '名額不足，目前剩 % 位', greatest(v_session.capacity - v_registered, 0);
  END IF;

  SELECT account_status, auth_user_id INTO v_player_status, v_auth_user
  FROM public.players WHERE id = p_player_id FOR UPDATE;
  IF v_player_status = 'disabled' THEN
    RAISE EXCEPTION 'This player account is disabled.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.bookings
             WHERE session_id = p_session_id AND player_id = p_player_id AND status = 'active') THEN
    RAISE EXCEPTION 'This player is already booked for this session.';
  END IF;

  INSERT INTO public.bookings(
    session_id, player_id, original_player_id, booked_by_player_id,
    status, party_size, is_beginner, companion_beginner_count
  )
  VALUES (
    p_session_id, p_player_id, p_player_id, coalesce(v_wait.added_by_player_id, v_actor),
    'active', v_wait.party_size, v_wait.is_beginner, v_wait.companion_beginner_count
  ) RETURNING id INTO v_booking;

  -- same pricing rule as create_friend_group_booking_test
  v_required_units := v_session.default_package_units * v_wait.party_size;
  IF v_auth_user IS NULL THEN
    v_amount := v_session.default_price * v_wait.party_size;
    v_delta := 0;
  ELSE
    SELECT coalesce(sum(package_delta), 0)::integer INTO v_balance
    FROM public.financial_entries
    WHERE player_id = p_player_id AND status = 'confirmed';
    SELECT coalesce(sum(package_delta), 0)::integer INTO v_reserved
    FROM public.financial_entries
    WHERE player_id = p_player_id AND status = 'pending' AND package_delta < 0;
    IF v_required_units > 0 AND v_balance + v_reserved >= v_required_units THEN
      v_amount := 0;
      v_delta := -v_required_units;
    ELSE
      v_amount := v_session.default_price * v_wait.party_size;
      v_delta := 0;
    END IF;
  END IF;

  INSERT INTO public.financial_entries(player_id, booking_id, session_id, amount, package_delta, status, note)
  VALUES (p_player_id, v_booking, p_session_id, v_amount, v_delta, 'pending',
          CASE WHEN v_wait.party_size > 1 THEN '候補遞補，共 ' || v_wait.party_size || ' 位' ELSE '候補遞補' END);

  RETURN v_booking;
END;
$function$
;