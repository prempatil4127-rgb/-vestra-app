-- Outfit poll: a shopper asks friends to vote on the pieces in one of their collections. The poll gets a short code;
-- friends who use Vestra enter it, sign in, and give each piece a fire (+1) or a no (-1). The owner sees the tally.
-- The pieces are copied when the poll starts, so later changes to the collection don't change the poll.
-- Polls close after 48 hours.

create table public.polls (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  owner_id uuid not null references public.profiles (id) on delete cascade,
  title text not null,
  product_ids uuid[] not null,
  created_at timestamptz not null default now(),
  closes_at timestamptz not null default now() + interval '48 hours'
);
create index polls_owner_idx on public.polls (owner_id, created_at desc);
alter table public.polls enable row level security;

create table public.poll_votes (
  poll_id uuid not null references public.polls (id) on delete cascade,
  voter_id uuid not null references public.profiles (id) on delete cascade,
  product_id uuid not null,
  vote smallint not null check (vote in (-1, 1)),
  created_at timestamptz not null default now(),
  primary key (poll_id, voter_id, product_id)
);
alter table public.poll_votes enable row level security;

create function public.poll_create(p_collection uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare c collections := _my_collection(p_collection); ids uuid[]; v_code text;
begin
  select array_agg(product_id order by added_at desc) into ids from collection_items where collection_id = c.id;
  if coalesce(cardinality(ids), 0) = 0 then
    perform _fail('POLL_EMPTY', 'Add pieces to this collection first.');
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

-- The poll by its code: the pieces with their votes, and this shopper's own votes. Signed-in shoppers only.
create function public.poll_view(p_code text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare p polls; uid uuid := _uid();
begin
  select * into p from polls where code = upper(btrim(p_code));
  if p.id is null then
    perform _fail('POLL_NOT_FOUND', 'No poll with that code. Check it with your friend.');
  end if;
  return jsonb_build_object(
    'code', p.code, 'title', p.title, 'mine', p.owner_id = uid, 'open', p.closes_at > now(), 'closes_at', p.closes_at,
    'owner', coalesce(nullif(split_part(trim((select full_name from profiles where id = p.owner_id)), ' ', 1), ''), 'Your friend'),
    'voters', (select count(distinct voter_id) from poll_votes where poll_id = p.id),
    'items', (select coalesce(jsonb_agg(jsonb_build_object(
        'id', pr.id, 'title', pr.title, 'brand', b.name,
        'price', (select min(s.price) from skus s where s.product_id = pr.id and s.is_active),
        'image', (select file_path from product_images where product_id = pr.id order by sort limit 1),
        'up', (select count(*) from poll_votes v where v.poll_id = p.id and v.product_id = pr.id and v.vote = 1),
        'down', (select count(*) from poll_votes v where v.poll_id = p.id and v.product_id = pr.id and v.vote = -1),
        'my_vote', (select vote from poll_votes v where v.poll_id = p.id and v.product_id = pr.id and v.voter_id = uid))
        order by x.n), '[]')
      from unnest(p.product_ids) with ordinality as x(id, n)
      join products pr on pr.id = x.id join brands b on b.id = pr.brand_id));
end $$;

-- A fire (1) or a no (-1) on one piece; the same vote again takes it back. Not on your own poll.
create function public.poll_vote(p_code text, p_product uuid, p_vote int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare p polls; uid uuid := _uid();
begin
  select * into p from polls where code = upper(btrim(p_code));
  if p.id is null then
    perform _fail('POLL_NOT_FOUND', 'No poll with that code. Check it with your friend.');
  end if;
  if p.owner_id = uid then
    perform _fail('OWN_POLL', 'This is your poll. Share the code with friends to get their votes.');
  end if;
  if p.closes_at <= now() then
    perform _fail('POLL_CLOSED', 'This poll has closed.');
  end if;
  if p_vote not in (-1, 1) or not (p_product = any (p.product_ids)) then
    perform _fail('BAD_VOTE', 'Pick fire or no on one of these pieces.');
  end if;
  delete from poll_votes where poll_id = p.id and voter_id = uid and product_id = p_product and vote = p_vote;
  if not found then
    insert into poll_votes (poll_id, voter_id, product_id, vote) values (p.id, uid, p_product, p_vote)
    on conflict (poll_id, voter_id, product_id) do update set vote = excluded.vote, created_at = now();
  end if;
  return poll_view(p.code);
end $$;

-- The shopper's own polls, newest first, for the collection screen to show results.
create function public.my_polls() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('code', code, 'title', title, 'open', closes_at > now(),
                                               'voters', (select count(distinct voter_id) from poll_votes where poll_id = polls.id))
                            order by created_at desc), '[]')
  from polls where owner_id = _uid()
$$;

select public._apply_grants();
