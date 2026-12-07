alter table public.sessions add column dupr_capacity_test integer not null default 8 check (dupr_capacity_test >= 0);

create function private.check_dupr_booking_capacity() returns trigger
language plpgsql security definer set search_path='' as $$
declare allowed integer; used bigint;
begin
  if new.status <> 'active' or cardinality(new.dupr_slots_test) = 0 then return new; end if;
  select dupr_capacity_test into allowed from public.sessions where id = new.session_id for update;
  select coalesce(sum(cardinality(dupr_slots_test)),0) into used from public.bookings
    where session_id = new.session_id and status = 'active' and id <> new.id;
  if used + cardinality(new.dupr_slots_test) > allowed then
    raise exception 'DUPR 名額不足，請減少勾選人數';
  end if;
  return new;
end $$;

create trigger verify_dupr_capacity after insert or update of status, session_id, dupr_slots_test on public.bookings
for each row execute function private.check_dupr_booking_capacity();

create function private.check_dupr_capacity_edit() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if new.dupr_capacity_test < (select coalesce(sum(cardinality(dupr_slots_test)),0)
    from public.bookings where session_id = new.id and status = 'active') then
    raise exception 'DUPR 名額上限不能少於已勾選人數';
  end if;
  return new;
end $$;

create trigger check_dupr_capacity_edit before update of dupr_capacity_test on public.sessions
for each row execute function private.check_dupr_capacity_edit();

create or replace function public.list_admin_dupr_sessions_test(p_limit int,p_offset int,p_status text) returns setof jsonb language sql stable security definer set search_path='' as $$
select r.v||jsonb_build_object('dupr_capacity',s.dupr_capacity_test,'dupr_enabled',s.dupr_enabled_test,'category',regexp_replace(s.category,'【DUPR】$','')) from public.list_admin_sessions_with_beginners(p_limit,p_offset,p_status) with ordinality r(v,n) join public.sessions s on s.id=(r.v->>'session_id')::uuid order by r.n $$;

create function public.update_dupr_session_capacity_test(p_session_id uuid,p_start_at timestamptz,p_end_at timestamptz,p_venue text,p_venue_url text,p_category text,p_capacity int,p_default_price int,p_default_package_units int,p_registration_deadline timestamptz,p_public_note text,p_internal_note text,p_photo_path text,p_beginner_capacity int,p_dupr_enabled boolean,p_dupr_capacity int)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform public.update_dupr_session_test(p_session_id,p_start_at,p_end_at,p_venue,p_venue_url,p_category,p_capacity,p_default_price,p_default_package_units,p_registration_deadline,p_public_note,p_internal_note,p_photo_path,p_beginner_capacity,p_dupr_enabled);
  update public.sessions set dupr_capacity_test = p_dupr_capacity where id = p_session_id;
end $$;
revoke all on function public.update_dupr_session_capacity_test(uuid,timestamptz,timestamptz,text,text,text,int,int,int,timestamptz,text,text,text,int,boolean,int) from public,anon;
grant execute on function public.update_dupr_session_capacity_test(uuid,timestamptz,timestamptz,text,text,text,int,int,int,timestamptz,text,text,text,int,boolean,int) to authenticated;
