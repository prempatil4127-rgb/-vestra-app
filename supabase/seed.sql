-- Development data for Pune. Brands and people are placeholders, not real businesses.
-- Staff test logins (configure these as test numbers with OTP 123456 in Supabase Auth):
--   9000000001 admin            9000000002 Baner store manager   9000000003 Baner store staff
--   9000000004 Baner rider      9000000005 Hinjewadi rider       9000000006 Kesari Studio (brand)
--   9000000007 Hinjewadi store manager

set search_path = public, extensions;

insert into stores (code, name, address, location, opens_at, closes_at) values
  ('PNQ-BAN-01', 'Vestra Baner', 'Baner Road, Baner, Pune 411045',
   st_setsrid(st_makepoint(73.7868, 18.5590), 4326)::geography, '00:00', '24:00'),
  ('PNQ-HJW-01', 'Vestra Hinjewadi', 'Phase 2, Hinjewadi, Pune 411057',
   st_setsrid(st_makepoint(73.7130, 18.5880), 4326)::geography, '00:00', '24:00');

insert into zones (store_id, name, area, delivery_fee, free_delivery_above, rider_eta_min)
select id, case code when 'PNQ-BAN-01' then 'Baner-Balewadi' else 'Hinjewadi-Wakad' end,
       st_buffer(location, 3000)::geography, 2900, 99900, case code when 'PNQ-BAN-01' then 12 else 14 end
from stores;

insert into drone_pads (partner_pad_ref, society, location, max_payload_g, drone_eta_min) values
  ('DEV-PAD-01', 'Megapolis, Hinjewadi Phase 3', st_setsrid(st_makepoint(73.6930, 18.5800), 4326)::geography, 2500, 9);

-- Settings defaults come from the defaults migration; development switches on test mode and drones.
update app_config set value = '"dev"' where key = 'env';
update app_config set value = 'true' where key = 'drone_enabled';

insert into app_config (key, value, is_public) values
  ('staff_invites', '{
     "919000000001": {"role": "admin", "name": "Ananya Deshpande"},
     "919000000002": {"role": "store_manager", "store": "PNQ-BAN-01", "name": "Rohit Kulkarni"},
     "919000000003": {"role": "store_staff", "store": "PNQ-BAN-01", "name": "Sneha Patil"},
     "919000000004": {"role": "rider", "store": "PNQ-BAN-01", "name": "Sameer Shaikh", "kyc": "approved", "vehicle_no": "MH12AB1234"},
     "919000000005": {"role": "rider", "store": "PNQ-HJW-01", "name": "Aditya Jadhav", "kyc": "approved", "vehicle_no": "MH14CD5678"},
     "919000000006": {"role": "brand_user", "brand": "Kesari Studio", "name": "Meera Joshi"},
     "919000000007": {"role": "store_manager", "store": "PNQ-HJW-01", "name": "Kunal More"}
   }', false)
on conflict (key) do update set value = excluded.value;

insert into brands (name, legal_name, commission_pct, status) values
  ('Kesari Studio', 'Kesari Studio LLP', 22, 'approved'),
  ('Monsoon Loom', 'Monsoon Loom Textiles', 20, 'approved'),
  ('Peth Street', 'Peth Street Apparel', 20, 'approved'),
  ('Sahyadri Basics', 'Sahyadri Basics Pvt Ltd', 18, 'approved'),
  ('Glow Ritual', 'Glow Ritual Cosmetics', 25, 'approved'),
  ('Kohl & Co', 'Kohl and Company', 25, 'approved'),
  ('Thread Theory Pune', 'Thread Theory', 20, 'pending');

create temp table seed_products (
  n int, brand text, cat text, title text, gender text, occ text[], fabric text, descr text,
  sizes text[], colours text[], hexes text[], mrp int, price int, gst numeric, weight int, hsn text,
  status product_status default 'live'
);

insert into seed_products (n, brand, cat, title, gender, occ, fabric, descr, sizes, colours, hexes, mrp, price, gst, weight, hsn) values
  (1, 'Kesari Studio', 'women-dresses', 'Satin Slip Dress', 'women', '{party,date}', 'Satin, 100% polyester',
   'Bias-cut midi slip dress with adjustable straps. Fluid and easy to dress up or down.',
   '{XS,S,M,L}', '{Wine}', '{#7A1F3D}', 1999, 1299, 5, 280, '6204'),
  (2, 'Kesari Studio', 'women-coords', 'Mirror-work Kurta Set', 'women', '{festive,haldi}', 'Cotton blend',
   'Straight kurta with hand-finished mirror work and matching straight pants.',
   '{S,M,L,XL}', '{Marigold}', '{#E0A21B}', 2499, 1799, 5, 520, '6204'),
  (3, 'Kesari Studio', 'women-tops', 'Chikankari Cotton Kurti', 'women', '{festive,work}', '100% cotton',
   'Lucknowi-style chikankari on soft cotton. Breathable for Pune afternoons.',
   '{S,M,L,XL}', '{White,Powder Blue}', '{#F4F1EA,#B9CDE0}', 1499, 999, 5, 240, '6206'),
  (4, 'Monsoon Loom', 'women-coords', 'Linen Co-ord Set', 'women', '{brunch,travel}', 'Linen-cotton',
   'Relaxed shirt and drawstring trousers in washed linen.',
   '{S,M,L}', '{Sage,Sand}', '{#9DB39A,#C8B79A}', 2299, 1499, 5, 480, '6204'),
  (5, 'Monsoon Loom', 'women-bottoms', 'Wide-leg Linen Trousers', 'women', '{work,travel}', 'Linen-cotton',
   'High-rise trousers with a soft pleat and side pockets.',
   '{S,M,L,XL}', '{Sand,Charcoal}', '{#C8B79A,#3B3B40}', 1699, 1199, 5, 360, '6204'),
  (6, 'Peth Street', 'men-tees', 'Oversized Graphic Tee', 'unisex', '{casual,college}', '240 GSM cotton',
   'Heavyweight drop-shoulder tee with a Peth Street print.',
   '{S,M,L,XL}', '{Washed Black,Off White}', '{#2A2A2E,#EDE8DD}', 999, 599, 5, 260, '6109'),
  (7, 'Peth Street', 'women-tops', 'Cropped Denim Jacket', 'women', '{party,casual}', '100% cotton denim',
   'Boxy cropped jacket in a mid-blue wash.',
   '{XS,S,M,L}', '{Mid Blue}', '{#4A6A96}', 2499, 1799, 5, 620, '6202'),
  (8, 'Peth Street', 'women-bottoms', 'Cargo Wide-leg Pants', 'women', '{college,casual}', 'Cotton twill',
   'Relaxed cargo pants with utility pockets and an adjustable waist.',
   '{S,M,L}', '{Khaki,Black}', '{#B8A578,#1E1E22}', 1599, 1099, 5, 450, '6204'),
  (9, 'Kesari Studio', 'women-tops', 'Sequin Party Top', 'women', '{party}', 'Georgette with sequins',
   'Sleeveless sequin top with a soft lining.',
   '{XS,S,M}', '{Champagne,Black}', '{#CFB48A,#141416}', 1799, 1199, 5, 220, '6206'),
  (10, 'Monsoon Loom', 'women-dresses', 'Tiered Midi Dress', 'women', '{brunch,date}', '100% cotton',
   'Tiered cotton midi with a square neck and puff sleeves.',
   '{S,M,L}', '{Indigo}', '{#2E3F7F}', 2199, 1599, 5, 380, '6204'),
  (11, 'Sahyadri Basics', 'men-tees', 'Pima Cotton Crew Tee', 'men', '{casual}', 'Pima cotton',
   'Everyday crew neck tee that keeps its shape.',
   '{S,M,L,XL}', '{White,Navy}', '{#F5F5F2,#1F2A44}', 799, 549, 5, 200, '6109'),
  (12, 'Sahyadri Basics', 'men-shirts', 'Oxford Button-down Shirt', 'men', '{work}', 'Cotton oxford',
   'Classic button-down collar shirt for office days.',
   '{M,L,XL}', '{Sky Blue}', '{#A9C4E0}', 1699, 1199, 5, 320, '6205'),
  (13, 'Monsoon Loom', 'men-shirts', 'Linen Short Kurta', 'men', '{festive,haldi}', 'Linen-cotton',
   'Short kurta with a band collar and side slits.',
   '{S,M,L,XL}', '{Ecru}', '{#E6DCC5}', 1899, 1399, 5, 300, '6205'),
  (14, 'Peth Street', 'men-bottoms', 'Relaxed Cargo Joggers', 'men', '{casual,college}', 'Cotton twill',
   'Joggers with cargo pockets and a drawstring waist.',
   '{M,L,XL}', '{Olive}', '{#5B6340}', 1499, 999, 5, 420, '6203'),
  (15, 'Sahyadri Basics', 'men-bottoms', 'Stretch Chinos', 'men', '{work}', 'Cotton with 2% elastane',
   'Slim chinos with a little stretch.',
   '{30,32,34,36}', '{Stone}', '{#B9AE99}', 1999, 1399, 5, 450, '6203'),
  (16, 'Peth Street', 'men-shirts', 'Boxy Resort Shirt', 'men', '{party,brunch}', 'Viscose',
   'Camp-collar shirt with an all-over print.',
   '{M,L,XL}', '{Terracotta}', '{#B4532A}', 1599, 1099, 5, 240, '6205'),
  (17, 'Glow Ritual', 'beauty-lips', 'Matte Lip Tint', 'women', '{party,daily}', null,
   'Lightweight matte tint that lasts through dinner.',
   '{Free}', '{Brick,Mauve,Nude Rose}', '{#B3442F,#9C5C6B,#C98B7F}', 499, 349, 18, 40, '3304'),
  (18, 'Kohl & Co', 'beauty-eyes', 'Smudge-proof Kajal', 'women', '{daily}', null,
   'Deep black kajal that stays put for 12 hours.',
   '{Free}', '{Jet Black}', '{#1A1A1A}', 249, 199, 18, 20, '3304'),
  (19, 'Glow Ritual', 'beauty-skin', 'Sunscreen Gel SPF 50', 'unisex', '{daily}', null,
   'Non-greasy gel sunscreen, 50 ml. No white cast.',
   '{Free}', '{50 ml}', '{#F3E3A0}', 499, 399, 18, 80, '3304'),
  (20, 'Kohl & Co', 'beauty-eyes', 'Liquid Eyeliner', 'women', '{party,daily}', null,
   'Felt-tip liner for a sharp wing.',
   '{Free}', '{Black}', '{#111111}', 399, 299, 18, 20, '3304'),
  (21, 'Glow Ritual', 'beauty-skin', 'Vitamin C Serum', 'unisex', '{daily}', null,
   '10% vitamin C serum, 30 ml.',
   '{Free}', '{30 ml}', '{#F2A541}', 799, 599, 18, 90, '3304'),
  (22, 'Kohl & Co', 'beauty-eyes', 'Glitter Eyeshadow Stick', 'women', '{party}', null,
   'Creamy glitter stick that blends with a fingertip.',
   '{Free}', '{Gold,Rose Gold}', '{#C9A44C,#C98D7A}', 449, 349, 18, 25, '3304');

insert into seed_products (n, brand, cat, title, gender, occ, fabric, descr, sizes, colours, hexes, mrp, price, gst, weight, hsn, status)
values (23, 'Kesari Studio', 'women-tops', 'Bandhani Crop Top', 'women', '{festive,party}', 'Cotton',
        'Hand-tied bandhani crop top with a tie back.', '{S,M,L}', '{Red}', '{#B3262E}', 1299, 899, 5, 180, '6206',
        'in_review');

insert into products (brand_id, category_id, title, description, fabric, gender, occasions, hsn_code, gst_rate, status, created_at)
select b.id, c.id, sp.title, sp.descr, sp.fabric, sp.gender, sp.occ, sp.hsn, sp.gst, sp.status,
       now() - make_interval(days => (sp.n * 3) % 25)
from seed_products sp join brands b on b.name = sp.brand join categories c on c.slug = sp.cat;

insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
select p.id,
       upper(left(regexp_replace(sp.brand, '[^A-Za-z]', '', 'g'), 3)) || '-' || lpad(sp.n::text, 3, '0') || '-'
         || upper(left(regexp_replace(col.colour, '[^A-Za-z0-9]', '', 'g'), 4)) || '-' || sz.size,
       sz.size, col.colour, col.hex, sp.mrp * 100, sp.price * 100,
       '89010' || lpad((sp.n * 100 + col.ord * 10 + sz.ord)::text, 8, '0'), sp.weight
from seed_products sp
join products p on p.title = sp.title
cross join lateral unnest(sp.sizes) with ordinality as sz(size, ord)
cross join lateral unnest(sp.colours, sp.hexes) with ordinality as col(colour, hex, ord);

insert into inventory (store_id, sku_id, on_hand, bin_code)
select st.id, s.id, 2 + abs(hashtext(s.sku_code || st.code)) % 9, 'R' || substr(s.sku_code, 5, 3)
from skus s cross join stores st
join products p on p.id = s.product_id where p.status = 'live';

-- One sold-out size so the app's sold-out state is visible.
update inventory set on_hand = 0
where sku_id = (select s.id from skus s join products p on p.id = s.product_id
                where p.title = 'Satin Slip Dress' and s.size = 'XS')
  and store_id = (select id from stores where code = 'PNQ-BAN-01');

insert into coupons (code, kind, value, min_order, max_discount, uses_left, per_user_limit, valid_to) values
  ('WELCOME100', 'flat', 10000, 79900, null, null, 1, now() + interval '1 year'),
  ('PUNE20', 'percent', 20, 149900, 30000, 500, 3, now() + interval '1 year');

-- A shipment on its way to Baner so the store app's receiving screen has work.
with sh as (
  insert into inbound_shipments (brand_id, store_id, expected_at)
  select b.id, st.id, current_date + 1 from brands b, stores st
  where b.name = 'Kesari Studio' and st.code = 'PNQ-BAN-01'
  returning id
)
insert into inbound_items (shipment_id, sku_id, qty_expected)
select sh.id, s.id, 4 from sh, skus s join products p on p.id = s.product_id
where p.title = 'Satin Slip Dress';

drop table seed_products;
