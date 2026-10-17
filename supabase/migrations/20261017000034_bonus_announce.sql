-- A new rider bonus is announced to every rider who can earn it (approved, our own fleet, at its store), so it shows
-- in the rider app's Updates (and as a push) before it starts, instead of on the home screen.

create function public._announce_incentive() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare
  span text := format('%s to %s', to_char(_ist(new.starts_at), 'DD Mon, HH24:MI'),
                      to_char(_ist(new.ends_at), case when _ist(new.ends_at)::date = _ist(new.starts_at)::date
                                                      then 'HH24:MI' else 'DD Mon, HH24:MI' end));
begin
  perform _notify(rp.user_id, 'incentive_new', format('New bonus: %s', new.name),
                  case when new.kind = 'target'
                       then format('%s when you finish %s deliveries, %s.', _rs(new.amount), new.target_orders, span)
                       else format('+%s on every delivery, %s.', _rs(new.amount), span) end,
                  jsonb_build_object('incentive_id', new.id))
  from rider_profiles rp
  where rp.kyc_status = 'approved' and rp.fleet = 'own' and (new.store_id is null or rp.home_store_id = new.store_id);
  return null;
end $$;

create trigger rider_incentive_announce after insert on public.rider_incentives
for each row when (new.is_active) execute function public._announce_incentive();

select public._apply_grants();
