-- Vestra Picker: excess requests, finished.
--   The store manager and assistant store manager get a push the moment a picker asks to add extra pieces.
--   Extra pieces are a gain, so no ticket (which charges someone for damage) can be raised on one.
--   The old route (an extra piece put the bin on the shelf-check list) is gone: the picker asks the manager instead.

create or replace function public.floor_excess_request(p_sku uuid, p_shelf text, p_qty int, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sid uuid := my_store_id();
  loc uuid := _shelf_id(sid, p_shelf);
  here int;
  vid uuid;
  vcode text;
begin
  if loc is null or (select kind from store_locations where id = loc) <> 'shelf' then
    perform _fail('SHELF_NOT_FOUND', 'Scan the shelf the extra pieces are on.');
  end if;
  if not exists (select 1 from skus where id = p_sku) then
    perform _fail('SKU_NOT_FOUND', 'Unknown item.');
  end if;
  if p_qty is null or p_qty <= 0 or p_qty > 50 then
    perform _fail('BAD_QTY', 'Enter 1 to 50 pieces.');
  end if;
  here := coalesce((select qty from shelf_stock where location_id = loc and sku_id = p_sku), 0);
  insert into variances (code, store_id, source, location_id, raised_by, note)
  values (_store_number(sid, 'VAR'), sid, 'shelf_excess', loc, uid, nullif(btrim(p_note), ''))
  returning id, code into vid, vcode;
  insert into variance_lines (variance_id, sku_id, expected, counted, unit_price, unit_cost)
  select vid, s.id, here, here + p_qty, s.price, round(s.price * (1 - b.commission_pct / 100))
  from skus s join products p on p.id = s.product_id join brands b on b.id = p.brand_id where s.id = p_sku;
  perform _variance_totals(vid);
  insert into variance_events (variance_id, kind, by_user, note) values (vid, 'raised', uid, nullif(btrim(p_note), ''));
  perform _notify(p.id, 'excess_request', format('Extra on %s waiting for you', upper(btrim(p_shelf))),
                  format('%s found %s × %s. Approve or decline %s on the Variance page.',
                         (select full_name from profiles where id = uid), p_qty,
                         (select format('%s %s', pr.title, s.size) from skus s join products pr on pr.id = s.product_id
                          where s.id = p_sku), vcode),
                  jsonb_build_object('variance_id', vid, 'code', vcode))
  from profiles p where p.store_id = sid and p.role in ('store_manager', 'assistant_store_manager') and p.id <> uid;
  return jsonb_build_object('id', vid, 'code', vcode);
end $$;

create or replace function public._variance_json(p_variance uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  sid uuid;
  v variances;
begin
  select * into v from variances where id = p_variance;
  sid := v.store_id;
  if v.id is null then
    perform _fail('VARIANCE_NOT_FOUND', 'This variance isn''t one of your store''s.');
  end if;
  return to_jsonb(v) || jsonb_build_object(
    'store', (select jsonb_build_object('id', id, 'code', code, 'name', name) from stores where id = v.store_id),
    'shelf', (select code from store_locations where id = v.location_id),
    'count_code', (select code from count_tasks where id = v.count_task_id),
    'lines', (select coalesce(jsonb_agg(jsonb_build_object(
                'sku_id', s.id, 'title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                'sku_code', s.sku_code, 'image', (select file_path from product_images where product_id = p.id order by sort limit 1),
                'category_slug', (select slug from categories where id = p.category_id),
                'expected', l.expected, 'counted', l.counted, 'change', l.change, 'unit_price', l.unit_price)
              order by l.change = 0, p.title, s.size), '[]')
              from variance_lines l join skus s on s.id = l.sku_id join products p on p.id = s.product_id
              where l.variance_id = v.id),
    'events', (select coalesce(jsonb_agg(jsonb_build_object(
                 'kind', e.kind, 'note', e.note, 'at', e.created_at,
                 'by', (select full_name from profiles where id = e.by_user)) order by e.id), '[]')
               from variance_events e where e.variance_id = v.id),
    'tickets', (select coalesce(jsonb_agg(_store_ticket_json(t.id) order by t.created_at), '[]') from store_tickets t where t.variance_id = v.id),
    'can_raise_ticket', (v.status <> 'pending' or v.source = 'missing_at_pick') and v.source <> 'shelf_excess');
end $$;

drop function public.floor_report_excess(uuid, text, int, text);

select public._apply_grants();
