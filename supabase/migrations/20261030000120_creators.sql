-- Vestra influencers. A shopper applies from the You tab (Instagram handle, followers, what they post about); Ops
-- approve or reject in Console. An approved creator posts looks: their own photo and 2 to 8 pieces to shop. Creator
-- looks show in Explore under "Styled by creators"; the home's "Shop the look" stays Ops-made. Rejecting a creator
-- later hides their posts; Ops can also switch any single post off.

create table public.creators (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  handle text not null check (handle ~ '^[A-Za-z0-9._]{1,30}$'),
  followers text not null check (followers in ('under_10k', '10k_100k', 'over_100k')),
  niches text[] not null check (cardinality(niches) between 1 and 3 and niches <@ array['fashion', 'beauty', 'home']),
  city text check (char_length(city) <= 40),
  about text check (char_length(about) <= 300),
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  review_note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index creators_handle on public.creators (lower(handle));
alter table public.creators enable row level security;
create trigger set_updated_at before update on public.creators for each row execute function public.set_updated_at();
create trigger audit after insert or update or delete on public.creators for each row execute function public.audit_row();

alter table public.looks add column creator_id uuid references public.creators (user_id) on delete cascade;

create function public.my_creator() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select to_jsonb(c) || jsonb_build_object('looks', (
           select coalesce(jsonb_agg(to_jsonb(l) || jsonb_build_object('products', (
                    select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title) order by x.n), '[]')
                    from unnest(l.product_ids) with ordinality x(id, n) join products p on p.id = x.id))
                  order by l.created_at desc), '[]')
           from looks l where l.creator_id = c.user_id))
  from creators c where c.user_id = auth.uid()
$$;

create function public.creator_apply(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if exists (select 1 from creators where user_id = uid and status = 'approved') then
    perform _fail('ALREADY_CREATOR', 'You''re already a Vestra creator.');
  end if;
  insert into creators (user_id, handle, followers, niches, city, about)
  values (uid, ltrim(trim(p ->> 'handle'), '@'), p ->> 'followers',
          coalesce(array(select jsonb_array_elements_text(p -> 'niches')), '{}'),
          nullif(trim(p ->> 'city'), ''), nullif(trim(p ->> 'about'), ''))
  on conflict (user_id) do update set handle = excluded.handle, followers = excluded.followers, niches = excluded.niches,
    city = excluded.city, about = excluded.about, status = 'pending', review_note = null;
  return my_creator();
exception
  when unique_violation then perform _fail('HANDLE_TAKEN', 'That Instagram handle is already with another account.');
  when check_violation or not_null_violation then
    perform _fail('BAD_VALUE', 'Add your Instagram handle (letters, numbers, . and _), your followers and what you post about.');
end $$;

-- An approved creator's own look: their photo (in their folder of the creators bucket) and 2 to 8 pieces.
create function public.creator_save_look(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  ids uuid[] := coalesce(array(select (jsonb_array_elements_text(p -> 'product_ids'))::uuid), '{}');
  photo text := nullif(trim(p ->> 'image'), '');
begin
  if not exists (select 1 from creators where user_id = uid and status = 'approved') then
    perform _fail('NOT_CREATOR', 'Only approved Vestra creators can post.');
  end if;
  if photo is not null and photo not like uid::text || '/%' then
    perform _fail('BAD_PHOTO', 'Upload the photo from this phone.');
  end if;
  if (select count(*) from products where id = any (ids) and status = 'live') <> cardinality(ids) then
    perform _fail('PRODUCT_NOT_FOUND', 'One of the pieces isn''t on sale any more.');
  end if;
  if p ->> 'id' is null then
    insert into looks (title, line, image, product_ids, creator_id)
    values (trim(p ->> 'title'), nullif(trim(p ->> 'line'), ''), photo, ids, uid);
  else
    update looks set title = trim(p ->> 'title'), line = nullif(trim(p ->> 'line'), ''), image = photo, product_ids = ids
    where id = (p ->> 'id')::uuid and creator_id = uid;
    if not found then perform _fail('LOOK_NOT_FOUND', 'That post isn''t yours.'); end if;
  end if;
  return my_creator();
exception when check_violation or not_null_violation then
  perform _fail('BAD_VALUE', 'A post needs a name of 3 to 40 characters and 2 to 8 pieces.');
end $$;

create function public.creator_delete_look(p_look uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  delete from looks where id = p_look and creator_id = _uid();
  return my_creator();
end $$;

-- Explore's "Styled by creators": approved creators' live posts, newest first.
create function public.creator_feed() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', l.id, 'title', l.title, 'line', l.line, 'creator_photo', l.image, 'image', cover.file_path,
           'product_ids', live.ids, 'creator', jsonb_build_object('handle', c.handle))
         order by l.created_at desc), '[]')
  from (select * from looks where creator_id is not null and is_active order by created_at desc limit 30) l
  join creators c on c.user_id = l.creator_id and c.status = 'approved'
  cross join lateral (
    select array_agg(p.id order by x.n) as ids
    from unnest(l.product_ids) with ordinality x(id, n)
    join products p on p.id = x.id and p.status = 'live'
    join brands b on b.id = p.brand_id and b.status = 'approved') live
  left join lateral (
    select i.file_path from product_images i where i.product_id = live.ids[1] order by i.sort limit 1) cover on true
  where cardinality(live.ids) >= 2
$$;

create function public.ops_creators() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(to_jsonb(c) || jsonb_build_object('name', pr.full_name, 'phone', pr.phone,
            'posts', (select count(*) from looks l where l.creator_id = c.user_id))
          order by c.status = 'pending' desc, c.created_at desc), '[]')
          from creators c join profiles pr on pr.id = c.user_id);
end $$;

create function public.ops_review_creator(p_user uuid, p_approve boolean, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if not p_approve and coalesce(trim(p_note), '') = '' then
    perform _fail('NOTE_REQUIRED', 'Say why, so they can fix it and apply again.');
  end if;
  update creators set status = case when p_approve then 'approved' else 'rejected' end, review_note = nullif(trim(p_note), '')
  where user_id = p_user;
  if not found then perform _fail('NOT_FOUND', 'No application from this person.'); end if;
  perform _notify(p_user, 'creator_review',
                  case when p_approve then 'You''re a Vestra creator' else 'About your creator application' end,
                  case when p_approve then 'Post your first look from the You tab.' else trim(p_note) end);
  return ops_creators();
end $$;

-- 20261030000118_looks.sql; the home's "Shop the look" shows only Ops-made looks.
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
              where l.is_active and l.creator_id is null and cardinality(live.ids) >= 2));
end $$;

select public._apply_grants();
