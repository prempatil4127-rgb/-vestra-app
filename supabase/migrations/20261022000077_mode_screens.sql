-- Vestra Picker: each mode is a screen you enter and stop. Stopping puts you in 'idle': no mode's work is offered
-- first (cash still is), and orders reach you only when nobody in picking mode is free.
-- Putaway starts from a scan of the box: a piece's barcode finds the shipment or putaway for that item, and a
-- return's order number or bag ID finds the return. Boxes have no code of their own yet.

alter table public.picker_shifts drop constraint picker_shifts_mode_check;
alter table public.picker_shifts add constraint picker_shifts_mode_check
  check (mode in ('idle', 'picking', 'putaway', 'shelf', 'inventory'));

create or replace function public.floor_set_mode(p_mode text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(_picker_roles());
begin
  if p_mode is null or p_mode not in ('idle', 'picking', 'putaway', 'shelf', 'inventory') then
    perform _fail('BAD_MODE', 'Pick picking, putaway, shelf check or inventory.');
  end if;
  update picker_shifts set mode = p_mode where picker_id = uid and ended_at is null;
  if not found then
    perform _fail('NOT_CLOCKED_IN', 'Go online first.');
  end if;
  return floor_me();
end $$;

-- Putaway: scan what's on the box and start the job it belongs to (one already in my hands first).
create function public.floor_putaway_scan(p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(_picker_roles()); sid uuid := my_store_id(); code text := upper(btrim(p_code)); task uuid;
begin
  perform _floor_tasks_sync(sid);
  select t.id into task from floor_tasks t
  where t.store_id = sid and (t.status = 'open' or (t.status = 'active' and t.assigned_to = uid)) and (
        (t.kind = 'return' and exists (select 1 from returns r join orders o on o.id = r.order_id
                                       where r.id = t.ref_id and code in (upper(o.order_no), o.bag_code)))
     or (t.kind = 'receiving' and exists (select 1 from inbound_items i join skus s on s.id = i.sku_id
                                          where i.shipment_id = t.ref_id and code in (s.barcode, upper(s.sku_code))))
     or (t.kind = 'putaway' and exists (select 1 from skus s where s.id = t.ref_id and code in (s.barcode, upper(s.sku_code)))))
  order by t.status = 'active' desc, array_position(array['return', 'receiving', 'putaway'], t.kind), t.created_at
  limit 1;
  if task is null then
    perform _fail('NO_BOX', 'Nothing waiting matches this code. Scan a piece in the box, or the order number.');
  end if;
  return floor_task_start(task);
end $$;

select public._apply_grants();
