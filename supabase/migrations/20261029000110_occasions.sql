-- Occasions on the customer home: what shoppers are dressing for. Ops edit them in Console.
-- Each one opens the live products tagged with its tag. A dated one (a festival) shows only between its dates, ahead of
-- the rest. With no photo of its own, an occasion uses the newest photo of a product it opens.

create table public.occasions (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(btrim(title)) between 3 and 40),
  line text check (char_length(line) <= 80),
  tag text not null check (tag ~ '^[a-z][a-z0-9-]{1,29}$'),
  image text,
  starts_on date,
  ends_on date check (ends_on >= starts_on),
  sort int not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.occasions enable row level security;
create trigger set_updated_at before update on public.occasions for each row execute function public.set_updated_at();
create trigger audit after insert or update or delete on public.occasions for each row execute function public.audit_row();

insert into public.occasions (title, line, tag, starts_on, ends_on, sort) values
  ('Diwali nights', 'Lights, family, a little sparkle.', 'festive', date '2026-10-20', date '2026-11-10', 0),
  ('Party tonight', 'Out after dark? Start here.', 'party', null, null, 10),
  ('Festive', 'For pujas and family dinners.', 'festive', null, null, 20),
  ('Haldi & mehendi', 'Bright colours you can dance in.', 'haldi', null, null, 30),
  ('Date night', 'Dressed up, not trying too hard.', 'date', null, null, 40),
  ('Work', 'Easy to wear, Monday to Friday.', 'work', null, null, 50),
  ('College', 'Comfy enough for an 8 am class.', 'college', null, null, 60),
  ('Brunch', 'Light, bright and weekend ready.', 'brunch', null, null, 70);

create function public.ops_occasions() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(to_jsonb(o) order by o.is_active desc, o.sort, o.created_at), '[]') from occasions o);
end $$;

create function public.ops_save_occasion(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  insert into occasions (id, title, line, tag, image, starts_on, ends_on, sort, is_active)
  values (coalesce((p ->> 'id')::uuid, gen_random_uuid()), trim(p ->> 'title'), nullif(trim(p ->> 'line'), ''),
          lower(trim(p ->> 'tag')), nullif(trim(p ->> 'image'), ''), (nullif(p ->> 'starts_on', ''))::date,
          (nullif(p ->> 'ends_on', ''))::date, coalesce((p ->> 'sort')::int, 0), coalesce((p ->> 'is_active')::boolean, true))
  on conflict (id) do update set title = excluded.title, line = excluded.line, tag = excluded.tag, image = excluded.image,
    starts_on = excluded.starts_on, ends_on = excluded.ends_on, sort = excluded.sort, is_active = excluded.is_active;
  return ops_occasions();
exception when check_violation or not_null_violation then
  perform _fail('BAD_VALUE', 'Titles are 3 to 40 characters, tags are one lowercase word like haldi, and the end date can''t be before the start.');
end $$;

-- Copied from 20261024000085_home_rails.sql; adds the occasions shoppers can dress for today.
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
                    and exists (select 1 from products p where p.status = 'live' and o.tag = any (p.occasions))));
end $$;

select public._apply_grants();
