-- More for Vestra creators: shoppers follow creators (followed creators' posts come first in Explore), creators earn
-- commission on pieces bought from their posts, and a post can carry a short video.
--
-- Commission: opening a creator's post remembers it for 7 days. A piece from that post bought in those 7 days earns
-- the creator a share (creator_commission_pct, 5% by default) of what the shopper kept. It's paid into the creator's
-- Vestra wallet when the order completes, after the return window, so returned pieces never earn.

create table public.creator_follows (
  user_id uuid not null references public.profiles (id) on delete cascade,
  creator_id uuid not null references public.creators (user_id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, creator_id),
  check (user_id <> creator_id)
);
create index creator_follows_creator_idx on public.creator_follows (creator_id);
alter table public.creator_follows enable row level security;

create table public.look_visits (
  user_id uuid not null references public.profiles (id) on delete cascade,
  look_id uuid not null references public.looks (id) on delete cascade,
  opened_at timestamptz not null default now(),
  primary key (user_id, look_id)
);
alter table public.look_visits enable row level security;

alter table public.looks add column video text;

alter table public.wallet_entries drop constraint wallet_entries_kind_check;
alter table public.wallet_entries add constraint wallet_entries_kind_check
  check (kind in ('gift_card', 'referral', 'order', 'refund', 'ops', 'creator'));

create function public._creator_pct() returns numeric language sql stable as $$
  select coalesce(_cfg('creator_commission_pct')::numeric, 5)
$$;

create function public.creator_follow(p_creator uuid, p_follow boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if not exists (select 1 from creators where user_id = p_creator and status = 'approved') then
    perform _fail('NOT_FOUND', 'This creator isn''t on Vestra any more.');
  end if;
  if p_creator = uid then
    perform _fail('OWN_PROFILE', 'That''s you.');
  end if;
  if p_follow then
    insert into creator_follows (user_id, creator_id) values (uid, p_creator) on conflict do nothing;
  else
    delete from creator_follows where user_id = uid and creator_id = p_creator;
  end if;
  return jsonb_build_object('following', p_follow,
                            'followers', (select count(*) from creator_follows where creator_id = p_creator));
end $$;

-- The look page calls this when a shopper opens a creator's post; it starts (or restarts) the 7 days.
create function public.creator_look_opened(p_look uuid) returns void
language sql security definer set search_path = public, extensions as $$
  insert into look_visits (user_id, look_id)
  select _uid(), l.id from looks l where l.id = p_look and l.creator_id is not null and l.creator_id <> _uid()
  on conflict (user_id, look_id) do update set opened_at = now()
$$;

-- When an order completes, each kept piece that came from a creator's post opened in the 7 days before the order
-- earns that creator commission. A piece in two opened posts goes to the one opened last.
create function public._creator_commission() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare r record;
begin
  if new.status <> 'completed' or old.status = 'completed' then
    return new;
  end if;
  for r in
    select c.user_id, floor(sum(oi.unit_price * (oi.qty - oi.returned_qty)) * _creator_pct() / 100)::bigint as amount
    from order_items oi
    join skus s on s.id = oi.sku_id
    cross join lateral (
      select l.creator_id from look_visits v join looks l on l.id = v.look_id
      where v.user_id = new.customer_id and s.product_id = any (l.product_ids)
        and v.opened_at between new.created_at - interval '7 days' and new.created_at
      order by v.opened_at desc limit 1) src
    join creators c on c.user_id = src.creator_id and c.status = 'approved' and c.user_id <> new.customer_id
    where oi.order_id = new.id and oi.qty > oi.returned_qty
    group by c.user_id
  loop
    continue when r.amount <= 0;
    perform _wallet_add(r.user_id, r.amount, 'creator', 'Commission on a sale from your post', new.id);
    perform _notify(r.user_id, 'creator_commission', 'You earned ' || _rs(r.amount),
                    'Someone bought pieces from your post. The money is in your Vestra wallet.', '{}');
  end loop;
  return new;
end $$;

create trigger orders_creator_commission after update of status on public.orders
for each row execute function public._creator_commission();

-- 20261030000120_creators.sql, plus followers, earnings and the commission rate.
create or replace function public.my_creator() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select to_jsonb(c) || jsonb_build_object('looks', (
           select coalesce(jsonb_agg(to_jsonb(l) || jsonb_build_object('products', (
                    select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title) order by x.n), '[]')
                    from unnest(l.product_ids) with ordinality x(id, n) join products p on p.id = x.id))
                  order by l.created_at desc), '[]')
           from looks l where l.creator_id = c.user_id),
         'followers', (select count(*) from creator_follows f where f.creator_id = c.user_id),
         'earned', (select coalesce(sum(amount), 0) from wallet_entries w where w.user_id = c.user_id and w.kind = 'creator'),
         'sales', (select count(*) from wallet_entries w where w.user_id = c.user_id and w.kind = 'creator'),
         'commission_pct', _creator_pct())
  from creators c where c.user_id = auth.uid()
$$;

-- 20261030000120_creators.sql, plus an optional video from the creator's own folder.
create or replace function public.creator_save_look(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  ids uuid[] := coalesce(array(select (jsonb_array_elements_text(p -> 'product_ids'))::uuid), '{}');
  photo text := nullif(trim(p ->> 'image'), '');
  clip text := nullif(trim(p ->> 'video'), '');
begin
  if not exists (select 1 from creators where user_id = uid and status = 'approved') then
    perform _fail('NOT_CREATOR', 'Only approved Vestra creators can post.');
  end if;
  if photo is not null and photo not like uid::text || '/%' then
    perform _fail('BAD_PHOTO', 'Upload the photo from this phone.');
  end if;
  if clip is not null and (clip not like uid::text || '/%' or clip not like '%.mp4') then
    perform _fail('BAD_VIDEO', 'Upload the video from this phone.');
  end if;
  if (select count(*) from products where id = any (ids) and status = 'live') <> cardinality(ids) then
    perform _fail('PRODUCT_NOT_FOUND', 'One of the pieces isn''t on sale any more.');
  end if;
  if p ->> 'id' is null then
    insert into looks (title, line, image, video, product_ids, creator_id)
    values (trim(p ->> 'title'), nullif(trim(p ->> 'line'), ''), photo, clip, ids, uid);
  else
    update looks set title = trim(p ->> 'title'), line = nullif(trim(p ->> 'line'), ''), image = photo, video = clip,
                     product_ids = ids
    where id = (p ->> 'id')::uuid and creator_id = uid;
    if not found then perform _fail('LOOK_NOT_FOUND', 'That post isn''t yours.'); end if;
  end if;
  return my_creator();
exception when check_violation or not_null_violation then
  perform _fail('BAD_VALUE', 'A post needs a name of 3 to 40 characters and 2 to 8 pieces.');
end $$;

-- 20261030000120_creators.sql: posts from creators the shopper follows come first; each post says the creator's id,
-- followers and whether the shopper follows them, and carries its video.
create or replace function public.creator_feed() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', l.id, 'title', l.title, 'line', l.line, 'creator_photo', l.image, 'video', l.video, 'image', cover.file_path,
           'product_ids', live.ids,
           'creator', jsonb_build_object('id', c.user_id, 'handle', c.handle, 'following', l.following,
                                         'followers', (select count(*) from creator_follows f where f.creator_id = c.user_id)))
         order by l.following desc, l.created_at desc), '[]')
  from (select lk.*, exists (select 1 from creator_follows f where f.user_id = auth.uid() and f.creator_id = lk.creator_id) as following
        from looks lk join creators c on c.user_id = lk.creator_id and c.status = 'approved'
        where lk.is_active
        order by following desc, lk.created_at desc limit 30) l
  join creators c on c.user_id = l.creator_id
  cross join lateral (
    select array_agg(p.id order by x.n) as ids
    from unnest(l.product_ids) with ordinality x(id, n)
    join products p on p.id = x.id and p.status = 'live'
    join brands b on b.id = p.brand_id and b.status = 'approved') live
  left join lateral (
    select i.file_path from product_images i where i.product_id = live.ids[1] order by i.sort limit 1) cover on true
  where cardinality(live.ids) >= 2
$$;

select public._apply_grants();
