-- Vestra Picker: counts on the floor show what the system expects on the shelf, so a picker scans towards a target
-- ("3 of 4") instead of guessing. Store Console's counts stay blind; a mismatch still goes to a second person's
-- recount and then a manager, so seeing the number can't settle a difference on its own.

create function public.floor_count_start(p_task uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb := store_count_start(p_task); loc uuid := (select location_id from count_tasks where id = p_task);
begin
  return r || jsonb_build_object('items', (
    select coalesce(jsonb_agg(i || jsonb_build_object('expected', coalesce(
             (select qty from shelf_stock where location_id = loc and sku_id = (i ->> 'sku_id')::uuid), 0))), '[]')
    from jsonb_array_elements(r -> 'items') i));
end $$;

select public._apply_grants();
