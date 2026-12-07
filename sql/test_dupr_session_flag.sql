alter table public.sessions add column dupr_enabled_test boolean not null default false;
update public.sessions s set dupr_enabled_test=true where category like '%【DUPR】' or exists(select 1 from public.bookings b where b.session_id=s.id and cardinality(b.dupr_slots_test)>0) or exists(select 1 from public.session_waitlist w where w.session_id=s.id and cardinality(w.dupr_slots_test)>0);
create function public.list_admin_dupr_sessions_test(p_limit int,p_offset int,p_status text) returns setof jsonb language sql stable security definer set search_path='' as $$
select r.v||jsonb_build_object('dupr_enabled',s.dupr_enabled_test,'category',regexp_replace(s.category,'【DUPR】$','')) from public.list_admin_sessions_with_beginners(p_limit,p_offset,p_status) with ordinality r(v,n) join public.sessions s on s.id=(r.v->>'session_id')::uuid order by r.n $$;
revoke all on function public.list_admin_dupr_sessions_test(int,int,text) from public,anon;
grant execute on function public.list_admin_dupr_sessions_test(int,int,text) to authenticated;
create function public.list_public_dupr_sessions_test(p_limit int,p_offset int,p_status text) returns setof jsonb language sql stable security definer set search_path='' as $$
select r.v||jsonb_build_object('dupr_enabled',s.dupr_enabled_test,'category',regexp_replace(s.category,'【DUPR】$','')) from public.list_public_sessions_with_beginners(p_limit,p_offset,p_status) with ordinality r(v,n) join public.sessions s on s.id=(r.v->>'id')::uuid order by r.n $$;
revoke all on function public.list_public_dupr_sessions_test(int,int,text) from public,anon;
grant execute on function public.list_public_dupr_sessions_test(int,int,text) to anon,authenticated;
create function public.update_dupr_session_test(p_session_id uuid,p_start_at timestamptz,p_end_at timestamptz,p_venue text,p_venue_url text,p_category text,p_capacity int,p_default_price int,p_default_package_units int,p_registration_deadline timestamptz,p_public_note text,p_internal_note text,p_photo_path text,p_beginner_capacity int,p_dupr_enabled boolean) returns void language plpgsql security definer set search_path='' as $$ begin
if not coalesce(private.is_active_admin_test(),false) then raise exception '需要管理員權限'; end if;
perform public.update_session_with_beginners(p_session_id,p_start_at,p_end_at,p_venue,p_venue_url,p_category,p_capacity,p_default_price,p_default_package_units,p_registration_deadline,p_public_note,p_internal_note,p_photo_path,p_beginner_capacity);
update public.sessions set dupr_enabled_test=p_dupr_enabled where id=p_session_id;
end $$;
revoke all on function public.update_dupr_session_test(p_session_id uuid,p_start_at timestamptz,p_end_at timestamptz,p_venue text,p_venue_url text,p_category text,p_capacity int,p_default_price int,p_default_package_units int,p_registration_deadline timestamptz,p_public_note text,p_internal_note text,p_photo_path text,p_beginner_capacity int,p_dupr_enabled boolean) from public,anon;
grant execute on function public.update_dupr_session_test(p_session_id uuid,p_start_at timestamptz,p_end_at timestamptz,p_venue text,p_venue_url text,p_category text,p_capacity int,p_default_price int,p_default_package_units int,p_registration_deadline timestamptz,p_public_note text,p_internal_note text,p_photo_path text,p_beginner_capacity int,p_dupr_enabled boolean) to authenticated;
CREATE OR REPLACE FUNCTION public.book_with_dupr_test(p_session_id uuid, p_player_id uuid, p_phone text, p_nickname text, p_party_size integer, p_is_beginner boolean, p_companion_beginner_count integer, p_slots integer[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result jsonb; target uuid;
begin
 if exists(select 1 from unnest(p_slots) n where n is null or n not between 1 and p_party_size) then raise exception '參賽人數有誤'; end if;
 result:=public.book_or_waitlist_test(p_session_id,p_player_id,p_phone,p_nickname,p_party_size,p_is_beginner,p_companion_beginner_count);
 if cardinality(p_slots)>0 and not exists(select 1 from public.sessions where id=p_session_id and dupr_enabled_test) then raise exception '此場次未開放 DUPR 參賽'; end if;
 target:=p_player_id;
 if target is null then select id into strict target from public.players where phone=public.normalize_tw_phone(p_phone); end if;
 if result->>'status'='booked' then update public.bookings set dupr_slots_test=array(select distinct n from unnest(p_slots) n order by n) where session_id=p_session_id and player_id=target and status='active';
 else update public.session_waitlist set dupr_slots_test=array(select distinct n from unnest(p_slots) n order by n) where session_id=p_session_id and player_id=target; end if;
 if not found then raise exception '無法儲存參賽名單'; end if;
 return result;
end $function$
;
CREATE OR REPLACE FUNCTION public.edit_dupr_slot_test(p_booking_id uuid, p_slot integer, p_selected boolean, p_expected_player uuid)
 RETURNS integer[]
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare actor uuid:=private.current_player_id(); b public.bookings%rowtype; slots int[];
begin
 if actor is null then raise exception '請先登入'; end if;
 perform 1 from public.sessions s join public.bookings t on t.session_id=s.id where t.id=p_booking_id and s.status='open' and s.dupr_enabled_test for update of s;
 if not found then raise exception '場次已關閉'; end if;
 select * into strict b from public.bookings where id=p_booking_id for update;
 if actor<>b.player_id and actor is distinct from b.booked_by_player_id and not coalesce(private.is_active_admin_test(),false) then raise exception '無法修改此報名'; end if;
 if b.player_id is distinct from p_expected_player or b.status<>'active' or p_slot is null or p_slot not between 1 and b.party_size then raise exception '報名資料已變更，請重新載入'; end if;
 slots:=array_remove(b.dupr_slots_test,p_slot);
 if p_selected then slots:=array_append(slots,p_slot); end if;
 update public.bookings set dupr_slots_test=slots where id=b.id;
 return slots;
end $function$
;
CREATE OR REPLACE FUNCTION public.my_dupr_bookings_test(p_limit integer, p_offset integer)
 RETURNS SETOF jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
select r.v||jsonb_build_object('dupr_enabled',s.dupr_enabled_test,'dupr_slots',b.dupr_slots_test,'dupr_player_id',b.player_id) from public.get_my_bookings_with_beginners(p_limit,p_offset) with ordinality r(v,n) join public.bookings b on b.id=(r.v->>'booking_id')::uuid join public.sessions s on s.id=b.session_id order by r.n $function$
;
