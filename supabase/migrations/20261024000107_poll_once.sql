-- Asking friends twice about the same collection (a double tap, or two phones) gives back the open poll instead of
-- making a second one. The collection row is locked so two calls at once can't both make one.

create or replace function public.poll_create(p_collection uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare c collections := _my_collection(p_collection); ids uuid[]; v_code text;
begin
  perform 1 from collections where id = c.id for update;
  select array_agg(product_id order by added_at desc) into ids from collection_items where collection_id = c.id;
  if coalesce(cardinality(ids), 0) = 0 then
    perform _fail('POLL_EMPTY', 'Add pieces to this collection first.');
  end if;
  select code into v_code from polls
   where owner_id = c.user_id and title = c.name and product_ids = ids[1:20] and closes_at > now()
   order by created_at desc limit 1;
  if v_code is not null then
    return poll_view(v_code);
  end if;
  if (select count(*) from polls where owner_id = c.user_id and closes_at > now()) >= 20 then
    perform _fail('TOO_MANY_POLLS', 'You have 20 polls open. Try again when one closes.');
  end if;
  loop
    -- Six letters and digits without look-alikes (no 0/O, 1/I).
    v_code := (select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + (get_byte(b, i) % 32), 1), '')
             from (select decode(md5(gen_random_uuid()::text), 'hex') as b) r, generate_series(0, 5) i);
    exit when not exists (select 1 from polls where code = v_code);
  end loop;
  insert into polls (code, owner_id, title, product_ids) values (v_code, c.user_id, c.name, ids[1:20]);
  return poll_view(v_code);
end $$;

select public._apply_grants();
