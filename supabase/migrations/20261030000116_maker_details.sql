-- Who made it, who packed it, who imported it, and where it was made: the law asks for these on every product page
-- (Consumer Protection (E-Commerce) Rules 2020; Legal Metrology (Packaged Commodities) Rules). Brands fill them in on
-- the product form or in the bulk upload. A product can't go to review without the manufacturer, or, when it's made
-- outside India, without the importer.

alter table public.products
  add column country_of_origin text not null default 'India' check (char_length(country_of_origin) between 2 and 60),
  add column manufacturer text check (char_length(manufacturer) <= 400),
  add column packer text check (char_length(packer) <= 400),
  add column importer text check (char_length(importer) <= 400);

-- 20261024000103_no_returns_reasons.sql, plus origin fields.
create or replace function public.brand_save_product(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  bid uuid := _brand((p ->> 'brand_id')::uuid);
  cat uuid := (select id from categories where slug = p ->> 'category_slug');
  pr products;
  s jsonb;
  keep uuid[] := '{}';
  sid uuid;
begin
  if cat is null then
    perform _fail('BAD_CATEGORY', 'Choose a category.');
  end if;
  if char_length(coalesce(trim(p ->> 'title'), '')) not between 3 and 120 then
    perform _fail('BAD_TITLE', 'The title should be 3 to 120 characters.');
  end if;
  if greatest(char_length(p ->> 'manufacturer'), char_length(p ->> 'packer'), char_length(p ->> 'importer')) > 400 then
    perform _fail('BAD_MAKER', 'Keep each name and address under 400 characters.');
  end if;
  if char_length(coalesce(trim(p ->> 'country_of_origin'), 'India')) not between 2 and 60 then
    perform _fail('BAD_COUNTRY', 'Write the country of origin, like India.');
  end if;
  if jsonb_typeof(p -> 'skus') <> 'array' or jsonb_array_length(p -> 'skus') = 0 then
    perform _fail('NO_SIZES', 'Add at least one size and colour.');
  end if;

  begin
    if p ->> 'id' is not null then
      select * into pr from products where id = (p ->> 'id')::uuid and brand_id = bid for update;
      if pr.id is null then
        perform _fail('PRODUCT_NOT_FOUND', 'We couldn''t find that product.');
      end if;
      if pr.status not in ('draft', 'rejected') and not is_ops() then
        perform _fail('LOCKED', 'Products in review or live can only change price and stock here.');
      end if;
      update products set category_id = cat, title = trim(p ->> 'title'), description = p ->> 'description',
        fabric = p ->> 'fabric', care = p ->> 'care', gender = coalesce(p ->> 'gender', 'unisex'),
        occasions = coalesce(array(select jsonb_array_elements_text(p -> 'occasions')), '{}'),
        hsn_code = nullif(p ->> 'hsn_code', ''), gst_rate = coalesce((p ->> 'gst_rate')::numeric, 5),
        no_returns = coalesce((p ->> 'no_returns')::boolean, false),
        country_of_origin = coalesce(nullif(trim(p ->> 'country_of_origin'), ''), 'India'),
        manufacturer = nullif(trim(p ->> 'manufacturer'), ''), packer = nullif(trim(p ->> 'packer'), ''),
        importer = nullif(trim(p ->> 'importer'), ''),
        status = case when status = 'rejected' then 'draft'::product_status else status end
      where id = pr.id returning * into pr;
    else
      insert into products (brand_id, category_id, title, description, fabric, care, gender, occasions, hsn_code, gst_rate,
                            no_returns, country_of_origin, manufacturer, packer, importer)
      values (bid, cat, trim(p ->> 'title'), p ->> 'description', p ->> 'fabric', p ->> 'care',
              coalesce(p ->> 'gender', 'unisex'), coalesce(array(select jsonb_array_elements_text(p -> 'occasions')), '{}'),
              nullif(p ->> 'hsn_code', ''), coalesce((p ->> 'gst_rate')::numeric, 5),
              coalesce((p ->> 'no_returns')::boolean, false),
              coalesce(nullif(trim(p ->> 'country_of_origin'), ''), 'India'), nullif(trim(p ->> 'manufacturer'), ''),
              nullif(trim(p ->> 'packer'), ''), nullif(trim(p ->> 'importer'), ''))
      returning * into pr;
    end if;

    for s in select * from jsonb_array_elements(p -> 'skus') loop
      if coalesce(trim(s ->> 'size'), '') = '' or coalesce(trim(s ->> 'colour'), '') = '' then
        perform _fail('BAD_SKU', 'Every row needs a size and a colour.');
      end if;
      if coalesce((s ->> 'price')::bigint, 0) <= 0 or coalesce((s ->> 'mrp')::bigint, 0) < (s ->> 'price')::bigint then
        perform _fail('BAD_PRICE', 'Price must be above zero and not more than MRP.');
      end if;
      if s ->> 'id' is not null then
        update skus set size = trim(s ->> 'size'), colour = trim(s ->> 'colour'),
          colour_hex = coalesce(nullif(s ->> 'colour_hex', ''), colour_hex), mrp = (s ->> 'mrp')::bigint,
          price = (s ->> 'price')::bigint, barcode = nullif(trim(s ->> 'barcode'), ''),
          weight_g = coalesce((s ->> 'weight_g')::int, weight_g),
          sku_code = coalesce(nullif(upper(trim(s ->> 'sku_code')), ''), sku_code)
        where id = (s ->> 'id')::uuid and product_id = pr.id returning id into sid;
        if sid is null then
          perform _fail('BAD_SKU', 'One of the sizes doesn''t belong to this product.');
        end if;
      else
        insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
        values (pr.id, coalesce(nullif(upper(trim(s ->> 'sku_code')), ''),
                                _sku_code(pr.id, trim(s ->> 'colour'), trim(s ->> 'size'))),
                trim(s ->> 'size'), trim(s ->> 'colour'), coalesce(nullif(s ->> 'colour_hex', ''), '#888888'),
                (s ->> 'mrp')::bigint, (s ->> 'price')::bigint, nullif(trim(s ->> 'barcode'), ''),
                coalesce((s ->> 'weight_g')::int, 300))
        returning id into sid;
      end if;
      keep := keep || sid;
    end loop;
    if pr.status = 'draft' then
      delete from skus where product_id = pr.id and not (id = any (keep));
    end if;
  exception
    when unique_violation then
      perform _fail('DUPLICATE_CODE', 'Another product already uses one of these SKU codes or barcodes, or a size and colour repeats.');
    when check_violation then
      perform _fail('BAD_VALUE', 'Check the colour code (like #A83A4E), HSN code and GST rate.');
  end;
  return (select x from jsonb_array_elements(brand_products(bid)) x where x ->> 'id' = pr.id::text);
end $$;

-- 20261024000103_no_returns_reasons.sql, plus origin fields.
create or replace function public.brand_products(p_brand uuid default null, p_status public.product_status default null)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.id, 'title', p.title, 'status', p.status, 'review_note', p.review_note, 'category_slug', c.slug,
    'category', c.name, 'description', p.description, 'fabric', p.fabric, 'care', p.care, 'gender', p.gender,
    'occasions', p.occasions, 'hsn_code', p.hsn_code, 'gst_rate', p.gst_rate, 'no_returns', p.no_returns, 'updated_at', p.updated_at,
    'country_of_origin', p.country_of_origin, 'manufacturer', p.manufacturer, 'packer', p.packer, 'importer', p.importer,
    'images', (select coalesce(jsonb_agg(file_path order by sort), '[]') from product_images where product_id = p.id),
    'skus', (select coalesce(jsonb_agg(jsonb_build_object(
               'id', s.id, 'sku_code', s.sku_code, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
               'mrp', s.mrp, 'price', s.price, 'barcode', s.barcode, 'weight_g', s.weight_g, 'is_active', s.is_active,
               'stock', (select coalesce(sum(on_hand - reserved), 0) from inventory where sku_id = s.id))
               order by s.colour, _size_rank(s.size)), '[]')
             from skus s where s.product_id = p.id))
    order by p.updated_at desc), '[]')
    from products p join categories c on c.id = p.category_id
    where p.brand_id = bid and (p_status is null or p.status = p_status));
end $$;

-- 20261008000005_console.sql, plus the manufacturer / importer check.
create or replace function public.brand_submit_product(p_product uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare bid uuid := _brand(null);
  pr products;
begin
  select * into pr from products where id = p_product and brand_id in (select my_brand_ids());
  -- The law asks for these on every product page (Consumer Protection (E-Commerce) Rules, Legal Metrology).
  if pr.id is not null and pr.manufacturer is null then
    perform _fail('NEED_MAKER', 'Add the manufacturer''s name and address before sending this for review.');
  end if;
  if pr.id is not null and pr.importer is null and lower(pr.country_of_origin) <> 'india' then
    perform _fail('NEED_IMPORTER', 'Made outside India: add the importer''s name and address.');
  end if;
  update products set status = 'in_review', review_note = null
  where id = p_product and brand_id in (select my_brand_ids()) and status = 'draft'
    and exists (select 1 from skus where product_id = p_product);
  if not found then
    perform _fail('CANNOT_SUBMIT', 'Only drafts with at least one size can be sent for review.');
  end if;
  return jsonb_build_object('status', 'in_review', 'brand_id', bid);
end $$;

-- 20261008000005_console.sql, plus origin columns.
create or replace function public.brand_bulk_import(p_rows jsonb, p_brand uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  bid uuid := _brand(p_brand);
  errs jsonb := '[]';
  r jsonb;
  n int := 0;
  seen_codes text[] := '{}';
  seen_barcodes text[] := '{}';
  money text := '^[0-9]+(\.[0-9]{1,2})?$';
  g record;
  pid uuid;
  nprod int := 0;
  nsku int := 0;
  code text;
begin
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    perform _fail('EMPTY_FILE', 'The file has no rows.');
  end if;
  if jsonb_array_length(p_rows) > 1000 then
    perform _fail('FILE_TOO_BIG', 'Upload up to 1,000 rows at a time.');
  end if;

  for r in select * from jsonb_array_elements(p_rows) loop
    n := n + 1;
    if char_length(coalesce(trim(r ->> 'title'), '')) not between 3 and 120 then
      errs := errs || jsonb_build_object('row', n, 'field', 'title', 'message', 'Title should be 3 to 120 characters.');
    end if;
    if not exists (select 1 from categories where slug = r ->> 'category_slug') then
      errs := errs || jsonb_build_object('row', n, 'field', 'category_slug', 'message', 'Unknown category.');
    end if;
    if coalesce(trim(r ->> 'size'), '') = '' or coalesce(trim(r ->> 'colour'), '') = '' then
      errs := errs || jsonb_build_object('row', n, 'field', 'size', 'message', 'Size and colour are required.');
    end if;
    if coalesce(r ->> 'mrp', '') !~ money or coalesce(r ->> 'price', '') !~ money then
      errs := errs || jsonb_build_object('row', n, 'field', 'price', 'message', 'MRP and price must be numbers like 1299 or 1299.50.');
    elsif (r ->> 'price')::numeric <= 0 or (r ->> 'price')::numeric > (r ->> 'mrp')::numeric then
      errs := errs || jsonb_build_object('row', n, 'field', 'price', 'message', 'Price must be above zero and not more than MRP.');
    end if;
    if coalesce(r ->> 'colour_hex', '') <> '' and r ->> 'colour_hex' !~ '^#[0-9A-Fa-f]{6}$' then
      errs := errs || jsonb_build_object('row', n, 'field', 'colour_hex', 'message', 'Colour code should look like #A83A4E.');
    end if;
    if coalesce(r ->> 'hsn_code', '') <> '' and r ->> 'hsn_code' !~ '^[0-9]{4,8}$' then
      errs := errs || jsonb_build_object('row', n, 'field', 'hsn_code', 'message', 'HSN code should be 4 to 8 digits.');
    end if;
    if coalesce(r ->> 'gst_rate', '') <> '' and (r ->> 'gst_rate' !~ money or (r ->> 'gst_rate')::numeric > 28) then
      errs := errs || jsonb_build_object('row', n, 'field', 'gst_rate', 'message', 'GST rate should be between 0 and 28.');
    end if;
    if coalesce(r ->> 'weight_g', '') <> '' and r ->> 'weight_g' !~ '^[1-9][0-9]{0,4}$' then
      errs := errs || jsonb_build_object('row', n, 'field', 'weight_g', 'message', 'Weight should be grams, like 250.');
    end if;
    if coalesce(r ->> 'gender', '') <> '' and r ->> 'gender' not in ('women', 'men', 'unisex') then
      errs := errs || jsonb_build_object('row', n, 'field', 'gender', 'message', 'Gender should be women, men or unisex.');
    end if;
    if greatest(char_length(r ->> 'manufacturer'), char_length(r ->> 'packer'), char_length(r ->> 'importer')) > 400 then
      errs := errs || jsonb_build_object('row', n, 'field', 'manufacturer', 'message', 'Keep each name and address under 400 characters.');
    end if;
    code := nullif(upper(trim(r ->> 'sku_code')), '');
    if code is not null then
      if code = any (seen_codes) or exists (select 1 from skus where sku_code = code) then
        errs := errs || jsonb_build_object('row', n, 'field', 'sku_code', 'message', 'This SKU code is already used.');
      end if;
      seen_codes := seen_codes || code;
    end if;
    if nullif(trim(r ->> 'barcode'), '') is not null then
      if trim(r ->> 'barcode') = any (seen_barcodes) or exists (select 1 from skus where barcode = trim(r ->> 'barcode')) then
        errs := errs || jsonb_build_object('row', n, 'field', 'barcode', 'message', 'This barcode is already used.');
      end if;
      seen_barcodes := seen_barcodes || trim(r ->> 'barcode');
    end if;
  end loop;

  if jsonb_array_length(errs) > 0 then
    return jsonb_build_object('ok', false, 'errors', (select jsonb_agg(e) from (select e from jsonb_array_elements(errs) e limit 100) t));
  end if;

  begin
    for g in
      select lower(trim(x ->> 'title')) as k, x ->> 'category_slug' as slug, jsonb_agg(x) as rows
      from jsonb_array_elements(p_rows) x group by 1, 2
    loop
      r := g.rows -> 0;
      insert into products (brand_id, category_id, title, description, fabric, care, gender, occasions, hsn_code, gst_rate,
                            country_of_origin, manufacturer, packer, importer)
      values (bid, (select id from categories where slug = g.slug), trim(r ->> 'title'), nullif(r ->> 'description', ''),
              nullif(r ->> 'fabric', ''), nullif(r ->> 'care', ''), coalesce(nullif(r ->> 'gender', ''), 'unisex'),
              coalesce(array(select trim(o) from unnest(regexp_split_to_array(coalesce(r ->> 'occasions', ''), '[|,]')) o
                             where trim(o) <> ''), '{}'),
              nullif(r ->> 'hsn_code', ''), coalesce(nullif(r ->> 'gst_rate', '')::numeric, 5),
              coalesce(nullif(trim(r ->> 'country_of_origin'), ''), 'India'), nullif(trim(r ->> 'manufacturer'), ''),
              nullif(trim(r ->> 'packer'), ''), nullif(trim(r ->> 'importer'), ''))
      returning id into pid;
      nprod := nprod + 1;
      insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
      select pid, coalesce(nullif(upper(trim(x ->> 'sku_code')), ''), _sku_code(pid, trim(x ->> 'colour'), trim(x ->> 'size'))),
             trim(x ->> 'size'), trim(x ->> 'colour'), coalesce(nullif(x ->> 'colour_hex', ''), '#888888'),
             round((x ->> 'mrp')::numeric * 100)::bigint, round((x ->> 'price')::numeric * 100)::bigint,
             nullif(trim(x ->> 'barcode'), ''), coalesce(nullif(x ->> 'weight_g', '')::int, 300)
      from jsonb_array_elements(g.rows) x;
      nsku := nsku + jsonb_array_length(g.rows);
    end loop;
  exception when unique_violation then
    perform _fail('DUPLICATE_CODE', 'A size and colour repeats for the same product, or a code is already used.');
  end;
  return jsonb_build_object('ok', true, 'products', nprod, 'skus', nsku);
end $$;

-- 20261029000111_product_best_price.sql, plus origin.
create or replace function public.product_detail(p_product uuid, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'fabric', p.fabric, 'care', p.care,
    'gender', p.gender, 'occasions', p.occasions, 'status', p.status, 'is_express', p.is_express, 'brand', b.name, 'brand_id', b.id, 'no_returns', p.no_returns, 'reactions', _reactions_json(p.id), 'category', c.name,
    'category_slug', c.slug, 'size_chart', _size_chart(c.id), 'rating', _rating(p.id), 'tryon', p.tryon_image is not null,
    'tryon_image', p.tryon_image, 'tryon_category', p.tryon_category,
    'origin', jsonb_build_object('country', p.country_of_origin, 'manufacturer', p.manufacturer, 'packer', p.packer,
                                 'importer', p.importer),
    'images', (select coalesce(jsonb_agg(i.file_path order by i.sort), '[]') from product_images i where i.product_id = p.id),
    'skus', (select coalesce(jsonb_agg(jsonb_build_object(
               'id', s.id, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex, 'price', s.price,
               'mrp', s.mrp, 'available', least(greatest(coalesce(v.on_hand - v.reserved, 0), 0), 5),
               'alert', exists (select 1 from stock_alerts a where a.sku_id = s.id and a.store_id = p_store and a.user_id = _uid()),
               'best', _best_price(_uid(), s.price))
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
