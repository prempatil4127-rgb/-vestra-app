-- Storefront: the Home decor section, category pictures, offer banners, coupons customers can see,
-- complaint types and refunds. Ops run all of it from the console.

alter table public.categories add column image text;
alter table public.coupons add column title text check (char_length(title) <= 80),
                           add column is_public boolean not null default true;
alter table public.support_tickets add column kind text not null default 'other'
  check (kind in ('wrong_item', 'damaged', 'missing_item', 'late', 'rider', 'payment', 'other'));

-- Home banners. A banner opens a section or category (link = its slug) and can show a coupon code.
create table public.offers (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(title) between 3 and 60),
  subtitle text check (char_length(subtitle) <= 120),
  image text,
  colour text not null default '#D6246E' check (colour ~ '^#[0-9A-Fa-f]{6}$'),
  link text,
  coupon_code text references public.coupons (code) on delete set null,
  sort int not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.offers enable row level security;
create trigger set_updated_at before update on public.offers for each row execute function public.set_updated_at();
create trigger audit after insert or update or delete on public.offers for each row execute function public.audit_row();

insert into categories (name, slug, sort) values ('Home decor', 'home', 4) on conflict (slug) do nothing;
insert into categories (parent_id, name, slug, sort)
select p.id, c.name, c.slug, c.sort
from (values ('home', 'Cushions & throws', 'home-furnishing', 1), ('home', 'Candles & fragrance', 'home-fragrance', 2),
             ('home', 'Vases & decor', 'home-accents', 3)) as c(parent, name, slug, sort)
join categories p on p.slug = c.parent
on conflict (slug) do nothing;

-- Catalog --------------------------------------------------------------------

-- A category's own picture, else the newest live product photo in it or its sub-categories.
create function public._category_image(p_category uuid) returns text
language sql stable security definer set search_path = public, extensions as $$
  select coalesce((select image from categories where id = p_category),
                  (select i.file_path from products p
                   join categories c on c.id = p.category_id
                   join lateral (select file_path from product_images where product_id = p.id order by sort limit 1) i on true
                   where p.status = 'live' and (c.id = p_category or c.parent_id = p_category)
                   order by p.created_at desc limit 1))
$$;

create or replace function public.categories_tree() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', c.id, 'name', c.name, 'slug', c.slug, 'sort', c.sort, 'image', _category_image(c.id), 'own_image', c.image,
    'children', (select coalesce(jsonb_agg(jsonb_build_object(
                   'id', k.id, 'name', k.name, 'slug', k.slug, 'sort', k.sort, 'image', _category_image(k.id),
                   'own_image', k.image) order by k.sort, k.name), '[]')
                 from categories k where k.parent_id = c.id)) order by c.sort, c.name), '[]')
  from categories c where c.parent_id is null
$$;

-- Everything the home screen needs besides products: banners, coupons this customer can still use, sections.
create function public.storefront() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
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
    'categories', categories_tree());
end $$;

-- Help and refunds -------------------------------------------------------------

drop function public.create_ticket(text, text, uuid);
create function public.create_ticket(p_subject text, p_message text, p_order uuid default null,
                                     p_kind text default 'other') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); t support_tickets;
begin
  if coalesce(trim(p_message), '') = '' then
    perform _fail('MESSAGE_REQUIRED', 'Write a message first.');
  end if;
  if p_order is not null and not exists (select 1 from orders where id = p_order and customer_id = uid) then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if p_order is null and coalesce(p_kind, 'other') not in ('payment', 'other') then
    perform _fail('ORDER_REQUIRED', 'Pick the order this is about.');
  end if;
  insert into support_tickets (user_id, order_id, kind, subject, messages)
  values (uid, p_order, coalesce(p_kind, 'other'), left(coalesce(nullif(trim(p_subject), ''), 'Help with my order'), 120),
          jsonb_build_array(jsonb_build_object('from', 'customer', 'text', left(trim(p_message), 2000), 'at', now())))
  returning * into t;
  return to_jsonb(t);
exception when check_violation then
  perform _fail('BAD_KIND', 'Pick what went wrong.');
end $$;

create or replace function public.my_tickets() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(to_jsonb(t) || jsonb_build_object('order_no', o.order_no) order by t.updated_at desc), '[]')
  from support_tickets t left join orders o on o.id = t.order_id where t.user_id = _uid()
$$;

create function public.my_refunds() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', r.id, 'order_id', o.id, 'order_no', o.order_no, 'amount', r.amount, 'status', r.status, 'reason', r.reason,
    'created_at', r.created_at, 'updated_at', r.updated_at) order by r.created_at desc), '[]')
  from refunds r join orders o on o.id = r.order_id where o.customer_id = _uid()
$$;

-- What can still go back to the customer: captured payments minus refunds that haven't failed.
create function public._refundable(p_order uuid) returns bigint
language sql stable security definer set search_path = public, extensions as $$
  select greatest((select coalesce(sum(amount), 0) from payments where order_id = p_order and status = 'captured')
                  - (select coalesce(sum(amount), 0) from refunds where order_id = p_order and status <> 'failed'), 0)
$$;

-- Console ----------------------------------------------------------------------

-- Refund for a complaint (or any order). Goes through the same approval rule as other refunds.
create function public.ops_refund_order(p_order uuid, p_amount bigint, p_reason text, p_ticket uuid default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); o orders; can bigint := _refundable(p_order); rid uuid;
begin
  select * into o from orders where id = p_order for update;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if can = 0 then
    perform _fail('NOTHING_TO_REFUND', 'Nothing paid on this order is left to refund.');
  end if;
  if coalesce(p_amount, 0) <= 0 or p_amount > can then
    perform _fail('BAD_AMOUNT', format('You can refund up to %s on this order.', _rs(can)));
  end if;
  if coalesce(trim(p_reason), '') = '' then
    perform _fail('REASON_REQUIRED', 'Add a reason for the refund.');
  end if;
  rid := _refund(o.id, p_amount, trim(p_reason));
  perform _notify(o.customer_id, 'refund_started', 'Refund started',
                  format('%s for %s. UPI refunds usually arrive within 2 hours.', _rs(p_amount), o.order_no),
                  jsonb_build_object('order_id', o.id));
  if p_ticket is not null then
    update support_tickets set status = 'resolved', assigned_to = coalesce(assigned_to, uid),
      messages = messages || jsonb_build_object('from', 'support', 'at', now(),
        'text', format('Sorry about this. We''ve started a refund of %s to your original payment method.', _rs(p_amount)))
    where id = p_ticket and order_id = o.id;
  end if;
  return jsonb_build_object('refund_id', rid, 'status', (select status from refunds where id = rid));
end $$;

create or replace function public.ops_tickets(p_status public.ticket_status default 'open') returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(to_jsonb(t) || jsonb_build_object(
            'phone', p.phone, 'name', p.full_name, 'order_no', o.order_no, 'order_status', o.status,
            'order_total', coalesce(o.final_total, o.total),
            'refundable', case when o.id is null then 0 else _refundable(o.id) end)
            order by t.updated_at), '[]')
          from support_tickets t join profiles p on p.id = t.user_id left join orders o on o.id = t.order_id
          where t.status = p_status);
end $$;

create function public.ops_offers() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(to_jsonb(o) order by o.is_active desc, o.sort, o.created_at), '[]') from offers o);
end $$;

create function public.ops_save_offer(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_link text := nullif(trim(p ->> 'link'), '');
  v_coupon text := nullif(upper(trim(p ->> 'coupon_code')), '');
begin
  perform _ops();
  if v_link is not null and not exists (select 1 from categories where slug = v_link) then
    perform _fail('BAD_LINK', 'Pick a section or category for the banner to open.');
  end if;
  if v_coupon is not null and not exists (select 1 from coupons where code = v_coupon) then
    perform _fail('BAD_COUPON', 'That coupon doesn''t exist. Create it first.');
  end if;
  insert into offers (id, title, subtitle, image, colour, link, coupon_code, sort, is_active)
  values (coalesce((p ->> 'id')::uuid, gen_random_uuid()), trim(p ->> 'title'), nullif(trim(p ->> 'subtitle'), ''),
          nullif(trim(p ->> 'image'), ''), coalesce(nullif(trim(p ->> 'colour'), ''), '#D6246E'), v_link, v_coupon,
          coalesce((p ->> 'sort')::int, 0), coalesce((p ->> 'is_active')::boolean, true))
  on conflict (id) do update set title = excluded.title, subtitle = excluded.subtitle, image = excluded.image,
    colour = excluded.colour, link = excluded.link, coupon_code = excluded.coupon_code, sort = excluded.sort,
    is_active = excluded.is_active;
  return ops_offers();
exception when check_violation or not_null_violation then
  perform _fail('BAD_VALUE', 'Titles are 3 to 60 characters and colours look like #D6246E.');
end $$;

create function public.ops_coupons() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(to_jsonb(c) || jsonb_build_object(
            'used', (select count(*) from orders where coupon_code = c.code and status <> 'cancelled'))
            order by c.is_active desc, c.created_at desc), '[]') from coupons c);
end $$;

create function public.ops_save_coupon(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  insert into coupons (code, title, kind, value, min_order, max_discount, uses_left, per_user_limit, valid_to,
                       is_active, is_public)
  values (upper(trim(p ->> 'code')), nullif(trim(p ->> 'title'), ''), (p ->> 'kind')::coupon_kind, (p ->> 'value')::bigint,
          coalesce((p ->> 'min_order')::bigint, 0), (p ->> 'max_discount')::bigint, (p ->> 'uses_left')::int,
          coalesce((p ->> 'per_user_limit')::int, 1), coalesce((p ->> 'valid_to')::timestamptz, now() + interval '30 days'),
          coalesce((p ->> 'is_active')::boolean, true), coalesce((p ->> 'is_public')::boolean, true))
  on conflict (code) do update set title = excluded.title, kind = excluded.kind, value = excluded.value,
    min_order = excluded.min_order, max_discount = excluded.max_discount, uses_left = excluded.uses_left,
    per_user_limit = excluded.per_user_limit, valid_to = excluded.valid_to, is_active = excluded.is_active,
    is_public = excluded.is_public;
  return ops_coupons();
exception when check_violation or not_null_violation or invalid_text_representation or invalid_datetime_format then
  perform _fail('BAD_VALUE', 'Codes are 3 to 20 capital letters or digits, the discount is above zero, '
                             'and percent coupons are 1 to 90%.');
end $$;

-- Adds a section (no parent) or a category inside one, or renames / re-pictures an existing one.
create function public.ops_save_category(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_name text := trim(p ->> 'name');
  v_parent text := nullif(trim(p ->> 'parent_slug'), '');
  parent uuid;
  cid uuid;
begin
  perform _ops();
  if char_length(coalesce(v_name, '')) not between 2 and 40 then
    perform _fail('BAD_NAME', 'Names are 2 to 40 characters.');
  end if;
  if p ->> 'id' is not null then
    update categories set name = v_name, image = nullif(trim(p ->> 'image'), ''), sort = coalesce((p ->> 'sort')::int, sort)
    where id = (p ->> 'id')::uuid returning id into cid;
    if cid is null then
      perform _fail('CATEGORY_NOT_FOUND', 'We couldn''t find that category.');
    end if;
  else
    if v_parent is not null then
      select id into parent from categories where slug = v_parent and parent_id is null;
      if parent is null then
        perform _fail('BAD_PARENT', 'Pick the section this category belongs to.');
      end if;
    end if;
    insert into categories (parent_id, name, slug, image, sort)
    values (parent, v_name,
            trim(both '-' from regexp_replace(lower(coalesce(v_parent || '-', '') || v_name), '[^a-z0-9]+', '-', 'g')),
            nullif(trim(p ->> 'image'), ''), coalesce((p ->> 'sort')::int, 99));
  end if;
  return categories_tree();
exception when unique_violation then
  perform _fail('DUPLICATE_CATEGORY', 'There''s already a category with this name here.');
end $$;

-- Product photos: storage paths in the brand's own folder, or https links. Locked like other details once in review.
create function public.brand_set_images(p_product uuid, p_images jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pr products;
begin
  select * into pr from products
  where id = p_product and (brand_id in (select my_brand_ids()) or is_ops()) and _uid() is not null;
  if pr.id is null then
    perform _fail('PRODUCT_NOT_FOUND', 'We couldn''t find that product.');
  end if;
  if pr.status not in ('draft', 'rejected') and not is_ops() then
    perform _fail('LOCKED', 'Photos of products in review or live are changed by Vestra. Message support.');
  end if;
  if jsonb_typeof(p_images) <> 'array' or jsonb_array_length(p_images) > 8
     or exists (select 1 from jsonb_array_elements_text(p_images) x where x !~ '^(https://|[A-Za-z0-9_-]+/)\S+$') then
    perform _fail('BAD_IMAGES', 'Add up to 8 photos.');
  end if;
  delete from product_images where product_id = pr.id;
  insert into product_images (product_id, file_path, sort)
  select pr.id, x.path, x.n - 1 from jsonb_array_elements_text(p_images) with ordinality as x(path, n);
  return (select coalesce(jsonb_agg(file_path order by sort), '[]') from product_images where product_id = pr.id);
end $$;

select public._apply_grants();
