-- Player edits use server prices and preserve tickets for the first seats.
create function private.standard_party_payment_test(s public.sessions,b public.bookings,f public.financial_entries)
returns boolean language sql stable set search_path='' as $$
  select f.status='pending' and f.player_id=b.player_id and f.session_id=b.session_id
    and f.package_delta<=0 and s.default_price>=0
    and case when s.default_package_units>0 then
      f.package_delta % s.default_package_units=0
      and -f.package_delta / s.default_package_units <= b.party_size
      and f.amount = (b.party_size + f.package_delta / s.default_package_units)*s.default_price
    else f.package_delta=0 and f.amount=b.party_size*s.default_price end
$$;

create function public.my_party_bookings_test(p_limit int,p_offset int)
returns setof jsonb language sql stable security definer set search_path='' as $$
  select r.v || jsonb_build_object(
    'edit_until',least(s.start_at,s.registration_deadline),
    'unit_price',s.default_price,'ticket_units',s.default_package_units,
    'party_version',concat_ws('/',b.player_id,b.party_size,s.xmin,f.xmin),
    'standard_payment',private.standard_party_payment_test(s,b,f),
    'party_limit',least(50,s.capacity-(select coalesce(sum(t.party_size),0)
      from public.bookings t where t.session_id=s.id and t.status='active' and t.id<>b.id)))
  from public.my_seat_bookings_test(p_limit,p_offset) with ordinality r(v,n)
  join public.bookings b on b.id=(r.v->>'booking_id')::uuid
  join public.sessions s on s.id=b.session_id
  left join public.financial_entries f on f.booking_id=b.id
    and (select count(*) from public.financial_entries e where e.booking_id=b.id)=1
  order by r.n
$$;

create function public.resize_my_party_test(p_booking_id uuid,p_size int,p_version text)
returns void language plpgsql security definer set search_path='' as $$
declare
  actor uuid := private.current_player_id();
  s public.sessions;
  b public.bookings;
  f public.financial_entries;
  version_now text;
  seats int[];
  tickets int;
  cash int;
  history text;
begin
  if actor is null or p_size is null or p_size not between 1 and 50 then
    raise exception '請登入並確認報名人數';
  end if;
  select x.* into s from public.sessions x join public.bookings t on t.session_id=x.id
    where t.id=p_booking_id and actor in (t.player_id,t.booked_by_player_id) for update of x;
  if not found then raise exception '無法修改此報名'; end if;
  select * into b from public.bookings where id=p_booking_id and session_id=s.id
    and status='active' and actor in (player_id,booked_by_player_id) for update;
  if not found then raise exception '報名已異動，請重新整理'; end if;
  select * into f from public.financial_entries where booking_id=b.id for update;
  if (select count(*) from public.financial_entries where booking_id=b.id)<>1
    or private.standard_party_payment_test(s,b,f) is not true then
    raise exception '請聯絡管理員核對付款資料';
  end if;
  select concat_ws('/',t.player_id,t.party_size,x.xmin,e.xmin) into version_now
    from public.bookings t,public.sessions x,public.financial_entries e
    where t.id=b.id and x.id=s.id and e.id=f.id;
  if version_now is distinct from p_version then raise exception '資料已變更，請重新整理'; end if;
  if s.status<>'open' or s.settled_at is not null or clock_timestamp()>=least(s.registration_deadline,s.start_at) then
    raise exception '場次已關閉或已截止';
  end if;
  if p_size=b.party_size then return; end if;
  if not exists(select 1 from public.players where id=b.player_id and account_status='active') then
    raise exception '參加者帳號已停用';
  end if;
  if p_size + (select coalesce(sum(party_size),0) from public.bookings
      where session_id=s.id and status='active' and id<>b.id)>s.capacity then
    raise exception '剩餘名額不足，請重新整理';
  end if;

  seats:=array(select n from unnest(private.effective_beginner_slots_test(
    b.beginner_slots_test,b.is_beginner,b.companion_beginner_count,b.party_size)) n where n<=p_size);
  tickets:=case when s.default_package_units>0 then least(p_size,-f.package_delta/s.default_package_units) else 0 end;
  cash:=(p_size-tickets)*s.default_price;
  history:=format('球友 %s 調整人數 %s→%s，金額 %s→%s，套票 %s→%s（%s）',
    actor,b.party_size,p_size,f.amount,cash,-f.package_delta,tickets*s.default_package_units,now());
  update public.bookings set party_size=p_size,beginner_slots_test=seats,
    companion_beginner_count=cardinality(array_remove(seats,1)),
    dupr_slots_test=array(select n from unnest(b.dupr_slots_test) n where n<=p_size)
    where id=b.id;
  update public.financial_entries set amount=cash,package_delta=-tickets*s.default_package_units,
    note=concat_ws('；',nullif(note,''),history) where id=f.id;
end $$;
revoke all on function public.my_party_bookings_test(int,int),public.resize_my_party_test(uuid,int,text) from public,anon;
grant execute on function public.my_party_bookings_test(int,int),public.resize_my_party_test(uuid,int,text) to authenticated;
