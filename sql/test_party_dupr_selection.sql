alter table public.bookings add column dupr_slots_test integer[] not null default '{}';
alter table public.session_waitlist add column dupr_slots_test integer[] not null default '{}';
update public.bookings b set dupr_slots_test=array[1] from private.dupr_participants_test d where b.id=d.booking_id and b.player_id=d.player_id and b.status='active';
drop trigger clear_dupr_on_session_change on public.sessions;
create function private.trim_dupr_slots_test() returns trigger language plpgsql set search_path='' as $$
begin
 if new.player_id is distinct from old.player_id or new.status='cancelled' then new.dupr_slots_test:='{}';
 else new.dupr_slots_test:=array(select n from unnest(new.dupr_slots_test) n where n between 1 and new.party_size); end if;
 return new;
end $$;
create trigger trim_dupr_slots before update of party_size,player_id,status on public.bookings for each row execute function private.trim_dupr_slots_test();

create function public.book_with_dupr_test(p_session_id uuid,p_player_id uuid,p_phone text,p_nickname text,p_party_size int,p_is_beginner boolean,p_companion_beginner_count int,p_slots int[]) returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb; target uuid;
begin
 if exists(select 1 from unnest(p_slots) n where n is null or n not between 1 and p_party_size) then raise exception '參賽人數有誤'; end if;
 result:=public.book_or_waitlist_test(p_session_id,p_player_id,p_phone,p_nickname,p_party_size,p_is_beginner,p_companion_beginner_count);
 target:=p_player_id;
 if target is null then select id into strict target from public.players where phone=public.normalize_tw_phone(p_phone); end if;
 if result->>'status'='booked' then update public.bookings set dupr_slots_test=array(select distinct n from unnest(p_slots) n order by n) where session_id=p_session_id and player_id=target and status='active';
 else update public.session_waitlist set dupr_slots_test=array(select distinct n from unnest(p_slots) n order by n) where session_id=p_session_id and player_id=target; end if;
 if not found then raise exception '無法儲存參賽名單'; end if;
 return result;
end $$;
create function public.promote_with_dupr_test(p_session_id uuid,p_player_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare slots int[]; bid uuid;
begin
 perform 1 from public.sessions where id=p_session_id for update;
 select dupr_slots_test into slots from public.session_waitlist where session_id=p_session_id and player_id=p_player_id for update;
 bid:=public.admin_promote_waitlist_test(p_session_id,p_player_id);
 update public.bookings set dupr_slots_test=coalesce(slots,'{}') where id=bid;
 return bid;
end $$;
create function public.edit_dupr_slot_test(p_booking_id uuid,p_slot int,p_selected boolean,p_expected_player uuid) returns int[] language plpgsql security definer set search_path='' as $$
declare actor uuid:=private.current_player_id(); b public.bookings%rowtype; slots int[];
begin
 if actor is null then raise exception '請先登入'; end if;
 perform 1 from public.sessions s join public.bookings t on t.session_id=s.id where t.id=p_booking_id and s.status='open' for update of s;
 if not found then raise exception '場次已關閉'; end if;
 select * into strict b from public.bookings where id=p_booking_id for update;
 if actor<>b.player_id and actor is distinct from b.booked_by_player_id and not coalesce(private.is_active_admin_test(),false) then raise exception '無法修改此報名'; end if;
 if b.player_id is distinct from p_expected_player or b.status<>'active' or p_slot is null or p_slot not between 1 and b.party_size then raise exception '報名資料已變更，請重新載入'; end if;
 slots:=array_remove(b.dupr_slots_test,p_slot);
 if p_selected then slots:=array_append(slots,p_slot); end if;
 update public.bookings set dupr_slots_test=slots where id=b.id;
 return slots;
end $$;
create function public.my_dupr_bookings_test(p_limit int,p_offset int) returns setof jsonb language sql stable security definer set search_path='' as $$
select r.v||jsonb_build_object('dupr_slots',b.dupr_slots_test,'dupr_player_id',b.player_id) from public.get_my_bookings_with_beginners(p_limit,p_offset) with ordinality r(v,n) join public.bookings b on b.id=(r.v->>'booking_id')::uuid order by r.n $$;
create function public.admin_dupr_party_test(p_session_id uuid) returns setof jsonb language sql stable security definer set search_path='' as $$
select r.v||jsonb_build_object('dupr_slots',b.dupr_slots_test,'dupr_player_id',b.player_id) from public.get_admin_roster_with_remittance(p_session_id) with ordinality r(v,n) join public.bookings b on b.id=(r.v->>'booking_id')::uuid order by r.n $$;
revoke all on function public.book_with_dupr_test(uuid,uuid,text,text,int,boolean,int,int[]), public.promote_with_dupr_test(uuid,uuid), public.edit_dupr_slot_test(uuid,int,boolean,uuid), public.my_dupr_bookings_test(int,int), public.admin_dupr_party_test(uuid) from public,anon;
grant execute on function public.book_with_dupr_test(uuid,uuid,text,text,int,boolean,int,int[]), public.promote_with_dupr_test(uuid,uuid), public.edit_dupr_slot_test(uuid,int,boolean,uuid), public.my_dupr_bookings_test(int,int), public.admin_dupr_party_test(uuid) to authenticated;