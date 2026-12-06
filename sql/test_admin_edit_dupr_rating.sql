create table private.dupr_rating_audit_test (
  changed_at timestamptz not null default now(),
  operator_id uuid not null,
  player_id uuid not null,
  previous_rating numeric,
  new_rating numeric
);
revoke all on private.dupr_rating_audit_test from public, anon, authenticated;

create function public.admin_edit_dupr_rating_test(p_player_id uuid, p_expected numeric, p_rating numeric)
returns void language plpgsql security definer set search_path='' as $$
declare previous numeric;
begin
  if not coalesce(private.is_active_admin_test(),false) then raise exception '需要管理員權限'; end if;
  if p_rating is not null and (p_rating not between 2 and 8 or scale(p_rating)>3) then
    raise exception 'DUPR 分數需介於 2 到 8，最多三位小數';
  end if;
  select dupr_rating into strict previous from public.players where id=p_player_id for update;
  if previous is distinct from p_expected then raise exception '分數已更新，請重新開啟球友資料'; end if;
  if previous is not distinct from p_rating then return; end if;
  update public.players set dupr_rating=p_rating where id=p_player_id;
  insert into private.dupr_rating_audit_test(operator_id,player_id,previous_rating,new_rating)
  values(private.current_player_id(),p_player_id,previous,p_rating);
end $$;
revoke all on function public.admin_edit_dupr_rating_test(uuid,numeric,numeric) from public,anon;
grant execute on function public.admin_edit_dupr_rating_test(uuid,numeric,numeric) to authenticated;
