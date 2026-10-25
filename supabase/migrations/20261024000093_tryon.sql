-- AI try-on, run on our own GPU worker (FASHN VTON 1.5, Apache-2.0).
--
-- The shopper takes or uploads a photo (private "tryon" bucket, their own folder) and starts a job. The worker,
-- running anywhere with a GPU, pulls the next job with tryon_claim, renders it and reports with tryon_finish; the
-- app checks tryon_job every few seconds. The worker never needs to be reachable from the internet.
--
-- The garment picture must be a flat-lay product shot (the piece alone on a plain background): that lets the
-- worker skip the human-parsing model, whose licence is non-commercial.

alter table public.products add column tryon_image text;
alter table public.products add column tryon_category text check (tryon_category in ('tops', 'bottoms', 'one-pieces'));

insert into app_config (key, value, is_public) values
  ('tryon_enabled', 'true', true),
  ('tryon_daily_limit', '5', true),
  ('tryon_photo_days', '30', false)
on conflict (key) do nothing;

create table public.tryon_jobs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  product_id uuid not null references public.products (id) on delete cascade,
  person_photo text not null,
  status text not null default 'queued' check (status in ('queued', 'running', 'done', 'failed')),
  result_path text,
  error text,
  worker text,
  attempts int not null default 0,
  created_at timestamptz not null default now(),
  started_at timestamptz,
  finished_at timestamptz,
  purged_at timestamptz
);
create index tryon_jobs_queue_idx on public.tryon_jobs (created_at) where status in ('queued', 'running');
create index tryon_jobs_user_idx on public.tryon_jobs (user_id, created_at desc);
alter table public.tryon_jobs enable row level security;
create policy tryon_jobs_own on public.tryon_jobs for select using (user_id = _uid());

-- Can this shopper try something on right now, how many are left today, and their last photo (to reuse it).
create function public.tryon_info() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'enabled', coalesce((_cfg('tryon_enabled') #>> '{}')::boolean, false),
    'left_today', greatest(coalesce(_cfg('tryon_daily_limit')::int, 5)
      - (select count(*) from tryon_jobs where user_id = _uid() and status <> 'failed'
           and created_at > date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'), 0),
    'last_photo', (select person_photo from tryon_jobs where user_id = _uid() and purged_at is null
                   order by created_at desc limit 1))
$$;

-- Starts a try-on of a product with a photo the shopper uploaded into their own folder.
create function public.tryon_start(p_product uuid, p_photo text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  info jsonb := tryon_info();
  j tryon_jobs;
begin
  if not (info ->> 'enabled')::boolean then
    perform _fail('TRYON_OFF', 'Try-on is resting right now. Please try again later.');
  end if;
  if not exists (select 1 from products where id = p_product and status = 'live' and tryon_image is not null) then
    perform _fail('NO_TRYON', 'This piece can''t be tried on yet.');
  end if;
  if coalesce(p_photo, '') not like uid::text || '/%' or p_photo like '%..%' then
    perform _fail('BAD_PHOTO', 'Take or upload your photo again.');
  end if;
  if (info ->> 'left_today')::int <= 0 then
    perform _fail('TRYON_LIMIT', 'You''ve used today''s try-ons. More tomorrow!');
  end if;
  insert into tryon_jobs (user_id, product_id, person_photo) values (uid, p_product, p_photo) returning * into j;
  return tryon_job(j.id);
end $$;

-- One of the shopper's try-ons: its status, the result once done, and how many are ahead of it.
create function public.tryon_job(p_job uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare j tryon_jobs;
begin
  select * into j from tryon_jobs where id = p_job and user_id = _uid();
  if j.id is null then
    perform _fail('TRYON_NOT_FOUND', 'We couldn''t find that try-on.');
  end if;
  return jsonb_build_object(
    'id', j.id, 'product_id', j.product_id, 'status', j.status, 'result', j.result_path, 'photo', j.person_photo,
    'error', case when j.status = 'failed' then 'That photo didn''t work. Try a clear, front-facing photo in good light.' end,
    'ahead', case when j.status = 'queued'
                  then (select count(*) from tryon_jobs where status in ('queued', 'running') and created_at < j.created_at) end);
end $$;

-- Worker only: takes the oldest waiting job. A job stuck running for 10 minutes (the worker died) is handed out
-- again, up to 3 attempts.
create function public.tryon_claim(p_worker text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare j tryon_jobs;
begin
  update tryon_jobs set status = 'failed', error = 'gave up after 3 attempts', finished_at = now()
  where status = 'running' and started_at < now() - interval '10 minutes' and attempts >= 3;
  update tryon_jobs t set status = 'running', worker = p_worker, started_at = now(), attempts = t.attempts + 1
  where t.id = (select id from tryon_jobs
                where status = 'queued' or (status = 'running' and started_at < now() - interval '10 minutes')
                order by created_at limit 1 for update skip locked)
  returning * into j;
  if j.id is null then
    return null;
  end if;
  return (select jsonb_build_object('id', j.id, 'user_id', j.user_id, 'person_photo', j.person_photo,
                                    'garment_image', p.tryon_image, 'category', coalesce(p.tryon_category, 'tops'))
          from products p where p.id = j.product_id);
end $$;

-- Worker only: reports a finished job (a result path in the shopper's folder) or a failure.
create function public.tryon_finish(p_job uuid, p_result text default null, p_error text default null) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare j tryon_jobs;
begin
  update tryon_jobs set status = case when p_result is null then 'failed' else 'done' end,
         result_path = p_result, error = left(p_error, 500), finished_at = now()
  where id = p_job and status = 'running' returning * into j;
  if j.id is not null and p_result is not null then
    perform _notify(j.user_id, 'tryon_ready', 'Your try-on is ready',
                    format('See how %s looks on you.', (select title from products where id = j.product_id)),
                    jsonb_build_object('product', j.product_id, 'tryon', j.id));
  end if;
end $$;

-- Worker only: photos and results past the keep period, for the worker to delete from storage.
create function public.tryon_expired() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'paths', array_remove(array[person_photo, result_path], null))), '[]')
  from (select * from tryon_jobs where purged_at is null
          and created_at < now() - make_interval(days => coalesce(_cfg('tryon_photo_days')::int, 30))
        order by created_at limit 200) x
$$;

-- Worker only: marks jobs whose files were deleted.
create function public.tryon_purge(p_ids uuid[]) returns void
language sql security definer set search_path = public, extensions as $$
  update tryon_jobs set purged_at = now() where id = any (p_ids)
$$;

-- A shopper deletes their photos and try-ons now (the app then removes the files from their folder).
create function public.tryon_forget() returns jsonb
language sql security definer set search_path = public, extensions as $$
  with gone as (
    update tryon_jobs set purged_at = now() where user_id = _uid() and purged_at is null
    returning person_photo, result_path)
  select coalesce(jsonb_agg(p), '[]') from gone, unnest(array_remove(array[person_photo, result_path], null)) p
$$;

-- 20261022000072_refund_claim.sql, plus the try-on worker functions, and register_gift_card_payment (only the
-- razorpay-order Edge Function may record a card's Razorpay order; a shopper could otherwise overwrite another
-- shopper's pending card and break their payment).
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit', 'picker_check',
                               'refund_not_sent', 'register_gift_card_payment',
                               'tryon_claim', 'tryon_finish', 'tryon_expired', 'tryon_purge'];
  triggers text[] := array['set_updated_at', 'audit_row', 'handle_new_user'];
begin
  execute 'revoke execute on all functions in schema public from public, anon, authenticated';
  for f in select p.oid::regprocedure as sig, p.proname
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f' loop
    execute format('grant execute on function %s to service_role', f.sig);
    if left(f.proname, 1) <> '_' and not (f.proname = any (service_only)) and not (f.proname = any (triggers)) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;
-- generated below --

-- A brand (or ops) sets the flat-lay picture shoppers try on, any time, even on a live product. Empty clears it.
create function public.brand_set_tryon(p_product uuid, p_image text, p_category text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pr products;
begin
  select * into pr from products where id = p_product;
  if pr.id is null or not (is_ops() or pr.brand_id in (select my_brand_ids())) then
    perform _fail('PRODUCT_NOT_FOUND', 'We couldn''t find that product.');
  end if;
  if nullif(trim(p_image), '') is not null
     and (p_image like '%..%' or not (p_image like pr.brand_id::text || '/%' or p_image like 'vestra/%' or p_image like 'https://%')) then
    perform _fail('BAD_IMAGE', 'Upload the picture again.');
  end if;
  if p_category not in ('tops', 'bottoms', 'one-pieces') then
    perform _fail('BAD_CATEGORY', 'Pick top, bottom or full outfit.');
  end if;
  update products set tryon_image = nullif(trim(p_image), ''), tryon_category = p_category where id = pr.id;
  return jsonb_build_object('tryon_image', nullif(trim(p_image), ''), 'tryon_category', p_category);
end $$;

-- 20261024000090_exchange_reviews_appearance.sql, plus whether the piece can be tried on.
create or replace function public.product_detail(p_product uuid, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'fabric', p.fabric, 'care', p.care,
    'gender', p.gender, 'occasions', p.occasions, 'status', p.status, 'is_express', p.is_express, 'brand', b.name, 'category', c.name,
    'category_slug', c.slug, 'size_chart', _size_chart(c.id), 'rating', _rating(p.id), 'tryon', p.tryon_image is not null,
    'tryon_image', p.tryon_image, 'tryon_category', p.tryon_category,
    'images', (select coalesce(jsonb_agg(i.file_path order by i.sort), '[]') from product_images i where i.product_id = p.id),
    'skus', (select coalesce(jsonb_agg(jsonb_build_object(
               'id', s.id, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex, 'price', s.price,
               'mrp', s.mrp, 'available', least(greatest(coalesce(v.on_hand - v.reserved, 0), 0), 5),
               'alert', exists (select 1 from stock_alerts a where a.sku_id = s.id and a.store_id = p_store and a.user_id = _uid()))
               order by s.colour, _size_rank(s.size), s.size), '[]')
             from skus s left join inventory v on v.sku_id = s.id and v.store_id = p_store
             where s.product_id = p.id and s.is_active))
  into r
  from products p join brands b on b.id = p.brand_id join categories c on c.id = p.category_id
  where p.id = p_product
    and ((p.status = 'live' and b.status = 'approved') or is_ops() or p.brand_id in (select my_brand_ids()));
  if r is null then
    perform _fail('PRODUCT_NOT_FOUND', 'This item isn''t available any more.');
  end if;
  return r;
end $$;

select public._apply_grants();
