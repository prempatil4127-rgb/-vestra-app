-- Creator videos, part three: shoppers like posts, open a creator's profile (followers, likes, all their posts), and
-- while a video plays each piece pops up at its moment. The creator can set the second each piece shows; without it
-- the pieces are spread evenly over the video.

create table public.look_likes (
  user_id uuid not null references public.profiles (id) on delete cascade,
  look_id uuid not null references public.looks (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, look_id)
);
create index look_likes_look_idx on public.look_likes (look_id);
alter table public.look_likes enable row level security;

alter table public.looks add column piece_times int[]
  check (piece_times is null or (cardinality(piece_times) = cardinality(product_ids) and 0 <= all (piece_times)
                                 and 600 >= all (piece_times)));

create function public.like_look(p_look uuid, p_like boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if not exists (select 1 from looks where id = p_look and is_active and creator_id is not null) then
    perform _fail('NOT_FOUND', 'This post isn''t on Vestra any more.');
  end if;
  if p_like then
    insert into look_likes (user_id, look_id) values (uid, p_look) on conflict do nothing;
  else
    delete from look_likes where user_id = uid and look_id = p_look;
  end if;
  return jsonb_build_object('liked', p_like, 'likes', (select count(*) from look_likes where look_id = p_look));
end $$;

-- Approved creators' live posts as cards, newest first after the shopper's followed creators; one creator's only
-- when p_creator is given. Each card says its likes and whether the shopper liked it, and when each piece shows.
create function public._creator_looks(p_creator uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', l.id, 'title', l.title, 'line', l.line, 'creator_photo', l.image, 'video', l.video, 'image', cover.file_path,
           'product_ids', live.ids, 'piece_times', live.times,
           'likes', (select count(*) from look_likes k where k.look_id = l.id),
           'liked', exists (select 1 from look_likes k where k.look_id = l.id and k.user_id = auth.uid()),
           'creator', jsonb_build_object('id', c.user_id, 'handle', c.handle, 'following', l.following,
                                         'followers', (select count(*) from creator_follows f where f.creator_id = c.user_id)))
         order by l.following desc, l.created_at desc), '[]')
  from (select lk.*, exists (select 1 from creator_follows f where f.user_id = auth.uid() and f.creator_id = lk.creator_id) as following
        from looks lk join creators c on c.user_id = lk.creator_id and c.status = 'approved'
        where lk.is_active and (p_creator is null or lk.creator_id = p_creator)
        order by following desc, lk.created_at desc limit 30) l
  join creators c on c.user_id = l.creator_id
  cross join lateral (
    select array_agg(p.id order by x.n) as ids, array_agg(l.piece_times[x.n] order by x.n) as times
    from unnest(l.product_ids) with ordinality x(id, n)
    join products p on p.id = x.id and p.status = 'live'
    join brands b on b.id = p.brand_id and b.status = 'approved') live
  left join lateral (
    select i.file_path from product_images i where i.product_id = live.ids[1] order by i.sort limit 1) cover on true
  where cardinality(live.ids) >= 2
$$;

-- 20261030000122_creator_follows_pay_video.sql, now from _creator_looks.
create or replace function public.creator_feed() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select _creator_looks(null)
$$;

create function public.creator_profile(p_creator uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
           'id', c.user_id, 'handle', c.handle, 'city', c.city, 'about', c.about, 'niches', c.niches,
           'followers', (select count(*) from creator_follows f where f.creator_id = c.user_id),
           'following', exists (select 1 from creator_follows f where f.creator_id = c.user_id and f.user_id = auth.uid()),
           'likes', (select count(*) from look_likes k join looks l on l.id = k.look_id where l.creator_id = c.user_id),
           'looks', _creator_looks(c.user_id))
  from creators c where c.user_id = p_creator and c.status = 'approved'
$$;

-- 20261030000122_creator_follows_pay_video.sql, plus the second each piece shows in the video.
create or replace function public.creator_save_look(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  ids uuid[] := coalesce(array(select (jsonb_array_elements_text(p -> 'product_ids'))::uuid), '{}');
  times int[] := case when jsonb_typeof(p -> 'piece_times') = 'array'
                      then array(select (jsonb_array_elements_text(p -> 'piece_times'))::int) end;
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
  if clip is null then
    times := null;
  end if;
  if p ->> 'id' is null then
    insert into looks (title, line, image, video, product_ids, piece_times, creator_id)
    values (trim(p ->> 'title'), nullif(trim(p ->> 'line'), ''), photo, clip, ids, times, uid);
  else
    update looks set title = trim(p ->> 'title'), line = nullif(trim(p ->> 'line'), ''), image = photo, video = clip,
                     product_ids = ids, piece_times = times
    where id = (p ->> 'id')::uuid and creator_id = uid;
    if not found then perform _fail('LOOK_NOT_FOUND', 'That post isn''t yours.'); end if;
  end if;
  return my_creator();
exception when check_violation or not_null_violation then
  perform _fail('BAD_VALUE', 'A post needs a name of 3 to 40 characters and 2 to 8 pieces, each shown within 10 minutes.');
end $$;

select public._apply_grants();
