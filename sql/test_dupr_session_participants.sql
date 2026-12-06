create table private.dupr_participants_test (
 booking_id uuid primary key references public.bookings(id) on delete cascade,
 player_id uuid not null references public.players(id) on delete cascade
);
revoke all on private.dupr_participants_test from public, anon, authenticated;
create function public.set_dupr_participant_test(p_session_id uuid,p_booking_id uuid,p_player_id uuid,p_selected boolean) returns void language plpgsql security definer set search_path='' as $$
begin
 if not coalesce(private.is_active_admin_test(),false) then raise exception '需要管理員權限'; end if;
 perform 1 from public.sessions where id=p_session_id and status='open' and category like '%【DUPR】' for update;
 if not found then raise exception '請重新確認場次狀態'; end if;
 perform 1 from public.bookings where id=p_booking_id and session_id=p_session_id and player_id=p_player_id and status='active' for update;
 if not found then raise exception '報名資料已變更，請重新載入'; end if;
 if p_selected then
 insert into private.dupr_participants_test values(p_booking_id,p_player_id) on conflict(booking_id) do update set player_id=excluded.player_id;
 else delete from private.dupr_participants_test where booking_id=p_booking_id; end if;
end $$;
create function public.get_admin_dupr_roster_test(p_session_id uuid) returns setof jsonb language sql stable security definer set search_path='' as $$
 select r.v || jsonb_build_object('dupr_selected', d.booking_id is not null) from public.get_admin_roster_with_remittance(p_session_id) with ordinality r(v,n)
 left join private.dupr_participants_test d on d.booking_id=(r.v->>'booking_id')::uuid and d.player_id=(r.v->>'player_id')::uuid and r.v->>'booking_status'='active' order by r.n
$$;
create function private.clear_dupr_selection_test() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_table_name='sessions' then delete from private.dupr_participants_test d using public.bookings b where b.session_id=new.id and d.booking_id=b.id;
 else delete from private.dupr_participants_test where booking_id=new.id; end if;
 return new;
end $$;
create trigger clear_dupr_on_roster_change after update of player_id,status on public.bookings for each row when(old.player_id is distinct from new.player_id or old.status is distinct from new.status) execute function private.clear_dupr_selection_test();
create trigger clear_dupr_on_session_change after update of category on public.sessions for each row when(old.category like '%【DUPR】' and new.category not like '%【DUPR】') execute function private.clear_dupr_selection_test();
revoke all on function public.set_dupr_participant_test(uuid,uuid,uuid,boolean), public.get_admin_dupr_roster_test(uuid) from public,anon;
grant execute on function public.set_dupr_participant_test(uuid,uuid,uuid,boolean), public.get_admin_dupr_roster_test(uuid) to authenticated;