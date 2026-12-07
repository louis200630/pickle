alter table public.sessions add constraint dupr_capacity_multiple_of_eight
  check (dupr_capacity_test >= 8 and dupr_capacity_test % 8 = 0);
