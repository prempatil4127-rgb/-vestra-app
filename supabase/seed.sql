-- Development data for Pune. Brands and people are placeholders, not real businesses.
-- Staff test logins (configure these as test numbers with OTP 123456 in Supabase Auth):
--   9000000001 admin            9000000002 Baner store manager   9000000003 Baner store staff
--   9000000004 Baner rider      9000000005 Hinjewadi rider       9000000006 Kesari Studio (brand)
--   9000000007 Hinjewadi store manager   9000000008 new Baner rider, documents not uploaded yet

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
-- Local dev: stores stay open with no rider online, so the customer app works without a rider signed in.
update app_config set value = 'false' where key = 'load_pause_no_riders';
-- Local dev and tests: one shopper places many orders a minute (checkout_limit.test.mjs sets the real limits).
update app_config set value = '1000' where key in ('order_rate_per_min', 'order_rate_per_hour', 'quote_rate_per_min',
                                                   'drop_rate_per_min');

insert into app_config (key, value, is_public) values
  ('staff_invites', '{
     "919000000001": {"role": "admin", "name": "Ananya Deshpande"},
     "919000000002": {"role": "store_manager", "store": "PNQ-BAN-01", "name": "Rohit Kulkarni"},
     "919000000003": {"role": "store_staff", "store": "PNQ-BAN-01", "name": "Sneha Patil"},
     "919000000004": {"role": "rider", "store": "PNQ-BAN-01", "name": "Sameer Shaikh", "kyc": "approved", "vehicle_no": "MH12AB1234"},
     "919000000005": {"role": "rider", "store": "PNQ-HJW-01", "name": "Aditya Jadhav", "kyc": "approved", "vehicle_no": "MH14CD5678"},
     "919000000006": {"role": "brand_user", "brand": "Kesari Studio", "name": "Meera Joshi"},
     "919000000007": {"role": "store_manager", "store": "PNQ-HJW-01", "name": "Kunal More"},
     "919000000008": {"role": "rider", "store": "PNQ-BAN-01", "name": "Imran Sayyed"}
   }', false)
on conflict (key) do update set value = excluded.value;

insert into brands (name, legal_name, commission_pct, status) values
  ('Kesari Studio', 'Kesari Studio LLP', 22, 'approved'),
  ('Monsoon Loom', 'Monsoon Loom Textiles', 20, 'approved'),
  ('Peth Street', 'Peth Street Apparel', 20, 'approved'),
  ('Sahyadri Basics', 'Sahyadri Basics Pvt Ltd', 18, 'approved'),
  ('Glow Ritual', 'Glow Ritual Cosmetics', 25, 'approved'),
  ('Kohl & Co', 'Kohl and Company', 25, 'approved'),
  ('Thread Theory Pune', 'Thread Theory', 20, 'pending'),
  ('Aangan Home', 'Aangan Home Decor LLP', 18, 'approved'),
  ('Zari Lane', 'Zari Lane Handlooms', 20, 'approved'),
  ('Mojri Mill', 'Mojri Mill Crafts', 20, 'approved'),
  ('Chandni Jewels', 'Chandni Jewels LLP', 22, 'approved');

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
   '{Free}', '{Gold,Rose Gold}', '{#C9A44C,#C98D7A}', 449, 349, 18, 25, '3304'),
  (24, 'Aangan Home', 'home-furnishing', 'Hand-block Print Cushion Cover', 'unisex', '{}', '100% cotton',
   'Sanganeri hand-block print with a hidden zip. Fits a 16 x 16 inch insert.',
   '{Free}', '{Indigo,Rust}', '{#2E3F7F,#B4532A}', 699, 499, 12, 250, '6304'),
  (25, 'Aangan Home', 'home-furnishing', 'Handloom Cotton Throw', 'unisex', '{}', 'Handloom cotton',
   'Soft woven throw with tasselled ends. 50 x 60 inches.',
   '{Free}', '{Ivory,Charcoal}', '{#EFE8DA,#3B3B40}', 1999, 1499, 12, 700, '6301'),
  (26, 'Aangan Home', 'home-fragrance', 'Sandalwood Soy Candle', 'unisex', '{festive}', 'Soy wax, cotton wick',
   'Hand-poured in a reusable glass jar. Burns for about 35 hours.',
   '{Free}', '{Sandalwood,Mogra}', '{#C8A27A,#F1EBDD}', 899, 649, 18, 380, '3406'),
  (27, 'Aangan Home', 'home-fragrance', 'Mogra Reed Diffuser', 'unisex', '{}', null,
   '100 ml diffuser with rattan reeds. Scents a room for about six weeks.',
   '{Free}', '{Mogra}', '{#EDE6D6}', 1199, 849, 18, 420, '3307'),
  (28, 'Aangan Home', 'home-accents', 'Terracotta Bud Vase Set', 'unisex', '{}', 'Terracotta',
   'Set of three hand-thrown bud vases.',
   '{Free}', '{Terracotta}', '{#B4532A}', 799, 549, 12, 650, '6912'),
  (29, 'Aangan Home', 'home-accents', 'Ceramic Planter', 'unisex', '{}', 'Glazed ceramic',
   'Matte glazed 6 inch planter with a drainage hole and saucer.',
   '{Free}', '{White,Sage}', '{#F2F0EA,#9DB39A}', 999, 699, 12, 900, '6912'),
  (30, 'Aangan Home', 'home-accents', 'Brass Diya Pair', 'unisex', '{festive}', 'Brass',
   'A pair of hand-polished brass diyas for puja and festive evenings.',
   '{Free}', '{Brass}', '{#C9A44C}', 599, 449, 12, 300, '7419'),
  (31, 'Aangan Home', 'home-accents', 'Macramé Wall Hanging', 'unisex', '{}', 'Cotton cord',
   'Hand-knotted wall hanging on a wooden dowel. 60 cm wide.',
   '{Free}', '{Natural}', '{#E6DCC5}', 1499, 999, 12, 450, '5609');

insert into seed_products (n, brand, cat, title, gender, occ, fabric, descr, sizes, colours, hexes, mrp, price, gst, weight, hsn, status)
values (23, 'Kesari Studio', 'women-tops', 'Bandhani Crop Top', 'women', '{festive,party}', 'Cotton',
        'Hand-tied bandhani crop top with a tie back.', '{S,M,L}', '{Red}', '{#B3262E}', 1299, 899, 5, 180, '6206',
        'in_review');


-- More of the catalog: sarees, lehengas, ethnic sets, denim, footwear, jewellery, beauty and festive home decor,
-- so search in Hindi, Hinglish, Marathi and Tamil has real things to find. Their search tags come from the
-- dictionary on insert; the tagging jobs stay queued for the search worker (AI) to enrich.
insert into seed_products (n, brand, cat, title, gender, occ, fabric, descr, sizes, colours, hexes, mrp, price, gst, weight, hsn) values
  (32, 'Zari Lane', 'women-sarees-silk', 'Red Banarasi Silk Saree', 'women', '{festive}', 'Silk with zari',
   'Handwoven Banarasi silk with gold zari buttis and a rich pallu. Comes with an unstitched blouse piece.',
   '{Free}', '{Red}', '{#A4161A}', 6999, 4999, 5, 750, '5007'),
  (33, 'Zari Lane', 'women-sarees-silk', 'Paithani Silk Saree', 'women', '{festive}', 'Silk',
   'Yeola-style Paithani with a peacock pallu and a woven border.',
   '{Free}', '{Peacock Green,Purple}', '{#0F6B5C,#5B2A86}', 9999, 7499, 5, 800, '5007'),
  (34, 'Monsoon Loom', 'women-sarees-cotton', 'Handloom Cotton Saree', 'women', '{work,festive}', '100% cotton',
   'Soft handloom cotton with a contrast temple border. Breathable for long days.',
   '{Free}', '{Mustard,Teal}', '{#D4A017,#1F7A7A}', 2199, 1499, 5, 550, '5208'),
  (35, 'Kesari Studio', 'women-sarees-georgette', 'Georgette Party Saree', 'women', '{party}', 'Georgette',
   'Lightweight georgette with a sequin border. Drapes easily and packs flat.',
   '{Free}', '{Purple,Black}', '{#5B2A86,#151515}', 3299, 2299, 5, 450, '5407'),
  (36, 'Zari Lane', 'women-sarees-ready', 'Pre-draped Ruffle Saree', 'women', '{party,festive}', 'Georgette',
   'Ready-to-wear saree with ruffled pleats. On in two minutes, no pins needed.',
   '{S,M,L}', '{Pink}', '{#E46A92}', 3999, 2799, 5, 500, '6204'),
  (37, 'Zari Lane', 'women-lehengas', 'Embroidered Bridal Lehenga', 'women', '{festive}', 'Raw silk with zardozi',
   'Hand-embroidered raw silk lehenga with a net dupatta and a stitched blouse.',
   '{S,M,L}', '{Red}', '{#A4161A}', 18999, 14999, 5, 2200, '6204'),
  (38, 'Kesari Studio', 'women-lehengas', 'Mirror-work Lehenga Set', 'women', '{festive,party}', 'Cotton silk',
   'Flared lehenga with mirror work, a crop blouse and a matching dupatta.',
   '{S,M,L}', '{Yellow,Pink}', '{#E3B505,#D6246E}', 7999, 5499, 5, 1400, '6204'),
  (39, 'Zari Lane', 'women-kurtas-dupattas', 'Chanderi Zari Dupatta', 'women', '{festive}', 'Chanderi silk cotton',
   'Sheer chanderi dupatta with a gold zari border.',
   '{Free}', '{Ivory,Gold}', '{#EFE8DA,#C9A44C}', 1499, 999, 5, 180, '6214'),
  (40, 'Kesari Studio', 'women-kurtas-dupattas', 'Phulkari Dupatta', 'women', '{haldi,festive}', 'Cotton',
   'Bright Phulkari embroidery on soft cotton. Lifts a plain kurta.',
   '{Free}', '{Orange}', '{#E8702A}', 1799, 1199, 5, 220, '6214'),
  (41, 'Kesari Studio', 'women-kurtas-kurtas', 'Straight Cotton Kurta', 'women', '{work,daily}', '100% cotton',
   'Everyday straight kurta with side slits and pockets.',
   '{S,M,L,XL}', '{Pink,Indigo}', '{#E8A0B4,#2E3F7F}', 1299, 899, 5, 260, '6206'),
  (42, 'Monsoon Loom', 'women-kurtas-kurtis', 'Block-print Cotton Kurti', 'women', '{casual,work}', '100% cotton',
   'Hand block-printed short kurti in breathable cotton.',
   '{S,M,L,XL}', '{Blue}', '{#3B5BA5}', 999, 699, 5, 200, '6206'),
  (43, 'Kesari Studio', 'women-kurtas-sets', 'Palazzo Kurta Set', 'women', '{haldi,festive}', 'Rayon',
   'Yellow kurta with gota detailing, flared palazzos and a light dupatta.',
   '{S,M,L,XL}', '{Yellow}', '{#E3B505}', 2699, 1899, 5, 520, '6204'),
  (44, 'Kesari Studio', 'women-kurtas-sets', 'Red Embroidered Kurta Set', 'women', '{festive}', 'Cotton silk',
   'Red kurta with thread embroidery, straight pants and a floral dupatta.',
   '{S,M,L}', '{Red}', '{#B3262E}', 2999, 2199, 5, 540, '6204'),
  (45, 'Monsoon Loom', 'women-kurtas-bottoms', 'Cotton Churidar', 'women', '{daily,work}', 'Cotton with stretch',
   'Fitted churidar with a drawstring waist. Pairs with any kurta.',
   '{S,M,L,XL}', '{Black,White}', '{#151515,#F4F1EA}', 799, 549, 5, 180, '6204'),
  (46, 'Peth Street', 'women-coords', 'Printed Co-ord Set', 'women', '{brunch,travel}', 'Viscose',
   'Relaxed shirt and wide trousers in a floral print.',
   '{S,M,L}', '{Pink}', '{#E46A92}', 2299, 1599, 5, 420, '6204'),
  (47, 'Peth Street', 'women-jeans-straight', 'High-rise Straight Jeans', 'women', '{casual,college}', 'Cotton denim',
   'Rigid denim, high rise, straight leg. Softens with every wash.',
   '{26,28,30,32}', '{Mid Blue}', '{#4A6A96}', 2299, 1599, 5, 600, '6204'),
  (48, 'Peth Street', 'women-jeans-wide', 'Wide-leg Jeans', 'women', '{casual,college}', 'Cotton denim',
   'Relaxed wide-leg jeans in a light wash.',
   '{26,28,30,32}', '{Light Blue}', '{#9DB7D5}', 2499, 1699, 5, 650, '6204'),
  (49, 'Sahyadri Basics', 'women-shirts', 'Classic White Shirt', 'women', '{work}', 'Cotton poplin',
   'Crisp cotton shirt with a relaxed fit. Office to dinner.',
   '{XS,S,M,L}', '{White}', '{#F5F5F2}', 1499, 999, 5, 220, '6206'),
  (50, 'Peth Street', 'women-tees', 'Ribbed Crop Tee', 'women', '{casual,college}', 'Cotton rib',
   'Fitted ribbed crop tee. Wear it with high-rise jeans.',
   '{XS,S,M,L}', '{White,Black}', '{#F5F5F2,#151515}', 699, 449, 5, 150, '6109'),
  (51, 'Peth Street', 'women-jackets', 'Short Puffer Jacket', 'women', '{travel}', 'Nylon with polyester fill',
   'Light, warm puffer for Lonavala weekends and Delhi winters.',
   '{S,M,L}', '{White,Black}', '{#F5F5F2,#151515}', 3499, 2499, 5, 600, '6202'),
  (52, 'Kesari Studio', 'women-dresses-bodycon', 'Black Bodycon Dress', 'women', '{party,date}', 'Stretch crepe',
   'Midi bodycon with a square neck. Holds its shape all night.',
   '{XS,S,M,L}', '{Black}', '{#151515}', 1999, 1399, 5, 300, '6204'),
  (53, 'Monsoon Loom', 'women-dresses-maxi', 'Floral Maxi Dress', 'women', '{brunch,travel}', 'Viscose',
   'Flowing floral maxi with a tie waist and flutter sleeves.',
   '{S,M,L}', '{Yellow,Blue}', '{#E3B505,#3B5BA5}', 2299, 1599, 5, 380, '6204'),
  (54, 'Sahyadri Basics', 'men-jeans-slim', 'Slim Fit Dark Jeans', 'men', '{casual,work}', 'Cotton denim with stretch',
   'Dark indigo slim jeans with a little stretch.',
   '{30,32,34,36}', '{Dark Blue}', '{#1F2A44}', 2499, 1699, 5, 650, '6203'),
  (55, 'Monsoon Loom', 'men-shirts-casual', 'Pure Linen Shirt', 'men', '{work,brunch}', '100% linen',
   'Breathable linen shirt with a soft collar. Gets better with wear.',
   '{M,L,XL}', '{White,Sky Blue}', '{#F5F5F2,#A9C4E0}', 2299, 1599, 5, 260, '6205'),
  (56, 'Sahyadri Basics', 'men-tees-polo', 'Pique Polo T-shirt', 'men', '{casual,work}', 'Cotton pique',
   'Classic pique polo with a two-button placket.',
   '{S,M,L,XL}', '{Navy,Black}', '{#1F2A44,#151515}', 999, 699, 5, 240, '6105'),
  (57, 'Peth Street', 'men-jackets', 'Brown Bomber Jacket', 'men', '{casual,party}', 'Nylon',
   'Lightweight bomber with ribbed cuffs and a zip pocket.',
   '{M,L,XL}', '{Brown}', '{#6B4A2F}', 3299, 2299, 5, 650, '6201'),
  (58, 'Monsoon Loom', 'men-kurtas-sets', 'Cotton Kurta Pyjama Set', 'men', '{festive}', '100% cotton',
   'Straight kurta with a mandarin collar and matching pyjama.',
   '{S,M,L,XL}', '{Blue,White}', '{#3B5BA5,#F5F5F2}', 2499, 1799, 5, 480, '6203'),
  (59, 'Zari Lane', 'men-kurtas-sherwanis', 'Embroidered Cream Sherwani', 'men', '{festive}', 'Art silk',
   'Thread-embroidered sherwani with a churidar. Made for the baraat.',
   '{M,L,XL}', '{Cream}', '{#EDE3C8}', 14999, 10999, 5, 1600, '6203'),
  (60, 'Zari Lane', 'men-kurtas-nehru', 'Silk Nehru Jacket', 'men', '{festive}', 'Art silk',
   'Sleeveless Nehru jacket with a mandarin collar. Wear it over any kurta.',
   '{M,L,XL}', '{Blue}', '{#2E3F7F}', 2999, 1999, 5, 400, '6203'),
  (61, 'Sahyadri Basics', 'men-sweaters', 'Crew Neck Sweatshirt', 'men', '{casual,travel}', 'Cotton fleece',
   'Brushed fleece sweatshirt for cool mornings.',
   '{M,L,XL}', '{Yellow,Black}', '{#E3B505,#151515}', 1599, 1099, 5, 420, '6110'),
  (62, 'Mojri Mill', 'footwear-flats', 'Embroidered Juttis', 'women', '{festive}', 'Leather with thread work',
   'Hand-embroidered Punjabi juttis with a cushioned sole.',
   '{36,37,38,39,40}', '{Teal,Orange}', '{#1F7A7A,#E8702A}', 1499, 999, 5, 400, '6403'),
  (63, 'Mojri Mill', 'footwear-sandals', 'Kolhapuri Leather Chappals', 'unisex', '{casual,festive}', 'Vegetable-tanned leather',
   'Hand-stitched Kolhapuris from Maharashtra. They soften to your feet.',
   '{6,7,8,9,10}', '{Tan}', '{#A0522D}', 1299, 899, 5, 500, '6403'),
  (64, 'Mojri Mill', 'footwear-sneakers', 'White Canvas Sneakers', 'unisex', '{casual,college}', 'Canvas',
   'Clean low-top canvas sneakers with a rubber sole.',
   '{6,7,8,9,10}', '{White}', '{#F5F5F2}', 1999, 1399, 5, 700, '6404'),
  (65, 'Chandni Jewels', 'jewellery-earrings-jhumkas', 'Oxidised Silver Jhumkas', 'women', '{festive,daily}', 'Oxidised brass',
   'Bell-shaped jhumkas with tiny ghungroo drops. Light on the ears.',
   '{Free}', '{Silver}', '{#A8A9AD}', 699, 449, 3, 40, '7117'),
  (66, 'Chandni Jewels', 'jewellery-bangles', 'Glass Bangles Set of 12', 'women', '{festive}', 'Glass',
   'Classic glass bangles with gold edging. Set of 12.',
   '{2.4,2.6,2.8}', '{Red,Green}', '{#B3262E,#2E7D32}', 399, 249, 3, 180, '7018'),
  (67, 'Chandni Jewels', 'jewellery-necklaces', 'Kundan Choker Necklace', 'women', '{festive}', 'Gold-plated brass with kundan stones',
   'Kundan choker with matching earrings and an adjustable cord.',
   '{Free}', '{Gold}', '{#C9A44C}', 2499, 1699, 3, 120, '7117'),
  (68, 'Mojri Mill', 'accessories-bags-clutches', 'Beaded Potli Bag', 'women', '{festive}', 'Silk with beadwork',
   'Drawstring potli with bead tassels. Fits a phone and a lipstick.',
   '{Free}', '{Silver}', '{#A8A9AD}', 999, 699, 12, 150, '4202'),
  (69, 'Sahyadri Basics', 'accessories-bags-totes', 'Canvas Tote Bag', 'unisex', '{daily,college}', 'Cotton canvas',
   'Sturdy canvas tote with an inner pocket. Carries a laptop.',
   '{Free}', '{Natural}', '{#E6DCC5}', 699, 449, 12, 300, '4202'),
  (70, 'Kohl & Co', 'beauty-eyes-liner', 'Ayurvedic Kajal Pencil', 'women', '{daily}', null,
   'Twist-up kajal with almond oil and camphor. Smudge-free for 10 hours.',
   '{Free}', '{Black}', '{#111111}', 299, 229, 18, 15, '3304'),
  (71, 'Glow Ritual', 'beauty-lips-lipstick', 'Creamy Matte Lipstick', 'women', '{party,daily}', null,
   'Creamy matte bullet that stays soft. Rich colour in one swipe.',
   '{Free}', '{Classic Red,Berry,Nude}', '{#B01E2F,#7B2D4A,#C98B7F}', 699, 499, 18, 30, '3304'),
  (72, 'Glow Ritual', 'beauty-nails', 'Gel Finish Nail Paint', 'women', '{party,daily}', null,
   'Glossy gel-look nail paint, chip-resistant for 7 days. 9 ml.',
   '{Free}', '{Red,Pink,Nude}', '{#C21E2B,#E46A92,#D9B8A6}', 299, 199, 18, 40, '3304'),
  (73, 'Glow Ritual', 'beauty-skin-sunscreen', 'Mineral Sunscreen SPF 30', 'unisex', '{daily}', null,
   'Zinc-based mineral sunscreen for sensitive skin. 50 ml.',
   '{Free}', '{50 ml}', '{#F3E9D2}', 599, 449, 18, 80, '3304'),
  (74, 'Glow Ritual', 'beauty-body', 'Natural Mehendi Cones (Pack of 6)', 'women', '{haldi,festive}', null,
   'Fresh henna cones with no added chemicals. A dark stain in 6 hours.',
   '{Free}', '{Pack of 6}', '{#6B4A2F}', 199, 149, 5, 150, '1404'),
  (75, 'Kohl & Co', 'beauty-face', 'Velvet Bindi Pack', 'women', '{daily,festive}', null,
   'Assorted velvet bindis in three sizes with skin-safe glue. 120 pieces.',
   '{Free}', '{Maroon}', '{#7A1F3D}', 99, 79, 18, 10, '9615'),
  (76, 'Glow Ritual', 'beauty-skin-cleanser', 'Neem Tulsi Face Wash', 'unisex', '{daily}', null,
   'Gentle gel face wash with neem and tulsi for oily skin. 100 ml.',
   '{Free}', '{100 ml}', '{#9DB39A}', 349, 279, 18, 120, '3304'),
  (77, 'Kohl & Co', 'beauty-fragrance-perfume', 'Rose Attar Roll-on', 'unisex', '{festive,daily}', null,
   'Alcohol-free rose attar in a roll-on. A drop lasts all day. 10 ml.',
   '{Free}', '{10 ml}', '{#E8A0B4}', 899, 699, 18, 60, '3303'),
  (78, 'Aangan Home', 'home-lighting-diyas', 'Hand-painted Clay Diyas (Set of 12)', 'unisex', '{festive}', 'Terracotta',
   'Hand-painted terracotta diyas for Diwali. Fill with oil or ghee and a cotton wick.',
   '{Free}', '{Terracotta}', '{#B4532A}', 299, 199, 12, 900, '6912'),
  (79, 'Aangan Home', 'home-accents-showpieces', 'Marigold Door Toran', 'unisex', '{festive}', 'Fabric flowers on cotton cord',
   'Reusable marigold and mango-leaf toran for the main door. 40 inches.',
   '{Free}', '{Orange}', '{#E8702A}', 699, 449, 12, 250, '6702'),
  (80, 'Aangan Home', 'home-accents-showpieces', 'Rangoli Colours Box', 'unisex', '{festive}', null,
   'Ten bright rangoli colours in shaker bottles, with two stencils.',
   '{Free}', '{Multicolour}', '{#D6246E}', 399, 299, 18, 700, '3212'),
  (81, 'Aangan Home', 'home-furnishing-cushions', 'Velvet Cushion Covers (Set of 2)', 'unisex', '{festive}', 'Cotton velvet',
   'Plush velvet covers with a hidden zip. Fits 16 x 16 inch inserts.',
   '{Free}', '{Emerald,Mustard}', '{#0F6B5C,#D4A017}', 999, 699, 12, 350, '6304'),
  (82, 'Aangan Home', 'home-fragrance-candles', 'Vanilla Pillar Candles (Set of 3)', 'unisex', '{festive,date}', 'Soy-paraffin blend',
   'Vanilla-scented pillar candles in three heights. About 30 hours each.',
   '{Free}', '{White}', '{#F2F0EA}', 799, 549, 18, 900, '3406'),
  (83, 'Aangan Home', 'home-accents-vases', 'White Ceramic Flower Vase', 'unisex', '{}', 'Glazed ceramic',
   'Tall matte white vase for fresh or dried flowers. 10 inches.',
   '{Free}', '{White}', '{#F2F0EA}', 899, 649, 12, 800, '6912'),
  (84, 'Aangan Home', 'home-bedding-sheets', 'Cotton Double Bedsheet Set', 'unisex', '{}', '100% cotton, 210 thread count',
   'Double bedsheet with two pillow covers. Soft cotton that breathes.',
   '{Free}', '{White,Blue}', '{#F5F5F2,#3B5BA5}', 1999, 1299, 5, 900, '6302'),
  (85, 'Aangan Home', 'home-curtains', 'Room-darkening Door Curtain', 'unisex', '{}', 'Polyester with a linen look',
   '7 ft room-darkening curtain with eyelets. Pack of one.',
   '{Free}', '{Beige}', '{#D8C8A8}', 1499, 1099, 5, 800, '6303'),
  (86, 'Aangan Home', 'home-wall-art', 'Madhubani Wall Art Print', 'unisex', '{}', 'Archival paper, wooden frame',
   'Framed print of a Madhubani peacock painting. 12 x 16 inches.',
   '{Free}', '{Multicolour}', '{#B4532A}', 1999, 1499, 12, 900, '4911'),
  (87, 'Aangan Home', 'home-lighting-lamps', 'Mango Wood Table Lamp', 'unisex', '{}', 'Mango wood, linen shade',
   'Mango wood lamp with a linen shade and a warm bulb.',
   '{Free}', '{Natural}', '{#C8A27A}', 2499, 1799, 18, 1800, '9405'),
  (88, 'Aangan Home', 'home-lighting-fairy', 'Warm White Fairy Lights', 'unisex', '{festive}', 'Copper wire LEDs',
   '10 m copper string with 100 warm white LEDs. USB powered.',
   '{Free}', '{Warm White}', '{#F6D58E}', 499, 349, 18, 200, '9405'),
  (89, 'Aangan Home', 'home-rugs', 'Round Braided Rug', 'unisex', '{}', 'Cotton and jute',
   'Hand-braided round rug with a scalloped edge, 3 ft across.',
   '{Free}', '{Natural}', '{#C8B79A}', 1499, 999, 5, 1500, '5702'),
  (90, 'Aangan Home', 'home-table-serveware', 'Brass Pooja Thali Set', 'unisex', '{festive}', 'Brass',
   'Seven-piece brass thali with a diya, kumkum bowls and a bell.',
   '{Free}', '{Brass}', '{#C9A44C}', 1299, 899, 12, 900, '7418'),
  (91, 'Aangan Home', 'home-table-mugs', 'Speckled Stoneware Mug', 'unisex', '{}', 'Stoneware',
   'Hand-glazed speckled mug, 350 ml. Microwave safe.',
   '{Free}', '{Green}', '{#7E9A6B}', 399, 299, 12, 400, '6912');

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

-- Stock starts on its shelves (shelves come from the bin codes), not waiting to be put away.
select public._shelve_received();

-- Placeholder photos from Unsplash (free to use). Brands upload their own in the console.
insert into product_images (product_id, file_path)
select p.id, 'https://images.unsplash.com/' || x.photo || '?w=800&h=1000&fit=crop&auto=format&q=75'
from (values
  ('Satin Slip Dress', 'photo-1765870972916-48b69771eb10'), ('Mirror-work Kurta Set', 'photo-1743229995477-a9e80d48af73'),
  ('Chikankari Cotton Kurti', 'photo-1745313452052-0e4e341f326c'), ('Linen Co-ord Set', 'photo-1713812956728-9b4bee399d13'),
  ('Wide-leg Linen Trousers', 'photo-1789110853687-71692f0e86be'), ('Oversized Graphic Tee', 'photo-1775817104298-522393e1d72b'),
  ('Cropped Denim Jacket', 'photo-1743356914615-66062f1850e6'), ('Cargo Wide-leg Pants', 'photo-1789028152833-cb9c223235d2'),
  ('Sequin Party Top', 'photo-1779406663552-41dd91389ab4'), ('Tiered Midi Dress', 'photo-1759992878772-e83a691a6d8f'),
  ('Pima Cotton Crew Tee', 'photo-1622445275463-afa2ab738c34'), ('Oxford Button-down Shirt', 'photo-1770058428099-f2d64ab34006'),
  ('Linen Short Kurta', 'photo-1781106785213-ee999c3edf50'), ('Relaxed Cargo Joggers', 'photo-1756452720912-cdfb8d7f7699'),
  ('Stretch Chinos', 'photo-1473966968600-fa801b869a1a'), ('Boxy Resort Shirt', 'photo-1618769122190-ee85526fd40b'),
  ('Matte Lip Tint', 'photo-1631214499500-2e34edcaccfe'), ('Smudge-proof Kajal', 'photo-1609360706137-c59ba75b4d26'),
  ('Sunscreen Gel SPF 50', 'photo-1721913395444-0cd6856a864c'), ('Liquid Eyeliner', 'photo-1709477542153-5bedab2b5657'),
  ('Vitamin C Serum', 'photo-1731599974315-91a82bb816a6'), ('Glitter Eyeshadow Stick', 'photo-1646770267004-c1f630da05b7'),
  ('Bandhani Crop Top', 'photo-1768172572394-d38accbf1a6b'), ('Hand-block Print Cushion Cover', 'photo-1538577880403-f9998e75dd06'),
  ('Handloom Cotton Throw', 'photo-1511401139252-f158d3209c17'), ('Sandalwood Soy Candle', 'photo-1714228499605-367154d9bdb2'),
  ('Mogra Reed Diffuser', 'photo-1750433101188-8284e112d250'), ('Terracotta Bud Vase Set', 'photo-1631125915902-d8abe9225ff2'),
  ('Ceramic Planter', 'photo-1604762525953-2c80447cc4a6'), ('Brass Diya Pair', 'photo-1761295908075-065ac2db0f5c'),
  ('Macramé Wall Hanging', 'photo-1715000103283-01ed4755483e'),
  ('Red Banarasi Silk Saree', 'photo-1610030469983-98e550d6193c'),
  ('Paithani Silk Saree', 'photo-1679006831648-7c9ea12e5807'),
  ('Handloom Cotton Saree', 'photo-1769275061721-bb6439d24ebc'),
  ('Georgette Party Saree', 'photo-1641699862936-be9f49b1c38d'),
  ('Pre-draped Ruffle Saree', 'photo-1617627143750-d86bc21e42bb'),
  ('Embroidered Bridal Lehenga', 'photo-1759906760638-eeffcb471e53'),
  ('Mirror-work Lehenga Set', 'photo-1767955694884-d4bf352c23c2'),
  ('Chanderi Zari Dupatta', 'photo-1717586756136-d9a3eeb1fa6f'),
  ('Phulkari Dupatta', 'photo-1787220272461-2c53528c9349'),
  ('Straight Cotton Kurta', 'photo-1741847639057-b51a25d42892'),
  ('Block-print Cotton Kurti', 'photo-1760287364219-160c234ded00'),
  ('Palazzo Kurta Set', 'photo-1760287363878-1a09af715b80'),
  ('Red Embroidered Kurta Set', 'photo-1759840278381-bf7d5e332050'),
  ('Cotton Churidar', 'photo-1790601118775-41de130c5f95'),
  ('Printed Co-ord Set', 'photo-1763719161838-da20920db2de'),
  ('High-rise Straight Jeans', 'photo-1598554747436-c9293d6a588f'),
  ('Wide-leg Jeans', 'photo-1784979195655-b0563683a389'),
  ('Classic White Shirt', 'photo-1609369350243-83d11c675ff8'),
  ('Ribbed Crop Tee', 'photo-1785273751508-ec5ab6b61270'),
  ('Short Puffer Jacket', 'photo-1706765779494-2705542ebe74'),
  ('Black Bodycon Dress', 'photo-1623609163841-5e69d8c62cc7'),
  ('Floral Maxi Dress', 'photo-1676327478489-ae4f973d0bbe'),
  ('Slim Fit Dark Jeans', 'photo-1714143136372-ddaf8b606da7'),
  ('Pure Linen Shirt', 'photo-1591357037205-166318b51afd'),
  ('Pique Polo T-shirt', 'photo-1770058428104-9dab343b7ccc'),
  ('Brown Bomber Jacket', 'photo-1591047139829-d91aecb6caea'),
  ('Cotton Kurta Pyjama Set', 'photo-1770359993283-a2c2f386584e'),
  ('Embroidered Cream Sherwani', 'photo-1783188223239-d27dbdd0b95a'),
  ('Silk Nehru Jacket', 'photo-1785613590152-63d713bc94b4'),
  ('Crew Neck Sweatshirt', 'photo-1774128089578-62b9454c0697'),
  ('Embroidered Juttis', 'photo-1777980808039-c8be538797f0'),
  ('Kolhapuri Leather Chappals', 'photo-1627388484741-74dcc56ec343'),
  ('White Canvas Sneakers', 'photo-1544441892-794166f1e3be'),
  ('Oxidised Silver Jhumkas', 'photo-1762686130435-897de4b26aac'),
  ('Glass Bangles Set of 12', 'photo-1718878404004-6502a550c23b'),
  ('Kundan Choker Necklace', 'photo-1722410180687-b05b50922362'),
  ('Beaded Potli Bag', 'photo-1598552105309-9243044d2002'),
  ('Canvas Tote Bag', 'photo-1544816155-12df9643f363'),
  ('Ayurvedic Kajal Pencil', 'photo-1595550912256-b24059bb08e8'),
  ('Creamy Matte Lipstick', 'photo-1626895872564-b691b6877b83'),
  ('Gel Finish Nail Paint', 'photo-1619607146034-5a05296c8f9a'),
  ('Mineral Sunscreen SPF 30', 'photo-1594055103006-7871176f1a7e'),
  ('Natural Mehendi Cones (Pack of 6)', 'photo-1764640848891-9b23d3632ccf'),
  ('Velvet Bindi Pack', 'photo-1787831398033-d70495c1e8a4'),
  ('Neem Tulsi Face Wash', 'photo-1745141063798-7fa04698ea80'),
  ('Rose Attar Roll-on', 'photo-1761659760494-32b921a2449f'),
  ('Hand-painted Clay Diyas (Set of 12)', 'photo-1760630004439-18b3bbd826be'),
  ('Marigold Door Toran', 'photo-1789971649652-ae5dfeeaa7b4'),
  ('Rangoli Colours Box', 'photo-1761392366758-c04853a207a6'),
  ('Velvet Cushion Covers (Set of 2)', 'photo-1553114552-c4ece3a33c93'),
  ('Vanilla Pillar Candles (Set of 3)', 'photo-1613068431228-8cb6a1e92573'),
  ('White Ceramic Flower Vase', 'photo-1617111490936-07b47eafdcd4'),
  ('Cotton Double Bedsheet Set', 'photo-1762199904138-d163fe89540a'),
  ('Room-darkening Door Curtain', 'photo-1757382603619-7682803cfc5d'),
  ('Madhubani Wall Art Print', 'photo-1719498481691-d78f24dcff1b'),
  ('Mango Wood Table Lamp', 'photo-1769255119650-f658d3dbc397'),
  ('Warm White Fairy Lights', 'photo-1551564874-2c247864797e'),
  ('Round Braided Rug', 'photo-1762758889413-64d717f81b0d'),
  ('Brass Pooja Thali Set', 'photo-1761295908789-42feef309297'),
  ('Speckled Stoneware Mug', 'photo-1782351076283-73aa35f76058')) as x(title, photo)
join products p on p.title = x.title;

insert into coupons (code, title, kind, value, min_order, max_discount, uses_left, per_user_limit, valid_to) values
  ('WELCOME100', 'Flat ₹100 off your first order', 'flat', 10000, 79900, null, null, 1, now() + interval '1 year'),
  ('PUNE20', '20% off, up to ₹300', 'percent', 20, 149900, 30000, 500, 3, now() + interval '1 year');

insert into offers (title, subtitle, image, colour, link, coupon_code, sort)
select x.title, x.subtitle, 'https://images.unsplash.com/' || x.photo || '?w=1200&h=640&fit=crop&auto=format&q=75',
       x.colour, x.link, x.coupon, x.sort
from (values
  ('Flat ₹100 off your first order', 'On orders above ₹799', 'photo-1483985988355-763728e1935b', '#D6246E', null, 'WELCOME100', 1),
  ('The festive edit', 'Kurtas, sets and sequins at your door in minutes', 'photo-1610189012906-4c0aa9b9781e', '#B86E00', 'women', null, 2),
  ('Home decor is here', 'Cushions, candles and vases from ₹449', 'photo-1618221195710-dd6b41faaea6', '#1F6B5C', 'home', null, 3),
  ('20% off above ₹1,499', 'Up to ₹300 off with PUNE20', 'photo-1441984904996-e0b6ba687e04', '#24152B', null, 'PUNE20', 4),
  ('Glow up in 10 minutes', 'Lip tints, kajal and SPF', 'photo-1522335789203-aabd1fc54bc9', '#9C3D6B', 'beauty', null, 5),
  ('Shirts for Pune summers', 'Linen, oxford and resort shirts', 'photo-1556452577-546c26ca6e66', '#2E3F7F', 'men-shirts', null, 6))
  as x(title, subtitle, photo, colour, link, coupon, sort);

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

-- Express shelf: fast movers every store keeps, delivered in 10–15 minutes in the inner ring.
update products set is_express = true
where title in ('Oversized Graphic Tee', 'Pima Cotton Crew Tee', 'Chikankari Cotton Kurti', 'Matte Lip Tint',
                'Smudge-proof Kajal', 'Sunscreen Gel SPF 50', 'Liquid Eyeliner', 'Brass Diya Pair',
                'Straight Cotton Kurta', 'Pique Polo T-shirt', 'Gel Finish Nail Paint', 'Natural Mehendi Cones (Pack of 6)',
                'Velvet Bindi Pack', 'Neem Tulsi Face Wash', 'Hand-painted Clay Diyas (Set of 12)', 'Warm White Fairy Lights');

-- Outer ring (3–5 km) around each store: Express in 20–25 minutes. The inner 3 km zone wins where they overlap.
insert into zones (store_id, name, area, delivery_fee, free_delivery_above, rider_eta_min, catalog_eta_min)
select id, case code when 'PNQ-BAN-01' then 'Baner outer ring' else 'Hinjewadi outer ring' end,
       st_buffer(location, 5000)::geography, 3900, 99900, case code when 'PNQ-BAN-01' then 22 else 24 end, 50
from stores;

-- Sample demand for the coverage planner's heatmap: 1,200 made-up customers with a saved address each,
-- clustered around Pune neighbourhoods (some beyond today's zones). Numbers 917000000001… are not real people.
select setseed(0.42);
with hubs (lat, lng, km, n) as (values
  (18.5590, 73.7868, 1.2, 220), (18.5770, 73.7740, 0.9, 130), (18.5580, 73.8075, 1.0, 140), (18.5990, 73.7620, 1.1, 160),
  (18.5915, 73.7390, 0.9, 120), (18.5980, 73.8000, 0.9, 110), (18.5380, 73.7920, 0.7, 60), (18.5074, 73.8077, 1.2, 120),
  (18.5679, 73.9143, 0.9, 80), (18.5515, 73.9348, 0.8, 60)),
people as (
  select row_number() over () as i, h.lat, h.lng, h.km
  from hubs h cross join lateral generate_series(1, h.n)),
users as (
  insert into auth.users (phone) select '9170' || lpad(i::text, 8, '0') from people returning id, phone)
insert into addresses (user_id, label, flat, location, is_default)
select u.id, 'Home', 'Sample', st_setsrid(st_makepoint(
         p.lng + p.km / 105.0 * sqrt(-2 * ln(1 - random())) * cos(2 * pi() * random()),
         p.lat + p.km / 111.0 * sqrt(-2 * ln(1 - random())) * sin(2 * pi() * random())), 4326)::geography, true
from users u join people p on '9170' || lpad(p.i::text, 8, '0') = u.phone;

-- Sample rider shifts for the next 7 days at every store, and two incentives (an evening per-order bonus each day
-- and a weekly delivery target).
insert into rider_shifts (store_id, starts_at, ends_at, slots, hourly_minimum)
select s.id, (d::date + t.st) at time zone 'Asia/Kolkata', (d::date + t.en) at time zone 'Asia/Kolkata', t.slots, 9000
from stores s
cross join generate_series((now() at time zone 'Asia/Kolkata')::date, (now() at time zone 'Asia/Kolkata')::date + 6,
                           interval '1 day') d
cross join (values ('08:00'::time, '12:00'::time, 2), ('12:00', '16:00', 2), ('16:00', '20:00', 4),
                   ('20:00', '23:30', 3)) t(st, en, slots);

insert into rider_incentives (name, kind, starts_at, ends_at, amount)
select 'Evening rush bonus', 'per_order', (d::date + time '18:00') at time zone 'Asia/Kolkata',
       (d::date + time '22:00') at time zone 'Asia/Kolkata', 1500
from generate_series((now() at time zone 'Asia/Kolkata')::date, (now() at time zone 'Asia/Kolkata')::date + 6,
                     interval '1 day') d;

insert into rider_incentives (name, kind, starts_at, ends_at, target_orders, amount)
values ('40 deliveries this week', 'target', date_trunc('week', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata',
        (date_trunc('week', now() at time zone 'Asia/Kolkata') + interval '7 days') at time zone 'Asia/Kolkata', 40, 60000);

-- Sample products sit in sub-categories where one fits, so the catalog's third level has something in it.
update products p set category_id = c.id
from (values ('Satin Slip Dress', 'women-dresses-midi'), ('Tiered Midi Dress', 'women-dresses-midi'),
             ('Chikankari Cotton Kurti', 'women-kurtas-kurtis'), ('Mirror-work Kurta Set', 'women-kurtas-sets'),
             ('Sequin Party Top', 'women-tops-blouses'), ('Wide-leg Linen Trousers', 'women-bottoms-trousers'),
             ('Cargo Wide-leg Pants', 'women-bottoms-cargos'), ('Oversized Graphic Tee', 'men-tees-oversized'),
             ('Pima Cotton Crew Tee', 'men-tees-round'), ('Oxford Button-down Shirt', 'men-shirts-casual'),
             ('Boxy Resort Shirt', 'men-shirts-printed'), ('Linen Short Kurta', 'men-kurtas-kurtas'),
             ('Relaxed Cargo Joggers', 'men-bottoms-joggers'), ('Stretch Chinos', 'men-bottoms-chinos'),
             ('Matte Lip Tint', 'beauty-lips-tint'), ('Smudge-proof Kajal', 'beauty-eyes-liner'),
             ('Liquid Eyeliner', 'beauty-eyes-liner'), ('Glitter Eyeshadow Stick', 'beauty-eyes-shadow'),
             ('Sunscreen Gel SPF 50', 'beauty-skin-sunscreen'), ('Vitamin C Serum', 'beauty-skin-serum'),
             ('Hand-block Print Cushion Cover', 'home-furnishing-cushions'), ('Handloom Cotton Throw', 'home-furnishing-throws'),
             ('Sandalwood Soy Candle', 'home-fragrance-candles'), ('Mogra Reed Diffuser', 'home-fragrance-diffusers'),
             ('Terracotta Bud Vase Set', 'home-accents-vases'), ('Brass Diya Pair', 'home-lighting-diyas'),
             ('Ceramic Planter', 'home-plants'), ('Macramé Wall Hanging', 'home-wall-art')) as m(title, slug)
join categories c on c.slug = m.slug
where p.title = m.title;

-- Shop the look: three demo looks from the demo catalog.
insert into public.looks (title, line, product_ids, sort)
select v.title, v.line, ids, v.sort
from (values
  ('Party, done', 'Sequins, a jacket for later, a little glitter.',
   array['Sequin Party Top', 'Cropped Denim Jacket', 'Glitter Eyeshadow Stick', 'Matte Lip Tint'], 0),
  ('Office, easy', 'Cool cotton for long days.', array['Chikankari Cotton Kurti', 'Wide-leg Linen Trousers', 'Smudge-proof Kajal'], 10),
  ('Weekend brunch', 'A loose shirt and good chinos.', array['Boxy Resort Shirt', 'Stretch Chinos'], 20)
) v(title, line, names, sort)
cross join lateral (select array_agg(p.id order by array_position(v.names, p.title)) as ids
                    from products p where p.title = any (v.names)) found
where cardinality(ids) >= 2;
