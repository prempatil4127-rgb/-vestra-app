-- Vendor portal: brand sign-up, business details and documents, brand team, GST on commission,
-- payout statements, and returns by product.

-- Business details --------------------------------------------------------------

alter table public.brands
  add column email text check (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  add column address text check (char_length(address) <= 300),
  add column city text check (char_length(city) <= 60),
  add column bank_account_name text check (char_length(bank_account_name) <= 120),
  add column bank_ifsc text check (bank_ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$'),
  add column bank_account_last4 text check (bank_account_last4 ~ '^[0-9]{4}$'),
  add column applied_by uuid references public.profiles (id),
  add column approved_at timestamptz;

-- GSTIN characters 3-12 are the PAN.
alter table public.brands add constraint brands_gstin_matches_pan
  check (gstin is null or pan is null or substr(gstin, 3, 10) = pan);

-- Documents a brand uploads before Vestra approves it. Files sit in the private "kyc" bucket, in the
-- uploader's own folder, so only they and Vestra ops can open them (storage policies in migration 07).
create table public.brand_documents (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.brands (id) on delete cascade,
  doc_type text not null check (doc_type in ('gst_certificate', 'pan_card', 'cancelled_cheque',
                                             'brand_authorisation', 'signed_agreement')),
  file_path text not null,
  uploaded_by uuid not null references public.profiles (id),
  status public.kyc_status not null default 'pending',
  note text check (char_length(note) <= 300),
  reviewed_by uuid references public.profiles (id),
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (brand_id, doc_type)
);
create trigger set_updated_at before update on public.brand_documents
  for each row execute function public.set_updated_at();
create trigger audit after insert or update or delete on public.brand_documents
  for each row execute function public.audit_row();
alter table public.brand_documents enable row level security;
revoke all on public.brand_documents from anon, authenticated;

create function public._brand_docs() returns text[] language sql immutable as $$
  select array['gst_certificate', 'pan_card', 'cancelled_cheque', 'brand_authorisation', 'signed_agreement']
$$;

create function public._brand_doc_label(p_type text) returns text language sql immutable as $$
  select case p_type when 'gst_certificate' then 'GST certificate' when 'pan_card' then 'PAN card'
                     when 'cancelled_cheque' then 'cancelled cheque'
                     when 'brand_authorisation' then 'brand authorisation'
                     when 'signed_agreement' then 'signed agreement' else p_type end
$$;

-- The caller's brand, only if they are its owner.
create function public._brand_owner() returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(null);
begin
  if not exists (select 1 from brand_users where brand_id = bid and user_id = _uid() and role = 'owner') then
    perform _fail('OWNER_ONLY', 'Only the brand owner can do this.');
  end if;
  return bid;
end $$;

-- Business details, bank and documents, as the brand and ops both see them.
create function public._brand_profile(p_brand uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', b.id, 'name', b.name, 'legal_name', b.legal_name, 'gstin', b.gstin, 'pan', b.pan, 'email', b.email,
    'address', b.address, 'city', b.city, 'bank_account_name', b.bank_account_name, 'bank_ifsc', b.bank_ifsc,
    'bank_account_last4', b.bank_account_last4, 'status', b.status, 'commission_pct', b.commission_pct,
    'approved_at', b.approved_at, 'required', to_jsonb(_brand_docs()),
    'documents', (select coalesce(jsonb_object_agg(d.doc_type, jsonb_build_object(
                    'id', d.id, 'status', d.status, 'note', d.note, 'file_path', d.file_path,
                    'uploaded_at', d.updated_at)), '{}')
                  from brand_documents d where d.brand_id = b.id),
    'docs_done', (select count(*) from brand_documents d
                  where d.brand_id = b.id and d.status <> 'rejected'))
  from brands b where b.id = p_brand
$$;

-- Checks and tidies business details. Fields left out of p keep their current value.
create function public._brand_fields(p jsonb, cur public.brands) returns public.brands
language plpgsql stable security definer set search_path = public, extensions as $$
declare b brands := cur;
begin
  if p ? 'name' then b.name := trim(p ->> 'name'); end if;
  if p ? 'legal_name' then b.legal_name := nullif(trim(p ->> 'legal_name'), ''); end if;
  if p ? 'gstin' then b.gstin := nullif(upper(regexp_replace(p ->> 'gstin', '\s', '', 'g')), ''); end if;
  if p ? 'pan' then b.pan := nullif(upper(regexp_replace(p ->> 'pan', '\s', '', 'g')), ''); end if;
  if p ? 'email' then b.email := nullif(lower(trim(p ->> 'email')), ''); end if;
  if p ? 'address' then b.address := nullif(trim(p ->> 'address'), ''); end if;
  if p ? 'city' then b.city := nullif(trim(p ->> 'city'), ''); end if;
  if p ? 'bank_account_name' then b.bank_account_name := nullif(trim(p ->> 'bank_account_name'), ''); end if;
  if p ? 'bank_ifsc' then b.bank_ifsc := nullif(upper(trim(p ->> 'bank_ifsc')), ''); end if;
  if p ? 'bank_account_last4' then b.bank_account_last4 := nullif(trim(p ->> 'bank_account_last4'), ''); end if;

  if coalesce(char_length(b.name), 0) not between 2 and 60 then
    perform _fail('BAD_NAME', 'Enter your brand name (2 to 60 letters).');
  end if;
  if exists (select 1 from brands where lower(name) = lower(b.name) and id is distinct from b.id) then
    perform _fail('NAME_TAKEN', 'Another brand on Vestra already uses this name.');
  end if;
  if coalesce(char_length(b.legal_name), 0) not between 2 and 120 then
    perform _fail('BAD_LEGAL_NAME', 'Enter the registered business name, as on your GST certificate.');
  end if;
  if b.gstin is null or b.gstin !~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][1-9A-Z]Z[0-9A-Z]$' then
    perform _fail('BAD_GSTIN', 'Enter your 15-character GSTIN, like 27ABCDE1234F1Z5.');
  end if;
  if b.pan is null or b.pan !~ '^[A-Z]{5}[0-9]{4}[A-Z]$' then
    perform _fail('BAD_PAN', 'Enter your 10-character PAN, like ABCDE1234F.');
  end if;
  if substr(b.gstin, 3, 10) <> b.pan then
    perform _fail('PAN_MISMATCH', 'Your GSTIN should contain your PAN (characters 3 to 12).');
  end if;
  if b.email is null or b.email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    perform _fail('BAD_EMAIL', 'Enter an email address for invoices and payout statements.');
  end if;
  if b.bank_ifsc is not null and b.bank_ifsc !~ '^[A-Z]{4}0[A-Z0-9]{6}$' then
    perform _fail('BAD_IFSC', 'Enter the 11-character IFSC, like HDFC0001234.');
  end if;
  if b.bank_account_last4 is not null and b.bank_account_last4 !~ '^[0-9]{4}$' then
    perform _fail('BAD_ACCOUNT', 'Enter the last 4 digits of the account number.');
  end if;
  if char_length(b.address) > 300 or char_length(b.city) > 60 or char_length(b.bank_account_name) > 120 then
    perform _fail('TOO_LONG', 'One of the fields is too long.');
  end if;
  return b;
end $$;

-- Sign-up ---------------------------------------------------------------------------

-- A new number signing in to the console applies to sell on Vestra. The account becomes the owner of a
-- pending brand; Vestra approves it after checking the documents.
create function public.brand_apply(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['customer']::user_role[]);
  b brands;
begin
  if exists (select 1 from brand_users where user_id = uid) then
    perform _fail('ALREADY_BRAND', 'This number already belongs to a brand.');
  end if;
  if coalesce(char_length(trim(p ->> 'full_name')), 0) not between 2 and 80 then
    perform _fail('BAD_FULL_NAME', 'Enter your name.');
  end if;
  b := _brand_fields(p, null::brands);
  insert into brands (name, legal_name, gstin, pan, email, address, city, status, applied_by)
  values (b.name, b.legal_name, b.gstin, b.pan, b.email, b.address, b.city, 'pending', uid)
  returning * into b;
  insert into brand_users (brand_id, user_id, role) values (b.id, uid, 'owner');
  update profiles set role = 'brand_user', full_name = trim(p ->> 'full_name') where id = uid;
  perform _notify(pr.id, 'brand_applied', 'New brand: ' || b.name, 'Check their documents in Console → Brands.',
                  jsonb_build_object('brand_id', b.id))
  from profiles pr where pr.role in ('ops', 'admin');
  return _brand_profile(b.id);
end $$;

-- Business details and documents (owner) -----------------------------------------------

create function public.brand_profile() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select _brand_profile(_brand(null)) || jsonb_build_object(
    'is_owner', exists (select 1 from brand_users where brand_id = _brand(null) and user_id = auth.uid() and role = 'owner'))
$$;

-- The brand name, GSTIN, PAN and registered name are locked once Vestra approves the brand (a blank one can
-- still be filled in); bank and contact details stay editable.
create function public.brand_update_profile(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  bid uuid := _brand_owner();
  cur brands;
  b brands;
begin
  select * into cur from brands where id = bid for update;
  b := _brand_fields(p, cur);
  if cur.status <> 'pending' and (
       (cur.name is not null and b.name is distinct from cur.name)
       or (cur.legal_name is not null and b.legal_name is distinct from cur.legal_name)
       or (cur.gstin is not null and b.gstin is distinct from cur.gstin)
       or (cur.pan is not null and b.pan is distinct from cur.pan)) then
    perform _fail('LOCKED', 'Write to Vestra to change your brand name, GSTIN, PAN or registered name.');
  end if;
  update brands set name = b.name, legal_name = b.legal_name, gstin = b.gstin, pan = b.pan, email = b.email,
    address = b.address, city = b.city, bank_account_name = b.bank_account_name, bank_ifsc = b.bank_ifsc,
    bank_account_last4 = b.bank_account_last4
  where id = bid;
  return brand_profile();
end $$;

-- Adds or replaces one document. Fixing a rejected document puts it back in Vestra's review queue.
create function public.brand_save_document(p_type text, p_path text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare bid uuid := _brand_owner(); did uuid;
begin
  if not (p_type = any (_brand_docs())) then
    perform _fail('BAD_DOC', 'Unknown document.');
  end if;
  if not _own_file(p_path) then
    perform _fail('BAD_FILE', 'Upload the file again.');
  end if;
  insert into brand_documents (brand_id, doc_type, file_path, uploaded_by) values (bid, p_type, p_path, _uid())
  on conflict (brand_id, doc_type) do update set file_path = excluded.file_path, uploaded_by = excluded.uploaded_by,
    status = 'pending', note = null, reviewed_by = null, reviewed_at = null
  where brand_documents.status <> 'approved'
  returning id into did;
  if did is null then
    perform _fail('ALREADY_APPROVED', 'Vestra has already approved this document.');
  end if;
  return brand_profile();
end $$;

-- Team ------------------------------------------------------------------------------

-- Lets an invite name a brand role ("staff"); handle_new_user always links invited brand users as owners.
create function public._brand_invite_role() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare r text;
begin
  select (select value -> p.phone ->> 'brand_role' from app_config where key = 'staff_invites') into r
  from profiles p where p.id = new.user_id;
  if r in ('owner', 'staff') then
    new.role := r;
  end if;
  return new;
end $$;
create trigger brand_invite_role before insert on public.brand_users
  for each row execute function public._brand_invite_role();

create function public.brand_team() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(null);
begin
  return jsonb_build_object(
    'members', (select coalesce(jsonb_agg(jsonb_build_object(
                  'user_id', p.id, 'name', p.full_name, 'phone', p.phone, 'role', bu.role, 'since', bu.created_at,
                  'is_me', p.id = auth.uid()) order by bu.role, bu.created_at), '[]')
                from brand_users bu join profiles p on p.id = bu.user_id where bu.brand_id = bid),
    'invited', (select coalesce(jsonb_agg(jsonb_build_object('phone', e.key, 'name', e.value ->> 'name',
                                                             'role', coalesce(e.value ->> 'brand_role', 'owner'))
                                          order by e.key), '[]')
                from app_config c, jsonb_each(c.value) e
                where c.key = 'staff_invites' and e.value ->> 'role' = 'brand_user'
                  and e.value ->> 'brand' = (select name from brands where id = bid)
                  and not exists (select 1 from profiles where phone = e.key)));
end $$;

-- An owner adds a person by mobile number. A number that has never signed in gets an invite; a shopper's
-- number becomes a brand account. Vestra staff, riders and other brands' people can't be added.
create function public.brand_invite(p_phone text, p_name text, p_role text default 'staff') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  bid uuid := _brand_owner();
  ph text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  pr profiles;
begin
  if length(ph) = 10 then
    ph := '91' || ph;
  end if;
  if ph !~ '^91[6-9][0-9]{9}$' then
    perform _fail('BAD_PHONE', 'Enter a 10-digit Indian mobile number.');
  end if;
  if p_role not in ('owner', 'staff') then
    perform _fail('BAD_ROLE', 'Choose owner or staff.');
  end if;
  if coalesce(char_length(trim(p_name)), 0) not between 2 and 80 then
    perform _fail('BAD_FULL_NAME', 'Enter the person''s name.');
  end if;

  select * into pr from profiles where phone = ph;
  if pr.id is null then
    if exists (select 1 from app_config c, jsonb_each(c.value) e where c.key = 'staff_invites' and e.key = ph
               and coalesce(e.value ->> 'brand', '') <> (select name from brands where id = bid)) then
      perform _fail('ALREADY_INVITED', 'This number is already invited somewhere else on Vestra.');
    end if;
    insert into app_config (key, value) values ('staff_invites', '{}') on conflict (key) do nothing;
    update app_config set value = value || jsonb_build_object(ph, jsonb_build_object(
      'role', 'brand_user', 'brand', (select name from brands where id = bid), 'name', trim(p_name),
      'brand_role', p_role))
    where key = 'staff_invites';
    return brand_team();
  end if;

  if exists (select 1 from brand_users where user_id = pr.id and brand_id = bid) then
    perform _fail('ALREADY_MEMBER', 'This person is already in your team.');
  end if;
  if pr.role <> 'customer' or exists (select 1 from brand_users where user_id = pr.id) then
    perform _fail('NOT_AVAILABLE', 'This number can''t be added. Use another number for brand work.');
  end if;
  update profiles set role = 'brand_user', full_name = coalesce(full_name, trim(p_name)) where id = pr.id;
  insert into brand_users (brand_id, user_id, role) values (bid, pr.id, p_role);
  perform _notify(pr.id, 'brand_team', 'You''ve been added to ' || (select name from brands where id = bid),
                  'Sign in to Vestra Console with this number.');
  return brand_team();
end $$;

-- Removes a person or cancels an invite. An owner can't remove themselves or the last owner.
create function public.brand_remove_member(p_phone text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  bid uuid := _brand_owner();
  ph text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  pid uuid;
begin
  select id into pid from profiles where phone = ph;
  if pid is null then
    update app_config set value = value - ph
    where key = 'staff_invites' and value -> ph ->> 'brand' = (select name from brands where id = bid);
    return brand_team();
  end if;
  if pid = _uid() then
    perform _fail('CANT_REMOVE_SELF', 'Ask another owner to remove you.');
  end if;
  delete from brand_users where brand_id = bid and user_id = pid;
  if not found then
    perform _fail('NOT_MEMBER', 'This person isn''t in your team.');
  end if;
  -- Back to an ordinary shopper account if they belong to no other brand.
  update profiles set role = 'customer' where id = pid and role = 'brand_user'
    and not exists (select 1 from brand_users where user_id = pid);
  return brand_team();
end $$;

-- Ops review ------------------------------------------------------------------------

create function public.ops_brand_profile(p_brand uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if not exists (select 1 from brands where id = p_brand) then
    perform _fail('BRAND_NOT_FOUND', 'Unknown brand.');
  end if;
  return _brand_profile(p_brand);
end $$;

create function public.ops_review_brand_doc(p_doc uuid, p_status public.kyc_status, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); d brand_documents;
begin
  if p_status = 'rejected' and coalesce(trim(p_note), '') = '' then
    perform _fail('NOTE_REQUIRED', 'Tell the brand what to fix.');
  end if;
  update brand_documents set status = p_status, note = case when p_status = 'rejected' then trim(p_note) end,
    reviewed_by = uid, reviewed_at = now()
  where id = p_doc returning * into d;
  if d.id is null then
    perform _fail('DOC_NOT_FOUND', 'We couldn''t find that document.');
  end if;
  if p_status = 'rejected' then
    perform _notify(bu.user_id, 'brand_doc_reviewed', format('Upload your %s again', _brand_doc_label(d.doc_type)),
                    trim(p_note))
    from brand_users bu where bu.brand_id = d.brand_id and bu.role = 'owner';
  end if;
  return _brand_profile(d.brand_id);
end $$;

-- A brand that signed up itself needs every document approved first. Brands added by Vestra before
-- self sign-up existed have no documents on file and are approved by hand.
create or replace function public.ops_set_brand(p_brand uuid, p_status public.brand_status, p_commission numeric default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare b brands; prev brand_status;
begin
  perform _ops();
  select status into prev from brands where id = p_brand;
  if prev is null then
    perform _fail('BRAND_NOT_FOUND', 'Unknown brand.');
  end if;
  if p_status = 'approved' and prev <> 'approved'
     and (exists (select 1 from brands where id = p_brand and applied_by is not null)
          or exists (select 1 from brand_documents where brand_id = p_brand))
     and (select count(*) from brand_documents where brand_id = p_brand and status = 'approved'
          and doc_type = any (_brand_docs())) < cardinality(_brand_docs()) then
    perform _fail('DOCS_MISSING', 'Approve all five documents before approving the brand.');
  end if;
  update brands set status = p_status, commission_pct = coalesce(p_commission, commission_pct),
    approved_at = case when p_status = 'approved' and prev <> 'approved' then now() else approved_at end
  where id = p_brand returning * into b;
  if p_status <> prev then
    perform _notify(bu.user_id, 'brand_status',
                    case p_status when 'approved' then b.name || ' is live on Vestra'
                                  when 'suspended' then b.name || ' is paused'
                                  else b.name || ' is back in review' end,
                    case p_status when 'approved' then 'Send your products for review and stock a store to start selling.'
                                  when 'suspended' then 'Your products are hidden from shoppers. Write to Vestra to find out why.'
                                  else 'Vestra is checking your details again.' end)
    from brand_users bu where bu.brand_id = b.id;
  end if;
  return to_jsonb(b);
end $$;

create or replace function public.ops_brands() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', b.id, 'name', b.name, 'legal_name', b.legal_name, 'gstin', b.gstin, 'pan', b.pan,
    'commission_pct', b.commission_pct, 'status', b.status, 'created_at', b.created_at,
    'live', (select count(*) from products where brand_id = b.id and status = 'live'),
    'in_review', (select count(*) from products where brand_id = b.id and status = 'in_review'),
    'docs_approved', (select count(*) from brand_documents where brand_id = b.id and status = 'approved'),
    'docs_to_review', (select count(*) from brand_documents where brand_id = b.id and status = 'pending'),
    'docs_required', cardinality(_brand_docs()))
    order by b.status, b.name), '[]') from brands b);
end $$;

-- Payouts: GST on commission and statements -------------------------------------------

-- Vestra's commission is a service to the brand and carries 18% GST, charged on Vestra's commission
-- invoice and taken from the payout. Same state as Vestra (Maharashtra, GST code 27): CGST + SGST; else IGST.
alter table public.payouts add column commission_gst bigint not null default 0 check (commission_gst >= 0),
  add column invoice_no text unique;
create sequence public.commission_invoice_seq;

insert into app_config (key, value, is_public) values
  ('commission_gst_pct', '18', false),
  ('vestra_gst_state', '"27"', false)
on conflict (key) do nothing;

create or replace function public.run_payouts(p_start date, p_end date) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  tcs_pct numeric := coalesce(_cfg('gst_tcs_pct')::numeric, 0.5);
  tds_pct numeric := coalesce(_cfg('tds_194o_pct')::numeric, 0.1);
  gst_pct numeric := coalesce(_cfg('commission_gst_pct')::numeric, 18);
begin
  if auth.uid() is not null then
    perform _ops();
  end if;
  if p_end < p_start then
    perform _fail('BAD_PERIOD', 'The end date is before the start date.');
  end if;
  insert into payouts (brand_id, period_start, period_end, gross_sales, commission, commission_gst, tcs, tds, net)
  select x.brand_id, p_start, p_end, x.gross, x.comm, x.gst, x.tcs, x.tds, x.gross - x.comm - x.gst - x.tcs - x.tds
  from (select b.id as brand_id, g.gross, round(g.gross * b.commission_pct / 100)::bigint as comm,
               round(round(g.gross * b.commission_pct / 100) * gst_pct / 100)::bigint as gst,
               round(g.gross * tcs_pct / 100)::bigint as tcs, round(g.gross * tds_pct / 100)::bigint as tds
        from brands b
        join (select p.brand_id, sum(i.unit_price * (i.qty - i.returned_qty))::bigint as gross
              from orders o join order_items i on i.order_id = o.id join skus s on s.id = i.sku_id
              join products p on p.id = s.product_id
              where o.status in ('delivered', 'return_requested', 'completed')
                and (o.delivered_at at time zone 'Asia/Kolkata')::date between p_start and p_end
              group by p.brand_id) g on g.brand_id = b.id
        where g.gross > 0) x
  on conflict (brand_id, period_start, period_end) do update
    set gross_sales = excluded.gross_sales, commission = excluded.commission,
        commission_gst = excluded.commission_gst, tcs = excluded.tcs, tds = excluded.tds, net = excluded.net
    where payouts.status = 'draft';
  return (select coalesce(jsonb_agg(to_jsonb(x) || jsonb_build_object('brand', b.name) order by b.name), '[]')
          from payouts x join brands b on b.id = x.brand_id
          where x.period_start = p_start and x.period_end = p_end);
end $$;

-- The commission invoice gets its number when ops approve the payout, so a draft that is re-run doesn't
-- burn numbers. Indian financial year: April to March.
create function public._payout_invoice_no() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare fy int;
begin
  if new.status <> 'draft' and new.invoice_no is null then
    fy := extract(year from new.period_end)::int - case when extract(month from new.period_end) < 4 then 1 else 0 end;
    new.invoice_no := format('VST/%s-%s/%s', fy, lpad(((fy + 1) % 100)::text, 2, '0'),
                             lpad(nextval('commission_invoice_seq')::text, 5, '0'));
  end if;
  return new;
end $$;
create trigger payout_invoice_no before update on public.payouts
  for each row execute function public._payout_invoice_no();

-- Payout statement: every kept item in the period, the commission invoice and the deductions.
-- Owners only, since it shows the bank details and money.
create function public.brand_payout_statement(p_payout uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  bid uuid := case when is_ops() then null else _brand_owner() end;
  x payouts;
  b brands;
  same_state boolean;
begin
  select * into x from payouts where id = p_payout and (bid is null or brand_id = bid);
  if x.id is null then
    perform _fail('PAYOUT_NOT_FOUND', 'Unknown payout.');
  end if;
  select * into b from brands where id = x.brand_id;
  same_state := left(coalesce(b.gstin, ''), 2) = coalesce(_cfg('vestra_gst_state') #>> '{}', '27');
  return jsonb_build_object(
    'payout', to_jsonb(x),
    'brand', jsonb_build_object('name', b.name, 'legal_name', b.legal_name, 'gstin', b.gstin, 'pan', b.pan,
                                'address', b.address, 'city', b.city, 'bank_account_name', b.bank_account_name,
                                'bank_ifsc', b.bank_ifsc, 'bank_account_last4', b.bank_account_last4),
    'commission_pct', b.commission_pct,
    'gst', case when same_state
                then jsonb_build_object('cgst', x.commission_gst / 2, 'sgst', x.commission_gst - x.commission_gst / 2)
                else jsonb_build_object('igst', x.commission_gst) end,
    'lines', (select coalesce(jsonb_agg(jsonb_build_object(
                'order_no', o.order_no, 'delivered_on', (o.delivered_at at time zone 'Asia/Kolkata')::date,
                'title', p.title, 'sku_code', s.sku_code, 'size', s.size, 'colour', s.colour,
                'kept', i.qty - i.returned_qty, 'unit_price', i.unit_price,
                'amount', i.unit_price * (i.qty - i.returned_qty))
                order by o.delivered_at, o.order_no), '[]')
              from orders o join order_items i on i.order_id = o.id join skus s on s.id = i.sku_id
              join products p on p.id = s.product_id
              where p.brand_id = x.brand_id and i.qty > i.returned_qty
                and o.status in ('delivered', 'return_requested', 'completed')
                and (o.delivered_at at time zone 'Asia/Kolkata')::date between x.period_start and x.period_end));
end $$;

-- Payouts list: staff see the totals; only owners open statements.
create or replace function public.brand_payouts(p_brand uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.period_start desc), '[]') from payouts x where x.brand_id = bid);
end $$;

-- Sales: adds returns by product ------------------------------------------------------

create or replace function public.brand_sales(p_days int default 30, p_brand uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  bid uuid := _brand(p_brand);
  since timestamptz := now() - make_interval(days => least(greatest(p_days, 1), 365));
begin
  return jsonb_build_object(
    'lines', (select coalesce(jsonb_agg(jsonb_build_object(
                'order_no', o.order_no, 'delivered_at', o.delivered_at, 'title', p.title, 'size', s.size,
                'colour', s.colour, 'qty', i.qty, 'returned_qty', i.returned_qty, 'unit_price', i.unit_price)
                order by o.delivered_at desc), '[]')
              from orders o join order_items i on i.order_id = o.id join skus s on s.id = i.sku_id
              join products p on p.id = s.product_id
              where p.brand_id = bid and o.delivered_at > since),
    'return_reasons', (select coalesce(jsonb_agg(jsonb_build_object('reason', reason, 'count', n) order by n desc), '[]')
                       from (select r.reason, sum(ri.qty) as n from returns r join return_items ri on ri.return_id = r.id
                             join order_items i on i.id = ri.order_item_id join skus s on s.id = i.sku_id
                             join products p on p.id = s.product_id
                             where p.brand_id = bid and r.created_at > since
                             group by r.reason) t),
    -- Sold counts every delivered piece; returned counts pieces sent back at the door or later.
    'by_product', (select coalesce(jsonb_agg(t order by (t ->> 'returned')::int desc, t ->> 'title'), '[]') from (
                     select jsonb_build_object(
                       'product_id', p.id, 'title', p.title, 'sold', sum(i.qty), 'returned', sum(i.returned_qty),
                       'return_rate', round(sum(i.returned_qty)::numeric / nullif(sum(i.qty), 0) * 100, 1),
                       'top_reason', (select r.reason from returns r join return_items ri on ri.return_id = r.id
                                      join order_items i2 on i2.id = ri.order_item_id join skus s2 on s2.id = i2.sku_id
                                      where s2.product_id = p.id and r.created_at > since
                                      group by r.reason order by sum(ri.qty) desc, r.reason limit 1),
                       'sizes_returned', (select coalesce(jsonb_object_agg(sz, n), '{}') from (
                                            select s3.size as sz, sum(i3.returned_qty) as n
                                            from orders o3 join order_items i3 on i3.order_id = o3.id
                                            join skus s3 on s3.id = i3.sku_id
                                            where s3.product_id = p.id and o3.delivered_at > since and i3.returned_qty > 0
                                            group by s3.size) z)) as t
                     from orders o join order_items i on i.order_id = o.id join skus s on s.id = i.sku_id
                     join products p on p.id = s.product_id
                     where p.brand_id = bid and o.delivered_at > since
                     group by p.id) x));
end $$;

select public._apply_grants();
