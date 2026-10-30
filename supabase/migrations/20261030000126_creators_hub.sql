-- The creators hub: For you, Following and Saved. Shoppers save creator posts to watch later, and a post's views count
-- each phone once, so one person with two accounts on the same phone counts once.

create table public.look_saves (
  user_id uuid not null references public.profiles (id) on delete cascade,
  look_id uuid not null references public.looks (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, look_id)
);
alter table public.look_saves enable row level security;

alter table public.look_visits add column device text check (device ~ '^[A-Za-z0-9-]{8,64}$');

create function public.save_look(p_look uuid, p_save boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if not exists (select 1 from looks where id = p_look and is_active and creator_id is not null) then
    perform _fail('NOT_FOUND', 'This post isn''t on Vestra any more.');
  end if;
  if p_save then
    insert into look_saves (user_id, look_id) values (uid, p_look) on conflict do nothing;
  else
    delete from look_saves where user_id = uid and look_id = p_look;
  end if;
  return jsonb_build_object('saved', p_save);
end $$;

-- 20261030000122_creator_follows_pay_video.sql, plus the phone the post was opened on (a random id the app keeps).
drop function public.creator_look_opened(uuid);
create function public.creator_look_opened(p_look uuid, p_device text default null) returns void
language sql security definer set search_path = public, extensions as $$
  insert into look_visits (user_id, look_id, device)
  select _uid(), l.id, case when p_device ~ '^[A-Za-z0-9-]{8,64}$' then p_device end
  from looks l where l.id = p_look and l.creator_id is not null and l.creator_id <> _uid()
  on conflict (user_id, look_id) do update set opened_at = now(), device = coalesce(excluded.device, look_visits.device)
$$;

-- 20261030000125_creator_views_suggestions.sql, plus views per phone, saved, when it was posted, and p_only
-- ('following' or 'saved') for the hub's tabs.
drop function public._creator_looks(uuid);
create function public._creator_looks(p_creator uuid default null, p_only text default null) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', l.id, 'title', l.title, 'line', l.line, 'creator_photo', l.image, 'video', l.video, 'image', cover.file_path,
           'product_ids', live.ids, 'piece_times', live.times,
           'likes', (select count(*) from look_likes k where k.look_id = l.id),
           'views', (select count(distinct coalesce(v.device, v.user_id::text)) from look_visits v where v.look_id = l.id),
           'saved', exists (select 1 from look_saves s where s.look_id = l.id and s.user_id = auth.uid()),
           'created_at', l.created_at,
           'liked', exists (select 1 from look_likes k where k.look_id = l.id and k.user_id = auth.uid()),
           'creator', jsonb_build_object('id', c.user_id, 'handle', c.handle, 'following', l.following,
                                         'followers', (select count(*) from creator_follows f where f.creator_id = c.user_id)))
         order by l.following desc, l.created_at desc), '[]')
  from (select lk.*, exists (select 1 from creator_follows f where f.user_id = auth.uid() and f.creator_id = lk.creator_id) as following
        from looks lk join creators c on c.user_id = lk.creator_id and c.status = 'approved'
        where lk.is_active and (p_creator is null or lk.creator_id = p_creator)
          and (p_only is distinct from 'following'
               or exists (select 1 from creator_follows f where f.user_id = auth.uid() and f.creator_id = lk.creator_id))
          and (p_only is distinct from 'saved'
               or exists (select 1 from look_saves s where s.user_id = auth.uid() and s.look_id = lk.id))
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

-- 20261030000124_creator_likes_profile.sql, unchanged; recreated because _creator_looks was.
create or replace function public.creator_feed() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select _creator_looks()
$$;

create or replace function public.creator_profile(p_creator uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
           'id', c.user_id, 'handle', c.handle, 'city', c.city, 'about', c.about, 'niches', c.niches,
           'followers', (select count(*) from creator_follows f where f.creator_id = c.user_id),
           'following', exists (select 1 from creator_follows f where f.creator_id = c.user_id and f.user_id = auth.uid()),
           'likes', (select count(*) from look_likes k join looks l on l.id = k.look_id where l.creator_id = c.user_id),
           'looks', _creator_looks(c.user_id))
  from creators c where c.user_id = p_creator and c.status = 'approved'
$$;

-- The hub's tabs: 'for_you' (everything, followed creators first), 'following' or 'saved'.
create function public.creator_tab(p_tab text) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select _creator_looks(null, nullif(p_tab, 'for_you'))
$$;

select public._apply_grants();
