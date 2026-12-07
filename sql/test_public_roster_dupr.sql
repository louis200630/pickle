-- Test page: the public roster also says which seats play DUPR in this session (1 = participant, 2.. = companions).
-- Wraps the existing public roster; adds one key, dupr_slots. Read-only, writes nothing, safe to run again.
create or replace function public.get_public_roster_dupr_test(p_session_id uuid)
returns setof jsonb language sql stable security definer set search_path = '' as $$
  select to_jsonb(r) || jsonb_build_object('dupr_slots', coalesce(
           (select b.dupr_slots_test from public.bookings b where b.id = (to_jsonb(r)->>'booking_id')::uuid), '{}'))
  from public.get_public_roster_with_beginners(p_session_id) r
$$;

revoke all on function public.get_public_roster_dupr_test(uuid) from public;
grant execute on function public.get_public_roster_dupr_test(uuid) to anon, authenticated;
