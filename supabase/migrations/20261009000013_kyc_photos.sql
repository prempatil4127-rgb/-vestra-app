-- Rider KYC uploads with per-document review, and photos on complaints.
-- Files live in private storage buckets ("kyc", "complaints"), in a folder named after the uploader's user id.
-- Only that person and Vestra ops can read them (storage policies in the platform migration).

alter table public.kyc_documents add column note text;
create unique index kyc_documents_one_per_type on public.kyc_documents (user_id, doc_type);

-- What a rider uploads before ops can approve them.
create function public._rider_docs() returns text[] language sql immutable as $$
  select array['aadhaar', 'driving_licence', 'vehicle_rc', 'bank', 'selfie']
$$;

create function public._doc_label(p_type text) returns text language sql immutable as $$
  select case p_type when 'aadhaar' then 'Aadhaar' when 'driving_licence' then 'driving licence'
                     when 'vehicle_rc' then 'vehicle RC' when 'bank' then 'bank proof' else p_type end
$$;

-- A file the caller uploaded into their own private folder.
create function public._own_file(p_path text) returns boolean language sql stable as $$
  select coalesce(p_path ~ ('^' || auth.uid()::text || '/[A-Za-z0-9_.-]+$'), false)
$$;

-- Rider app ---------------------------------------------------------------------

create function public.rider_kyc() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _require(array['rider']::user_role[]);
begin
  return (select jsonb_build_object(
    'kyc_status', r.kyc_status, 'vehicle_no', r.vehicle_no, 'required', to_jsonb(_rider_docs()),
    'documents', (select coalesce(jsonb_object_agg(k.doc_type, jsonb_build_object(
                    'id', k.id, 'status', k.status, 'note', k.note, 'file_path', k.file_path,
                    'uploaded_at', k.updated_at)), '{}')
                  from kyc_documents k where k.user_id = r.user_id))
    from rider_profiles r where r.user_id = uid);
end $$;

-- Adds or replaces one document. A rider fixing a rejected document goes back into the review queue.
create function public.rider_save_kyc_doc(p_type text, p_path text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(array['rider']::user_role[]); kid uuid;
begin
  if not (p_type = any (_rider_docs())) then
    perform _fail('BAD_DOC', 'Unknown document.');
  end if;
  if not _own_file(p_path) then
    perform _fail('BAD_FILE', 'Upload the photo again.');
  end if;
  insert into kyc_documents (user_id, doc_type, file_path) values (uid, p_type, p_path)
  on conflict (user_id, doc_type) do update set file_path = excluded.file_path, status = 'pending', note = null,
    reviewed_by = null, reviewed_at = null
  where kyc_documents.status <> 'approved'
  returning id into kid;
  if kid is null then
    perform _fail('ALREADY_APPROVED', 'This document is already approved.');
  end if;
  update rider_profiles set kyc_status = 'pending' where user_id = uid and kyc_status = 'rejected';
  return rider_kyc();
end $$;

create function public.rider_set_vehicle(p_vehicle_no text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  v text := upper(regexp_replace(coalesce(p_vehicle_no, ''), '[^A-Za-z0-9]', '', 'g'));
begin
  -- State series (MH12AB1234) or Bharat series (22BH1234AB).
  if v !~ '^[A-Z]{2}[0-9]{1,2}[A-Z]{0,3}[0-9]{4}$' and v !~ '^[0-9]{2}BH[0-9]{4}[A-Z]{1,2}$' then
    perform _fail('BAD_VEHICLE', 'Enter the number as it is on your RC, like MH12AB1234.');
  end if;
  update rider_profiles set vehicle_no = v where user_id = uid and kyc_status <> 'approved';
  if not found then
    perform _fail('LOCKED', 'Ask your Vestra lead to change your vehicle number.');
  end if;
  return rider_kyc();
end $$;

-- Console ------------------------------------------------------------------------

create or replace function public.ops_riders() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'user_id', r.user_id, 'name', p.full_name, 'phone', p.phone, 'kyc_status', r.kyc_status,
    'vehicle_no', r.vehicle_no, 'store', s.code,
    'online', r.is_online and r.last_seen_at > now() - interval '2 minutes', 'last_seen_at', r.last_seen_at,
    'lat', _lat(r.last_location), 'lng', _lng(r.last_location),
    'active_order', (select o.order_no from deliveries d join orders o on o.id = d.order_id
                     where d.rider_id = r.user_id and d.status in ('assigned', 'picked_up', 'arrived') limit 1),
    'documents', (select coalesce(jsonb_object_agg(k.doc_type, jsonb_build_object(
                    'id', k.id, 'status', k.status, 'note', k.note, 'file_path', k.file_path,
                    'uploaded_at', k.updated_at)), '{}')
                  from kyc_documents k where k.user_id = r.user_id),
    'docs_done', (select count(*) from kyc_documents k
                  where k.user_id = r.user_id and k.doc_type = any (_rider_docs()) and k.status <> 'rejected'))
    order by r.kyc_status, p.full_name), '[]')
    from rider_profiles r join profiles p on p.id = r.user_id left join stores s on s.id = r.home_store_id);
end $$;

-- Approve or reject one document. A rejection pauses the rider and tells them what to fix.
create function public.ops_review_kyc_doc(p_doc uuid, p_status public.kyc_status, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); k kyc_documents;
begin
  if p_status = 'rejected' and coalesce(trim(p_note), '') = '' then
    perform _fail('NOTE_REQUIRED', 'Tell the rider what to fix.');
  end if;
  update kyc_documents set status = p_status, note = case when p_status = 'rejected' then trim(p_note) end,
    reviewed_by = uid, reviewed_at = now()
  where id = p_doc returning * into k;
  if k.id is null then
    perform _fail('DOC_NOT_FOUND', 'We couldn''t find that document.');
  end if;
  if p_status = 'rejected' then
    update rider_profiles set kyc_status = 'rejected', is_online = false where user_id = k.user_id;
    perform _notify(k.user_id, 'kyc_reviewed', format('Upload your %s again', _doc_label(k.doc_type)), trim(p_note));
  end if;
  return jsonb_build_object('status', p_status);
end $$;

-- Approving needs every document uploaded and none rejected. Rejecting a rider pauses them (documents untouched).
create or replace function public.ops_set_rider_kyc(p_user uuid, p_status public.kyc_status) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  if p_status = 'approved' and exists (
       select 1 from unnest(_rider_docs()) d
       where not exists (select 1 from kyc_documents k where k.user_id = p_user and k.doc_type = d and k.status <> 'rejected')) then
    perform _fail('DOCS_MISSING', 'This rider hasn''t uploaded every document yet, or one needs fixing.');
  end if;
  update rider_profiles set kyc_status = p_status,
    is_online = case when p_status = 'approved' then is_online else false end
  where user_id = p_user;
  if not found then
    perform _fail('RIDER_NOT_FOUND', 'Unknown rider.');
  end if;
  if p_status = 'approved' then
    update kyc_documents set status = 'approved', reviewed_by = uid, reviewed_at = now()
    where user_id = p_user and status = 'pending';
    perform _notify(p_user, 'kyc_reviewed', 'You''re approved', 'Go online to start getting orders.');
  elsif p_status = 'rejected' then
    perform _notify(p_user, 'kyc_reviewed', 'Your rider account is paused', 'Contact your Vestra lead to know more.');
  end if;
  return jsonb_build_object('kyc_status', p_status);
end $$;

-- Complaint photos ----------------------------------------------------------------

-- Up to 3 photos the caller uploaded into their own folder.
create function public._photos(p jsonb) returns jsonb
language plpgsql stable set search_path = public, extensions as $$
begin
  if p is null or p = 'null'::jsonb then
    return '[]';
  end if;
  if jsonb_typeof(p) <> 'array' or jsonb_array_length(p) > 3
     or exists (select 1 from jsonb_array_elements_text(p) x where not _own_file(x)) then
    perform _fail('BAD_PHOTOS', 'Add up to 3 photos.');
  end if;
  return p;
end $$;

drop function public.create_ticket(text, text, uuid, text);
create function public.create_ticket(p_subject text, p_message text, p_order uuid default null,
                                     p_kind text default 'other', p_photos jsonb default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); t support_tickets; photos jsonb := _photos(p_photos);
begin
  if coalesce(trim(p_message), '') = '' then
    perform _fail('MESSAGE_REQUIRED', 'Write a message first.');
  end if;
  if p_order is not null and not exists (select 1 from orders where id = p_order and customer_id = uid) then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if p_order is null and coalesce(p_kind, 'other') not in ('payment', 'other') then
    perform _fail('ORDER_REQUIRED', 'Pick the order this is about.');
  end if;
  insert into support_tickets (user_id, order_id, kind, subject, messages)
  values (uid, p_order, coalesce(p_kind, 'other'), left(coalesce(nullif(trim(p_subject), ''), 'Help with my order'), 120),
          jsonb_build_array(jsonb_build_object('from', 'customer', 'text', left(trim(p_message), 2000), 'at', now(),
                                               'photos', photos)))
  returning * into t;
  return to_jsonb(t);
exception when check_violation then
  perform _fail('BAD_KIND', 'Pick what went wrong.');
end $$;

-- Customers can add photos to a reply; Vestra replies are text (customers can't open ops' folders).
drop function public.reply_ticket(uuid, text);
create function public.reply_ticket(p_ticket uuid, p_message text, p_photos jsonb default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); ops boolean := is_ops(); t support_tickets; photos jsonb;
begin
  photos := case when ops then '[]'::jsonb else _photos(p_photos) end;
  if coalesce(trim(p_message), '') = '' and jsonb_array_length(photos) = 0 then
    perform _fail('MESSAGE_REQUIRED', 'Write a message first.');
  end if;
  update support_tickets set
    messages = messages || jsonb_build_object('from', case when ops then 'support' else 'customer' end,
                                              'text', left(coalesce(trim(p_message), ''), 2000), 'at', now(),
                                              'photos', photos),
    status = case when ops then 'pending'::ticket_status else 'open'::ticket_status end,
    assigned_to = case when ops then coalesce(assigned_to, uid) else assigned_to end
  where id = p_ticket and (user_id = uid or ops)
  returning * into t;
  if t.id is null then
    perform _fail('TICKET_NOT_FOUND', 'We couldn''t find that conversation.');
  end if;
  if ops then
    perform _notify(t.user_id, 'support_reply', 'Vestra support replied', left(trim(p_message), 140),
                    jsonb_build_object('ticket_id', t.id));
  end if;
  return to_jsonb(t);
end $$;

select public._apply_grants();
