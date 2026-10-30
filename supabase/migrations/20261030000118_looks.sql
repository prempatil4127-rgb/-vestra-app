-- Shop the look: a styled photo and the pieces in it, all shoppable. Ops make looks in Console (2 to 8 pieces, in
-- order). The app shows a look only while at least two of its pieces are on sale.

create table public.looks (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(btrim(title)) between 3 and 40),
  line text check (char_length(line) <= 80),
  image text,
  product_ids uuid[] not null check (cardinality(product_ids) between 2 and 8),
  sort int not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.looks enable row level security;
create trigger set_updated_at before update on public.looks for each row execute function public.set_updated_at();
create trigger audit after insert or update or delete on public.looks for each row execute function public.audit_row();

create function public.ops_looks() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(to_jsonb(l) || jsonb_build_object('products', (
            select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'status', p.status) order by x.n), '[]')
            from unnest(l.product_ids) with ordinality x(id, n) join products p on p.id = x.id))
          order by l.is_active desc, l.sort, l.created_at), '[]') from looks l);
end $$;

create function public.ops_save_look(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  ids uuid[] := coalesce(array(select (jsonb_array_elements_text(p -> 'product_ids'))::uuid), '{}');
begin
  perform _ops();
  if (select count(*) from products where id = any (ids)) <> cardinality(ids) then
    perform _fail('PRODUCT_NOT_FOUND', 'One of the pieces isn''t in the catalogue any more.');
  end if;
  insert into looks (id, title, line, image, product_ids, sort, is_active)
  values (coalesce((p ->> 'id')::uuid, gen_random_uuid()), trim(p ->> 'title'), nullif(trim(p ->> 'line'), ''),
          nullif(trim(p ->> 'image'), ''), ids, coalesce((p ->> 'sort')::int, 0), coalesce((p ->> 'is_active')::boolean, true))
  on conflict (id) do update set title = excluded.title, line = excluded.line, image = excluded.image,
    product_ids = excluded.product_ids, sort = excluded.sort, is_active = excluded.is_active;
  return ops_looks();
exception when check_violation or not_null_violation then
  perform _fail('BAD_VALUE', 'A look needs a name of 3 to 40 characters and 2 to 8 pieces.');
end $$;

-- 20261029000110_occasions.sql, plus looks.
create or replace function public.storefront() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  return jsonb_build_object(
    'offers', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', id, 'title', title, 'subtitle', subtitle, 'image', image, 'colour', colour, 'link', link,
                 'coupon_code', coupon_code) order by sort, created_at), '[]')
               from offers where is_active),
    'coupons', (select coalesce(jsonb_agg(jsonb_build_object(
                  'code', c.code, 'title', c.title, 'kind', c.kind, 'value', c.value, 'min_order', c.min_order,
                  'max_discount', c.max_discount, 'valid_to', c.valid_to) order by c.min_order, c.code), '[]')
                from coupons c
                where c.is_public and c.is_active and now() between c.valid_from and c.valid_to
                  and (c.uses_left is null or c.uses_left > 0)
                  and (select count(*) from orders o where o.customer_id = uid and o.coupon_code = c.code
                       and o.status <> 'cancelled') < c.per_user_limit),
    'categories', _shop_tree(),
    'rails', (select coalesce(jsonb_agg(jsonb_build_object('brand_id', brand_id, 'brand', brand, 'title', title)
              order by sort nulls last, brand), '[]') from _rails() where is_active),
    -- Only occasions with something to show; festivals in season come first.
    'occasions', (select coalesce(jsonb_agg(jsonb_build_object(
                    'id', o.id, 'title', o.title, 'line', o.line, 'tag', o.tag, 'image', coalesce(o.image, cover.file_path),
                    'seasonal', o.starts_on is not null or o.ends_on is not null)
                  order by (o.starts_on is null and o.ends_on is null), o.sort, o.created_at), '[]')
                  from occasions o
                  left join lateral (
                    select i.file_path from products p join product_images i on i.product_id = p.id
                    where p.status = 'live' and o.tag = any (p.occasions)
                    order by p.created_at desc, i.sort limit 1) cover on true
                  where o.is_active and today between coalesce(o.starts_on, today) and coalesce(o.ends_on, today)
                    and exists (select 1 from products p where p.status = 'live' and o.tag = any (p.occasions))),
    -- Looks with at least two pieces on sale, in the order Ops set; without a photo, the first piece's photo.
    'looks', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', l.id, 'title', l.title, 'line', l.line, 'image', coalesce(l.image, cover.file_path),
                'product_ids', live.ids) order by l.sort, l.created_at), '[]')
              from looks l
              cross join lateral (
                select array_agg(p.id order by x.n) as ids
                from unnest(l.product_ids) with ordinality x(id, n)
                join products p on p.id = x.id and p.status = 'live'
                join brands b on b.id = p.brand_id and b.status = 'approved') live
              left join lateral (
                select i.file_path from product_images i where i.product_id = live.ids[1] order by i.sort limit 1) cover on true
              where l.is_active and cardinality(live.ids) >= 2));
end $$;

select public._apply_grants();
