-- Creator videos like Myntra's Glamstream: each post says how many people watched it, and after the last video the
-- player suggests creators to follow.

-- 20261030000124_creator_likes_profile.sql, plus views: how many shoppers opened the post.
create or replace function public._creator_looks(p_creator uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', l.id, 'title', l.title, 'line', l.line, 'creator_photo', l.image, 'video', l.video, 'image', cover.file_path,
           'product_ids', live.ids, 'piece_times', live.times,
           'likes', (select count(*) from look_likes k where k.look_id = l.id),
           'views', (select count(*) from look_visits v where v.look_id = l.id),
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

-- Approved creators with live posts whom the shopper doesn't follow yet, most followed first.
create function public.creators_to_follow() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(x.card order by x.followers desc, x.handle), '[]')
  from (select c.handle, n.followers,
               jsonb_build_object('id', c.user_id, 'handle', c.handle, 'followers', n.followers, 'following', false,
                                  'posts', n.posts, 'creator_photo', n.photo) as card
        from creators c
        cross join lateral (
          select (select count(*) from creator_follows f where f.creator_id = c.user_id) as followers,
                 count(*) as posts,
                 (array_agg(l.image order by l.created_at desc) filter (where l.image is not null))[1] as photo
          from looks l where l.creator_id = c.user_id and l.is_active) n
        where c.status = 'approved' and n.posts > 0 and c.user_id <> auth.uid()
          and not exists (select 1 from creator_follows f where f.creator_id = c.user_id and f.user_id = auth.uid())
        order by n.followers desc, c.handle limit 10) x
$$;

select public._apply_grants();
