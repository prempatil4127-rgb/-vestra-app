-- Trends page and "swipe to discover".

-- The shop's own cards for these products, in the order given (browse sorts by stock and newness).
create function public._cards(p_store uuid, p_ids uuid[]) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(c order by array_position(p_ids, (c->>'id')::uuid)), '[]')
  from jsonb_array_elements(browse(p_store, p_ids := p_ids, p_limit := 100)) c
$$;

create table public.discover_swipes (
  user_id uuid not null references public.profiles (id) on delete cascade,
  product_id uuid not null references public.products (id) on delete cascade,
  liked boolean not null,
  created_at timestamptz not null default now(),
  primary key (user_id, product_id)
);
create index discover_swipes_recent_idx on public.discover_swipes (created_at desc) where liked;
alter table public.discover_swipes enable row level security;
create policy discover_swipes_own on public.discover_swipes for select using (user_id = _uid());

-- What's hot in the last 7 days: orders count most, then hearts and swipe-likes. Items with no activity yet follow,
-- newest first, so the page is never empty.
-- shortcut: scores every live product on each call; fine for a few thousand products, cache it hourly past that.
create function public.trending(p_store uuid, p_occasion text default null, p_limit int default 40) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with since as (select now() - interval '7 days' as t),
  score as (
    select k.product_id as id, 3 * count(distinct i.order_id) as n
    from order_items i join skus k on k.id = i.sku_id join orders o on o.id = i.order_id
    where o.created_at > (select t from since) and o.status <> 'cancelled' group by 1
    union all
    select product_id, count(*) from wishlists where created_at > (select t from since) group by 1
    union all
    select product_id, count(*) from discover_swipes where liked and created_at > (select t from since) group by 1
  ),
  ranked as (
    select p.id from products p left join score s on s.id = p.id
    where p.status = 'live' and (p_occasion is null or p_occasion = any (p.occasions))
    group by p.id, p.created_at
    order by coalesce(sum(s.n), 0) desc, p.created_at desc, p.id
    limit least(greatest(p_limit, 1), 100)
  )
  select _cards(p_store, (select coalesce(array_agg(id), '{}') from ranked))
$$;

-- The next cards to swipe: in stock here, not yet swiped or hearted, most like what this shopper liked first.
create function public.discover_deck(p_store uuid, p_limit int default 20) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with mine as (
    select p.category_id, p.occasions, s.liked from discover_swipes s join products p on p.id = s.product_id
    where s.user_id = _uid()
    union all
    select p.category_id, p.occasions, true from wishlists w join products p on p.id = w.product_id where w.user_id = _uid()
  ),
  pick as (
    select p.id from products p
    where p.status = 'live'
      and not exists (select 1 from discover_swipes s where s.user_id = _uid() and s.product_id = p.id)
      and not exists (select 1 from wishlists w where w.user_id = _uid() and w.product_id = p.id)
      and exists (select 1 from skus k join inventory v on v.sku_id = k.id and v.store_id = p_store
                  where k.product_id = p.id and k.is_active and v.on_hand - v.reserved > 0)
    order by (select coalesce(sum(case when m.liked then 2 else -2 end), 0) from mine m where m.category_id = p.category_id)
           + (select count(*) from mine m where m.liked and m.occasions && p.occasions) desc,
             md5(p.id::text || coalesce(_uid()::text, '')), p.id
    limit least(greatest(p_limit, 1), 50)
  )
  select _cards(p_store, (select coalesce(array_agg(id), '{}') from pick))
$$;

-- A right swipe also hearts the item; a left swipe only teaches the deck.
create function public.discover_swipe(p_product uuid, p_liked boolean) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not exists (select 1 from products where id = p_product and status = 'live') then
    perform _fail('PRODUCT_NOT_FOUND', 'This item isn''t available any more.');
  end if;
  insert into discover_swipes (user_id, product_id, liked) values (_uid(), p_product, p_liked)
  on conflict (user_id, product_id) do update set liked = excluded.liked, created_at = now();
  if p_liked then
    insert into wishlists (user_id, product_id) values (_uid(), p_product) on conflict do nothing;
  end if;
end $$;

-- Undo the last swipe on this item, and the heart it added.
create function public.discover_undo(p_product uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare s discover_swipes;
begin
  delete from discover_swipes where user_id = _uid() and product_id = p_product returning * into s;
  if s.liked then
    delete from wishlists where user_id = _uid() and product_id = p_product and created_at >= s.created_at;
  end if;
end $$;

select public._apply_grants();
