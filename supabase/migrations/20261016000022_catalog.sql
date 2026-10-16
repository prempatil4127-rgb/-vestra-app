-- Catalogs: a three-level tree. Catalog (Women, Men, Kids, Beauty, Home decor, ...) > category (Dresses, Lips, ...)
-- > sub-category (Maxi dresses, Lip tints, ...). Products sit in a category or a sub-category.
-- Each node can carry rules its products follow (size type, suggested GST) and a catalog manager from the ops team.
-- Rules and the manager pass down: a sub-category without its own uses its category's, then its catalog's.

alter table public.categories
  add column is_active boolean not null default true,
  add column size_type text check (size_type in ('clothing', 'kids', 'footwear', 'free', 'shade', 'volume', 'none')),
  add column gst_rate numeric(4, 2) check (gst_rate between 0 and 28),
  add column keywords text[] not null default '{}',
  add column manager_id uuid references public.profiles (id) on delete set null;
create index categories_parent_idx on public.categories (parent_id);

-- Three levels at most.
create function public._category_depth_check() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare
  d int := 0;   -- how deep the new parent sits: 0 for a catalog
  h int := 0;   -- how many levels sit under this node
begin
  if new.parent_id is not null then
    if new.parent_id = new.id then
      raise exception 'A category can''t sit inside itself.';
    end if;
    select case when g.id is not null then 2 when p.id is not null then 1 else 0 end into d
    from categories c left join categories p on p.id = c.parent_id left join categories g on g.id = p.parent_id
    where c.id = new.parent_id;
    if tg_op = 'UPDATE' then
      h := case when exists (select 1 from categories k join categories gk on gk.parent_id = k.id where k.parent_id = new.id)
                then 2 when exists (select 1 from categories k where k.parent_id = new.id) then 1 else 0 end;
    end if;
    if d + 1 + h > 2 then
      raise exception 'Catalogs go three levels deep: catalog, category, sub-category.';
    end if;
  end if;
  return new;
end $$;
create trigger category_depth before insert or update of parent_id on public.categories
for each row execute function public._category_depth_check();

-- The full taxonomy ----------------------------------------------------------------------------------------------------

-- Catalogs, with what each is called in search.
insert into categories (name, slug, sort) values
  ('Women', 'women', 1), ('Men', 'men', 2), ('Kids', 'kids', 3), ('Beauty', 'beauty', 4), ('Home decor', 'home', 5),
  ('Footwear', 'footwear', 6), ('Accessories', 'accessories', 7), ('Jewellery', 'jewellery', 8)
on conflict (slug) do nothing;
update categories c set size_type = r.size_type, gst_rate = r.gst, keywords = r.kw,
  sort = array_position(array['women', 'men', 'kids', 'beauty', 'home', 'footwear', 'accessories', 'jewellery'], r.slug)
from (values ('women', 'clothing', 5, '{clothes,clothing,women,womens,ladies,girls,fashion,apparel}'::text[]),
             ('men', 'clothing', 5, '{clothes,clothing,men,mens,gents,boys,fashion,apparel}'),
             ('kids', 'kids', 5, '{kids,children,child,baby,toddler,clothes}'),
             ('beauty', 'none', 18, '{beauty,makeup,make-up,cosmetics,skincare,personal care}'),
             ('home', 'none', 18, '{home,decor,decoration,living,interior}'),
             ('footwear', 'footwear', 5, '{footwear,shoes,shoe,chappal,sandals}'),
             ('accessories', 'free', 18, '{accessories,accessory}'),
             ('jewellery', 'free', 3, '{jewellery,jewelry,ornaments}'))
     as r(slug, size_type, gst, kw)
where c.slug = r.slug;

-- Categories inside each catalog. The first ones under Women, Men, Beauty and Home decor already exist.
insert into categories (parent_id, name, slug, sort, size_type, keywords)
select p.id, c.name, c.slug, c.sort, c.size_type, c.kw
from (values
  ('women', 'Dresses', 'women-dresses', 1, null, '{dress,frock,gown}'::text[]),
  ('women', 'Tops', 'women-tops', 2, null, '{top,blouse}'),
  ('women', 'Co-ord sets', 'women-coords', 3, null, '{coord,co-ord,set,matching set}'),
  ('women', 'Bottoms', 'women-bottoms', 4, null, '{pants,trousers,bottom}'),
  ('women', 'Kurtas & suits', 'women-kurtas', 5, null, '{kurta,kurti,suit,salwar,ethnic,indian wear}'),
  ('women', 'Sarees', 'women-sarees', 6, 'free', '{saree,sari}'),
  ('women', 'Lehengas', 'women-lehengas', 7, null, '{lehenga,ghagra,bridal}'),
  ('women', 'Jeans', 'women-jeans', 8, null, '{jeans,denim}'),
  ('women', 'Skirts', 'women-skirts', 9, null, '{skirt}'),
  ('women', 'Shirts', 'women-shirts', 10, null, '{shirt}'),
  ('women', 'T-shirts', 'women-tees', 11, null, '{tshirt,t-shirt,tee}'),
  ('women', 'Jumpsuits & playsuits', 'women-jumpsuits', 12, null, '{jumpsuit,playsuit,romper}'),
  ('women', 'Jackets & coats', 'women-jackets', 13, null, '{jacket,coat,blazer,shrug}'),
  ('women', 'Sweaters & sweatshirts', 'women-sweaters', 14, null, '{sweater,sweatshirt,hoodie,cardigan,winter}'),
  ('women', 'Activewear', 'women-active', 15, null, '{gym,sports,yoga,activewear,workout}'),
  ('women', 'Lingerie', 'women-lingerie', 16, null, '{lingerie,bra,panty,innerwear}'),
  ('women', 'Sleep & loungewear', 'women-sleep', 17, null, '{nightwear,pyjama,night suit,loungewear}'),
  ('women', 'Maternity', 'women-maternity', 18, null, '{maternity,pregnancy}'),
  ('women', 'Swimwear', 'women-swim', 19, null, '{swimwear,swimsuit,bikini}'),
  ('men', 'T-shirts', 'men-tees', 1, null, '{tshirt,t-shirt,tee}'),
  ('men', 'Shirts', 'men-shirts', 2, null, '{shirt}'),
  ('men', 'Bottoms', 'men-bottoms', 3, null, '{pants,trousers,bottom}'),
  ('men', 'Jeans', 'men-jeans', 4, null, '{jeans,denim}'),
  ('men', 'Kurtas & ethnic', 'men-kurtas', 5, null, '{kurta,sherwani,nehru jacket,ethnic,indian wear}'),
  ('men', 'Shorts', 'men-shorts', 6, null, '{shorts,bermuda}'),
  ('men', 'Jackets & coats', 'men-jackets', 7, null, '{jacket,coat}'),
  ('men', 'Sweaters & hoodies', 'men-sweaters', 8, null, '{sweater,sweatshirt,hoodie,winter}'),
  ('men', 'Blazers & suits', 'men-suits', 9, null, '{blazer,suit,formal}'),
  ('men', 'Activewear', 'men-active', 10, null, '{gym,sports,track,activewear,workout}'),
  ('men', 'Innerwear', 'men-innerwear', 11, null, '{innerwear,vest,brief,boxer,trunk}'),
  ('men', 'Sleep & loungewear', 'men-sleep', 12, null, '{nightwear,pyjama,loungewear}'),
  ('kids', 'Girls', 'kids-girls', 1, null, '{girl,girls}'),
  ('kids', 'Boys', 'kids-boys', 2, null, '{boy,boys}'),
  ('kids', 'Infants', 'kids-infants', 3, null, '{infant,newborn,baby,romper,onesie}'),
  ('kids', 'Kids footwear', 'kids-footwear', 4, 'footwear', '{kids shoes,school shoes}'),
  ('beauty', 'Lips', 'beauty-lips', 1, 'shade', '{lip,lips}'),
  ('beauty', 'Eyes', 'beauty-eyes', 2, 'shade', '{eye,eyes}'),
  ('beauty', 'Skin', 'beauty-skin', 3, 'volume', '{skin,skincare}'),
  ('beauty', 'Face', 'beauty-face', 4, 'shade', '{face,base,makeup}'),
  ('beauty', 'Nails', 'beauty-nails', 5, 'shade', '{nail,nails,nail polish,nail paint}'),
  ('beauty', 'Hair care', 'beauty-hair', 6, 'volume', '{hair,haircare}'),
  ('beauty', 'Fragrance', 'beauty-fragrance', 7, 'volume', '{perfume,fragrance,scent,deo,deodorant,attar}'),
  ('beauty', 'Bath & body', 'beauty-body', 8, 'volume', '{body,bath,soap,lotion,shower}'),
  ('beauty', 'Men''s grooming', 'beauty-men', 9, 'volume', '{grooming,beard,shaving,men}'),
  ('beauty', 'Tools & brushes', 'beauty-tools', 10, 'none', '{brush,sponge,tools}'),
  ('home', 'Cushions & throws', 'home-furnishing', 1, null, '{cushion,throw,furnishing}'),
  ('home', 'Candles & fragrance', 'home-fragrance', 2, null, '{candle,diffuser,incense,home fragrance}'),
  ('home', 'Vases & decor', 'home-accents', 3, null, '{vase,decor,showpiece}'),
  ('home', 'Bedding', 'home-bedding', 4, null, '{bedsheet,bed sheet,comforter,quilt,pillow,bedding}'),
  ('home', 'Wall decor', 'home-wall', 5, null, '{wall art,painting,frame,wall}'),
  ('home', 'Lighting', 'home-lighting', 6, null, '{lamp,light,lights,lantern}'),
  ('home', 'Table & kitchen', 'home-table', 7, null, '{dinnerware,mug,plate,kitchen,serveware,table}'),
  ('home', 'Bath', 'home-bath', 8, null, '{towel,bath mat,bathroom}'),
  ('home', 'Rugs & mats', 'home-rugs', 9, null, '{rug,carpet,mat,doormat,dhurrie}'),
  ('home', 'Plants & planters', 'home-plants', 10, null, '{plant,planter,pot}'),
  ('home', 'Curtains', 'home-curtains', 11, null, '{curtain,drape,blind}'),
  ('home', 'Storage & organisers', 'home-storage', 12, null, '{storage,organiser,organizer,basket,box}'),
  ('footwear', 'Women''s flats', 'footwear-flats', 1, null, '{flats,ballerinas,juttis,mojari}'),
  ('footwear', 'Heels', 'footwear-heels', 2, null, '{heels,stilettos,wedges,pumps}'),
  ('footwear', 'Sneakers', 'footwear-sneakers', 3, null, '{sneakers,trainers,canvas shoes}'),
  ('footwear', 'Casual shoes', 'footwear-casual', 4, null, '{loafers,casual shoes,boat shoes}'),
  ('footwear', 'Formal shoes', 'footwear-formal', 5, null, '{formal shoes,oxford,derby,brogues}'),
  ('footwear', 'Sports shoes', 'footwear-sports', 6, null, '{running shoes,sports shoes}'),
  ('footwear', 'Sandals & slippers', 'footwear-sandals', 7, null, '{sandals,slippers,flip flops,chappal,slides}'),
  ('footwear', 'Boots', 'footwear-boots', 8, null, '{boots}'),
  ('accessories', 'Bags', 'accessories-bags', 1, null, '{bag,handbag,purse}'),
  ('accessories', 'Wallets', 'accessories-wallets', 2, null, '{wallet,card holder}'),
  ('accessories', 'Belts', 'accessories-belts', 3, null, '{belt}'),
  ('accessories', 'Sunglasses', 'accessories-sunglasses', 4, null, '{sunglasses,shades,goggles}'),
  ('accessories', 'Watches', 'accessories-watches', 5, null, '{watch,watches,smartwatch}'),
  ('accessories', 'Caps & hats', 'accessories-caps', 6, null, '{cap,hat,beanie}'),
  ('accessories', 'Scarves & stoles', 'accessories-scarves', 7, null, '{scarf,stole,dupatta,shawl,muffler}'),
  ('accessories', 'Hair accessories', 'accessories-hair', 8, null, '{scrunchie,hair clip,claw clip,hairband}'),
  ('accessories', 'Socks', 'accessories-socks', 9, null, '{socks}'),
  ('accessories', 'Ties & cufflinks', 'accessories-ties', 10, null, '{tie,bow tie,cufflinks,pocket square}'),
  ('jewellery', 'Earrings', 'jewellery-earrings', 1, null, '{earring,earrings,jhumka,studs}'),
  ('jewellery', 'Necklaces & chains', 'jewellery-necklaces', 2, null, '{necklace,chain,pendant,choker}'),
  ('jewellery', 'Rings', 'jewellery-rings', 3, null, '{ring}'),
  ('jewellery', 'Bracelets & bangles', 'jewellery-bangles', 4, null, '{bracelet,bangle,kada}'),
  ('jewellery', 'Anklets', 'jewellery-anklets', 5, null, '{anklet,payal}'),
  ('jewellery', 'Nose pins', 'jewellery-nose', 6, null, '{nose pin,nath,nose ring}'),
  ('jewellery', 'Jewellery sets', 'jewellery-sets', 7, null, '{jewellery set,bridal set}'),
  ('jewellery', 'Maang tikka', 'jewellery-tikka', 8, null, '{maang tikka,tikka,matha patti}'))
  as c(parent, name, slug, sort, size_type, kw)
join categories p on p.slug = c.parent and p.parent_id is null
on conflict (slug) do update set keywords = excluded.keywords,
  size_type = coalesce(categories.size_type, excluded.size_type);

-- Sub-categories.
insert into categories (parent_id, name, slug, sort, keywords)
select p.id, c.name, c.slug, c.sort, c.kw
from (values
  ('women-dresses', 'Maxi dresses', 'women-dresses-maxi', 1, '{maxi}'::text[]),
  ('women-dresses', 'Midi dresses', 'women-dresses-midi', 2, '{midi}'),
  ('women-dresses', 'Mini dresses', 'women-dresses-mini', 3, '{mini}'),
  ('women-dresses', 'Bodycon dresses', 'women-dresses-bodycon', 4, '{bodycon}'),
  ('women-dresses', 'Shirt dresses', 'women-dresses-shirt', 5, '{shirt dress}'),
  ('women-dresses', 'Wrap dresses', 'women-dresses-wrap', 6, '{wrap}'),
  ('women-tops', 'Crop tops', 'women-tops-crop', 1, '{crop}'),
  ('women-tops', 'Tanks & camis', 'women-tops-tanks', 2, '{tank,cami,camisole,spaghetti}'),
  ('women-tops', 'Tunics', 'women-tops-tunics', 3, '{tunic}'),
  ('women-tops', 'Blouses', 'women-tops-blouses', 4, '{blouse}'),
  ('women-tops', 'Corset tops', 'women-tops-corset', 5, '{corset,bustier}'),
  ('women-bottoms', 'Trousers', 'women-bottoms-trousers', 1, '{trousers,pants}'),
  ('women-bottoms', 'Palazzos', 'women-bottoms-palazzos', 2, '{palazzo}'),
  ('women-bottoms', 'Leggings', 'women-bottoms-leggings', 3, '{leggings,jeggings}'),
  ('women-bottoms', 'Shorts', 'women-bottoms-shorts', 4, '{shorts}'),
  ('women-bottoms', 'Cargos & joggers', 'women-bottoms-cargos', 5, '{cargo,jogger}'),
  ('women-kurtas', 'Kurtas', 'women-kurtas-kurtas', 1, '{kurta}'),
  ('women-kurtas', 'Kurta sets', 'women-kurtas-sets', 2, '{kurta set,suit set}'),
  ('women-kurtas', 'Kurtis', 'women-kurtas-kurtis', 3, '{kurti}'),
  ('women-kurtas', 'Anarkalis', 'women-kurtas-anarkalis', 4, '{anarkali}'),
  ('women-kurtas', 'Dupattas', 'women-kurtas-dupattas', 5, '{dupatta}'),
  ('women-kurtas', 'Ethnic bottoms', 'women-kurtas-bottoms', 6, '{salwar,churidar,sharara,dhoti pants}'),
  ('women-sarees', 'Silk sarees', 'women-sarees-silk', 1, '{silk,banarasi,kanjeevaram,paithani}'),
  ('women-sarees', 'Cotton sarees', 'women-sarees-cotton', 2, '{cotton}'),
  ('women-sarees', 'Georgette & chiffon', 'women-sarees-georgette', 3, '{georgette,chiffon}'),
  ('women-sarees', 'Ready-to-wear sarees', 'women-sarees-ready', 4, '{ready to wear,pre-draped}'),
  ('women-sarees', 'Blouses', 'women-sarees-blouses', 5, '{saree blouse}'),
  ('women-jeans', 'Skinny', 'women-jeans-skinny', 1, '{skinny}'),
  ('women-jeans', 'Straight', 'women-jeans-straight', 2, '{straight}'),
  ('women-jeans', 'Wide leg', 'women-jeans-wide', 3, '{wide leg,baggy}'),
  ('women-jeans', 'Mom & boyfriend', 'women-jeans-mom', 4, '{mom jeans,boyfriend}'),
  ('women-jeans', 'Bootcut & flared', 'women-jeans-flared', 5, '{bootcut,flared,flare}'),
  ('women-lingerie', 'Bras', 'women-lingerie-bras', 1, '{bra}'),
  ('women-lingerie', 'Panties', 'women-lingerie-panties', 2, '{panty,panties,briefs}'),
  ('women-lingerie', 'Shapewear', 'women-lingerie-shapewear', 3, '{shapewear}'),
  ('women-active', 'Sports bras', 'women-active-bras', 1, '{sports bra}'),
  ('women-active', 'Tights & leggings', 'women-active-tights', 2, '{tights}'),
  ('women-active', 'Track pants', 'women-active-track', 3, '{track pants}'),
  ('men-tees', 'Round neck', 'men-tees-round', 1, '{round neck,crew}'),
  ('men-tees', 'Polos', 'men-tees-polo', 2, '{polo}'),
  ('men-tees', 'Oversized', 'men-tees-oversized', 3, '{oversized}'),
  ('men-tees', 'Henleys', 'men-tees-henley', 4, '{henley}'),
  ('men-shirts', 'Casual shirts', 'men-shirts-casual', 1, '{casual}'),
  ('men-shirts', 'Formal shirts', 'men-shirts-formal', 2, '{formal}'),
  ('men-shirts', 'Linen shirts', 'men-shirts-linen', 3, '{linen}'),
  ('men-shirts', 'Denim shirts', 'men-shirts-denim', 4, '{denim}'),
  ('men-shirts', 'Printed shirts', 'men-shirts-printed', 5, '{printed,floral,resort}'),
  ('men-bottoms', 'Chinos', 'men-bottoms-chinos', 1, '{chinos}'),
  ('men-bottoms', 'Trousers', 'men-bottoms-trousers', 2, '{trousers,formal pants}'),
  ('men-bottoms', 'Joggers & cargos', 'men-bottoms-joggers', 3, '{jogger,cargo,track pants}'),
  ('men-jeans', 'Slim fit', 'men-jeans-slim', 1, '{slim}'),
  ('men-jeans', 'Straight fit', 'men-jeans-straight', 2, '{straight}'),
  ('men-jeans', 'Relaxed & baggy', 'men-jeans-relaxed', 3, '{relaxed,baggy,loose}'),
  ('men-kurtas', 'Kurtas', 'men-kurtas-kurtas', 1, '{kurta}'),
  ('men-kurtas', 'Kurta sets', 'men-kurtas-sets', 2, '{kurta pyjama,kurta set}'),
  ('men-kurtas', 'Nehru jackets', 'men-kurtas-nehru', 3, '{nehru jacket,bandhgala,waistcoat}'),
  ('men-kurtas', 'Sherwanis', 'men-kurtas-sherwanis', 4, '{sherwani,wedding}'),
  ('kids-girls', 'Dresses & frocks', 'kids-girls-dresses', 1, '{frock,dress}'),
  ('kids-girls', 'Tops & tees', 'kids-girls-tops', 2, '{top,tshirt}'),
  ('kids-girls', 'Bottoms', 'kids-girls-bottoms', 3, '{leggings,jeans,skirt,shorts}'),
  ('kids-girls', 'Ethnic wear', 'kids-girls-ethnic', 4, '{lehenga,kurta,ethnic}'),
  ('kids-boys', 'T-shirts', 'kids-boys-tees', 1, '{tshirt,tee}'),
  ('kids-boys', 'Shirts', 'kids-boys-shirts', 2, '{shirt}'),
  ('kids-boys', 'Bottoms', 'kids-boys-bottoms', 3, '{shorts,jeans,joggers}'),
  ('kids-boys', 'Ethnic wear', 'kids-boys-ethnic', 4, '{kurta,ethnic}'),
  ('kids-infants', 'Rompers & onesies', 'kids-infants-rompers', 1, '{romper,onesie,bodysuit}'),
  ('kids-infants', 'Sets', 'kids-infants-sets', 2, '{baby set}'),
  ('beauty-lips', 'Lipsticks', 'beauty-lips-lipstick', 1, '{lipstick}'),
  ('beauty-lips', 'Lip tints', 'beauty-lips-tint', 2, '{tint,lip tint}'),
  ('beauty-lips', 'Lip gloss', 'beauty-lips-gloss', 3, '{gloss}'),
  ('beauty-lips', 'Lip liners', 'beauty-lips-liner', 4, '{lip liner}'),
  ('beauty-lips', 'Lip balms', 'beauty-lips-balm', 5, '{balm,lip care}'),
  ('beauty-eyes', 'Kajal & eyeliner', 'beauty-eyes-liner', 1, '{kajal,kohl,eyeliner,liner}'),
  ('beauty-eyes', 'Mascara', 'beauty-eyes-mascara', 2, '{mascara}'),
  ('beauty-eyes', 'Eyeshadow', 'beauty-eyes-shadow', 3, '{eyeshadow,palette}'),
  ('beauty-eyes', 'Brows', 'beauty-eyes-brows', 4, '{brow,eyebrow}'),
  ('beauty-eyes', 'False lashes', 'beauty-eyes-lashes', 5, '{lashes}'),
  ('beauty-skin', 'Moisturisers', 'beauty-skin-moisturiser', 1, '{moisturiser,moisturizer,cream}'),
  ('beauty-skin', 'Sunscreen', 'beauty-skin-sunscreen', 2, '{sunscreen,spf,sunblock}'),
  ('beauty-skin', 'Serums', 'beauty-skin-serum', 3, '{serum,vitamin c,niacinamide}'),
  ('beauty-skin', 'Face wash & cleansers', 'beauty-skin-cleanser', 4, '{face wash,cleanser}'),
  ('beauty-skin', 'Masks', 'beauty-skin-mask', 5, '{mask,sheet mask}'),
  ('beauty-skin', 'Toners', 'beauty-skin-toner', 6, '{toner}'),
  ('beauty-face', 'Foundation', 'beauty-face-foundation', 1, '{foundation}'),
  ('beauty-face', 'Concealer', 'beauty-face-concealer', 2, '{concealer}'),
  ('beauty-face', 'Compact & powder', 'beauty-face-compact', 3, '{compact,powder}'),
  ('beauty-face', 'Blush', 'beauty-face-blush', 4, '{blush}'),
  ('beauty-face', 'Highlighter', 'beauty-face-highlighter', 5, '{highlighter}'),
  ('beauty-face', 'Primer & setting', 'beauty-face-primer', 6, '{primer,setting spray}'),
  ('beauty-hair', 'Shampoo', 'beauty-hair-shampoo', 1, '{shampoo}'),
  ('beauty-hair', 'Conditioner', 'beauty-hair-conditioner', 2, '{conditioner}'),
  ('beauty-hair', 'Hair oil', 'beauty-hair-oil', 3, '{hair oil}'),
  ('beauty-hair', 'Styling', 'beauty-hair-styling', 4, '{gel,wax,hair spray,serum}'),
  ('beauty-hair', 'Hair colour', 'beauty-hair-colour', 5, '{hair colour,hair color,henna}'),
  ('beauty-fragrance', 'Perfumes', 'beauty-fragrance-perfume', 1, '{perfume,edp,edt}'),
  ('beauty-fragrance', 'Deodorants', 'beauty-fragrance-deo', 2, '{deo,deodorant}'),
  ('beauty-fragrance', 'Body mists', 'beauty-fragrance-mist', 3, '{body mist}'),
  ('home-furnishing', 'Cushion covers', 'home-furnishing-cushions', 1, '{cushion cover}'),
  ('home-furnishing', 'Throws & blankets', 'home-furnishing-throws', 2, '{throw,blanket}'),
  ('home-fragrance', 'Candles', 'home-fragrance-candles', 1, '{candle}'),
  ('home-fragrance', 'Diffusers', 'home-fragrance-diffusers', 2, '{diffuser,reed diffuser}'),
  ('home-fragrance', 'Incense', 'home-fragrance-incense', 3, '{incense,agarbatti,dhoop}'),
  ('home-accents', 'Vases', 'home-accents-vases', 1, '{vase}'),
  ('home-accents', 'Showpieces & figurines', 'home-accents-showpieces', 2, '{showpiece,figurine,idol}'),
  ('home-accents', 'Trays & bowls', 'home-accents-trays', 3, '{tray,bowl}'),
  ('home-accents', 'Clocks', 'home-accents-clocks', 4, '{clock}'),
  ('home-bedding', 'Bedsheets', 'home-bedding-sheets', 1, '{bedsheet,bed sheet}'),
  ('home-bedding', 'Comforters & quilts', 'home-bedding-comforters', 2, '{comforter,quilt,dohar,razai}'),
  ('home-bedding', 'Pillows', 'home-bedding-pillows', 3, '{pillow}'),
  ('home-wall', 'Wall art', 'home-wall-art', 1, '{wall art,painting,poster}'),
  ('home-wall', 'Mirrors', 'home-wall-mirrors', 2, '{mirror}'),
  ('home-wall', 'Wall shelves', 'home-wall-shelves', 3, '{shelf,shelves}'),
  ('home-wall', 'Photo frames', 'home-wall-frames', 4, '{frame,photo frame}'),
  ('home-lighting', 'Table & floor lamps', 'home-lighting-lamps', 1, '{lamp}'),
  ('home-lighting', 'Fairy & string lights', 'home-lighting-fairy', 2, '{fairy lights,string lights}'),
  ('home-lighting', 'Lanterns & diyas', 'home-lighting-diyas', 3, '{lantern,diya}'),
  ('home-table', 'Dinnerware', 'home-table-dinnerware', 1, '{plate,dinner set}'),
  ('home-table', 'Mugs & cups', 'home-table-mugs', 2, '{mug,cup}'),
  ('home-table', 'Serveware', 'home-table-serveware', 3, '{serving,platter}'),
  ('home-table', 'Table linen', 'home-table-linen', 4, '{table runner,placemat,napkin}'),
  ('accessories-bags', 'Handbags', 'accessories-bags-handbags', 1, '{handbag}'),
  ('accessories-bags', 'Totes', 'accessories-bags-totes', 2, '{tote}'),
  ('accessories-bags', 'Sling & crossbody', 'accessories-bags-sling', 3, '{sling,crossbody}'),
  ('accessories-bags', 'Clutches & potlis', 'accessories-bags-clutches', 4, '{clutch,potli}'),
  ('accessories-bags', 'Backpacks', 'accessories-bags-backpacks', 5, '{backpack}'),
  ('jewellery-earrings', 'Studs', 'jewellery-earrings-studs', 1, '{studs}'),
  ('jewellery-earrings', 'Hoops', 'jewellery-earrings-hoops', 2, '{hoops}'),
  ('jewellery-earrings', 'Jhumkas', 'jewellery-earrings-jhumkas', 3, '{jhumka,jhumki}'),
  ('jewellery-earrings', 'Drops & danglers', 'jewellery-earrings-drops', 4, '{drops,danglers}'))
  as c(parent, name, slug, sort, kw)
join categories p on p.slug = c.parent and p.parent_id is not null
on conflict (slug) do nothing;

-- Helpers ------------------------------------------------------------------------------------------------------------

-- A node and everything under it.
create function public._category_ids(p_slug text) returns setof uuid
language sql stable security definer set search_path = public, extensions as $$
  with recursive t as (select id from categories where slug = p_slug
                       union all select c.id from categories c join t on c.parent_id = t.id)
  select id from t
$$;

-- Rules a node follows: its own, else the nearest parent's.
create function public._category_rules(p_id uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'size_type', coalesce(c.size_type, p.size_type, g.size_type, 'none'),
    'gst_rate', coalesce(c.gst_rate, p.gst_rate, g.gst_rate),
    'manager_id', coalesce(c.manager_id, p.manager_id, g.manager_id),
    'manager', (select full_name from profiles where id = coalesce(c.manager_id, p.manager_id, g.manager_id)),
    'path', concat_ws(' › ', g.name, p.name, c.name))
  from categories c left join categories p on p.id = c.parent_id left join categories g on g.id = p.parent_id
  where c.id = p_id
$$;

-- A node is shown to customers when it and every node above it is switched on.
create function public._category_visible(p_id uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select c.is_active and coalesce(p.is_active, true) and coalesce(g.is_active, true)
  from categories c left join categories p on p.id = c.parent_id left join categories g on g.id = p.parent_id
  where c.id = p_id
$$;

-- A category's own picture, else the newest live product photo anywhere under it.
create or replace function public._category_image(p_category uuid) returns text
language sql stable security definer set search_path = public, extensions as $$
  select coalesce((select image from categories where id = p_category),
                  (select i.file_path from products p
                   join lateral (select file_path from product_images where product_id = p.id order by sort limit 1) i on true
                   where p.status = 'live'
                     and p.category_id in (select _category_ids((select slug from categories where id = p_category)))
                   order by p.created_at desc limit 1))
$$;

-- Full tree for pickers (brand portal, banners): catalogs > categories > sub-categories, switched-on nodes only. Same shape as before for the first two
-- levels; each category now also lists its sub-categories under "children".
create or replace function public.categories_tree() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', c.id, 'name', c.name, 'slug', c.slug, 'sort', c.sort, 'image', _category_image(c.id), 'own_image', c.image,
    'children', (select coalesce(jsonb_agg(jsonb_build_object(
                   'id', k.id, 'name', k.name, 'slug', k.slug, 'sort', k.sort, 'image', _category_image(k.id),
                   'own_image', k.image,
                   'children', (select coalesce(jsonb_agg(jsonb_build_object(
                                  'id', g.id, 'name', g.name, 'slug', g.slug, 'sort', g.sort, 'own_image', g.image)
                                  order by g.sort, g.name), '[]')
                                from categories g where g.parent_id = k.id and g.is_active))
                   order by k.sort, k.name), '[]')
                 from categories k where k.parent_id = c.id and k.is_active)) order by c.sort, c.name), '[]')
  from categories c where c.parent_id is null and c.is_active
$$;

-- Whether any live product sits in a node or under it.
create function public._category_has_live(p_id uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from products p join brands b on b.id = p.brand_id and b.status = 'approved'
                 where p.status = 'live'
                   and p.category_id in (select _category_ids((select slug from categories where id = p_id))))
$$;

-- The shop's tree for customers: like categories_tree, but only groups with something to buy, so a new catalog
-- appears in the app as soon as its first product goes live.
create function public._shop_tree() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', c.id, 'name', c.name, 'slug', c.slug, 'sort', c.sort, 'image', _category_image(c.id), 'own_image', c.image,
    'children', (select coalesce(jsonb_agg(jsonb_build_object(
                   'id', k.id, 'name', k.name, 'slug', k.slug, 'sort', k.sort, 'image', _category_image(k.id),
                   'own_image', k.image,
                   'children', (select coalesce(jsonb_agg(jsonb_build_object(
                                  'id', g.id, 'name', g.name, 'slug', g.slug, 'sort', g.sort,
                                  'image', _category_image(g.id), 'own_image', g.image)
                                  order by g.sort, g.name), '[]')
                                from categories g where g.parent_id = k.id and g.is_active and _category_has_live(g.id)))
                   order by k.sort, k.name), '[]')
                 from categories k where k.parent_id = c.id and k.is_active and _category_has_live(k.id)))
    order by c.sort, c.name), '[]')
  from categories c where c.parent_id is null and c.is_active and _category_has_live(c.id)
$$;

create or replace function public.storefront() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  return jsonb_build_object(
    'offers', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', id, 'title', title, 'subtitle', subtitle, 'image', image, 'colour', colour, 'link', link,
                 'coupon_code', coupon_code) order by sort, created_at), '[]')
               from offers where is_active),
    'coupons', (select coalesce(jsonb_agg(jsonb_build_object(
                  'code', c.code, 'title', c.title, 'kind', c.kind, 'value', c.value, 'min_order', c.min_order,
                  'max_discount', c.max_discount, 'valid_to', c.valid_to) order by c.min_order, c.code), '[]')
                from coupons c
                where c.is_public and c.is_active and now() between c.valid_from and c.valid_to
                  and (c.uses_left is null or c.uses_left > 0)
                  and (select count(*) from orders o where o.customer_id = uid and o.coupon_code = c.code
                       and o.status <> 'cancelled') < c.per_user_limit),
    'categories', _shop_tree());
end $$;

-- Browsing and search. A category includes everything under it. Search also matches the names and search words of a
-- product's category, its parent and its catalog, so "clothes", "ethnic" or "kajal" find the right products.
drop function public.browse(uuid, text, text, text, int, int, boolean);
create function public.browse(p_store uuid, p_category text default null, p_query text default null,
                              p_occasion text default null, p_limit int default 40, p_offset int default 0,
                              p_express boolean default null)
returns jsonb language sql stable security definer set search_path = public, extensions as $$
  with q as (select nullif(lower(trim(p_query)), '') as term),
  cat as (
    select c.id, lower(concat_ws(' ', c.name, p.name, g.name)) as names,
           array_cat(array_cat(c.keywords, coalesce(p.keywords, '{}')), coalesce(g.keywords, '{}')) as words
    from categories c left join categories p on p.id = c.parent_id left join categories g on g.id = p.parent_id
    where c.is_active and coalesce(p.is_active, true) and coalesce(g.is_active, true)
      and (p_category is null or c.id in (select _category_ids(p_category)))
  ),
  cards as (
    select p.id, p.title, b.name as brand, c.slug as category, p.occasions, p.is_express,
      (select min(s.price) from skus s where s.product_id = p.id and s.is_active) as price,
      (select s.mrp from skus s where s.product_id = p.id and s.is_active order by s.price, s.mrp limit 1) as mrp,
      (select s.colour_hex from skus s where s.product_id = p.id and s.is_active
       order by s.price, _size_rank(s.size) limit 1) as colour_hex,
      (select i.file_path from product_images i where i.product_id = p.id order by i.sort limit 1) as image,
      p.created_at > now() - interval '14 days' as is_new,
      exists (select 1 from skus s join inventory v on v.sku_id = s.id and v.store_id = p_store
              where s.product_id = p.id and s.is_active and v.on_hand - v.reserved > 0) as in_stock,
      case when (select term from q) is null then 0
           else greatest(word_similarity((select term from q), lower(p.title)),
                         word_similarity((select term from q), lower(b.name)),
                         word_similarity((select term from q), lower(c.name)),
                         case when (select term from q) = any (k.words) then 0.6 else 0 end) end as rank,
      p.created_at
    from products p
    join brands b on b.id = p.brand_id and b.status = 'approved'
    join categories c on c.id = p.category_id
    join cat k on k.id = p.category_id
    where p.status = 'live'
      and (p_occasion is null or p_occasion = any (p.occasions))
      and (p_express is null or p.is_express = p_express)
      and exists (select 1 from skus s where s.product_id = p.id and s.is_active)
      and ((select term from q) is null
           or strpos(lower(p.title), (select term from q)) > 0
           or strpos(lower(b.name), (select term from q)) > 0
           or strpos(k.names, (select term from q)) > 0
           or (select term from q) = any (k.words)
           or (select term from q) = any (p.occasions)
           or word_similarity((select term from q), lower(p.title)) > 0.4
           or word_similarity((select term from q), k.names) > 0.5)
  ),
  page as (
    select * from cards
    order by in_stock desc, rank desc, created_at desc, id
    limit least(greatest(p_limit, 1), 100) offset greatest(p_offset, 0)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'title', title, 'brand', brand, 'category', category, 'occasions', occasions, 'price', price,
    'mrp', mrp, 'colour_hex', colour_hex, 'image', image, 'is_new', is_new, 'in_stock', in_stock,
    'is_express', is_express)
    order by in_stock desc, rank desc, created_at desc, id), '[]')
  from page
$$;

-- Categories matching a search, for the "shop by category" chips above search results. Sub-categories and categories
-- only (not whole catalogs), nearest matches first, with where they sit, e.g. "Women › Kurtas & suits".
create function public.search_categories(p_query text, p_limit int default 8) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with q as (select nullif(lower(trim(p_query)), '') as term),
  m as (
    select c.id, c.name, c.slug, c.parent_id, p.name as parent, g.name as catalog, c.image, g.id is not null as is_sub,
           greatest(word_similarity((select term from q), lower(c.name)),
                    case when (select term from q) = any (c.keywords) then 0.9 else 0 end,
                    case when strpos(lower(c.name), (select term from q)) > 0 then 1 else 0 end) as score
    from categories c join categories p on p.id = c.parent_id left join categories g on g.id = p.parent_id
    where (select term from q) is not null and _category_visible(c.id) and _category_has_live(c.id)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'name', name, 'slug', slug, 'image', _category_image(id),
    'path', concat_ws(' › ', catalog, parent)) order by score desc, is_sub, name), '[]')
  from (select * from m where score >= 0.5 order by score desc, is_sub, name limit least(greatest(p_limit, 1), 20)) t
$$;

-- Ops: catalog management ----------------------------------------------------------------------------------------

-- One node for the ops tree, with product counts, the rules it follows and what's under it.
create function public._ops_catalog_node(p_id uuid, p_level int) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', c.id, 'name', c.name, 'slug', c.slug, 'sort', c.sort, 'level', p_level, 'is_active', c.is_active,
    'image', c.image, 'keywords', c.keywords, 'size_type', c.size_type, 'gst_rate', c.gst_rate,
    'manager_id', c.manager_id, 'rules', _category_rules(c.id),
    'products', (select count(*) from products p where p.category_id in (select _category_ids(c.slug))),
    'live', (select count(*) from products p where p.status = 'live' and p.category_id in (select _category_ids(c.slug))),
    'children', (select coalesce(jsonb_agg(_ops_catalog_node(k.id, p_level + 1) order by k.sort, k.name), '[]')
                 from categories k where k.parent_id = c.id))
  from categories c where c.id = p_id
$$;

-- The whole tree, switched-off nodes included.
create function public.ops_catalog() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(_ops_catalog_node(c.id, 0) order by c.sort, c.name), '[]')
          from categories c where c.parent_id is null);
end $$;

-- People who can be made catalog managers: the ops team.
create function public.ops_catalog_team() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', coalesce(p.full_name, '+' || p.phone),
                                                       'role', p.role) order by p.full_name), '[]')
          from profiles p where p.role in ('ops', 'admin'));
end $$;

-- Adds or edits a catalog (no parent), category (parent is a catalog) or sub-category (parent is a category).
-- Fields left out stay as they are; size_type, gst_rate and manager_id set to null mean "same as the parent".
create function public.ops_save_catalog_node(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  v_name text := nullif(trim(p ->> 'name'), '');
  v_parent text := nullif(trim(p ->> 'parent_slug'), '');
  parent categories;
  cur categories;
  v_kw text[];
begin
  if p ? 'keywords' then
    select coalesce(array_agg(distinct lower(trim(k))) filter (where trim(k) <> ''), '{}') into v_kw
    from jsonb_array_elements_text(p -> 'keywords') k;
  end if;
  if p ? 'name' and char_length(coalesce(v_name, '')) not between 2 and 40 then
    perform _fail('BAD_NAME', 'Names are 2 to 40 characters.');
  end if;
  if p ? 'manager_id' and p ->> 'manager_id' is not null
     and not exists (select 1 from profiles where id = (p ->> 'manager_id')::uuid and role in ('ops', 'admin')) then
    perform _fail('BAD_MANAGER', 'Catalog managers come from the ops team.');
  end if;

  if p ->> 'id' is null then
    if v_name is null then
      perform _fail('BAD_NAME', 'Names are 2 to 40 characters.');
    end if;
    if v_parent is not null then
      select * into parent from categories where slug = v_parent;
      if parent.id is null then
        perform _fail('BAD_PARENT', 'Pick where this goes.');
      end if;
      if parent.parent_id is not null and (select parent_id from categories where id = parent.parent_id) is not null then
        perform _fail('TOO_DEEP', 'Sub-categories can''t have their own sub-categories.');
      end if;
    end if;
    insert into categories (parent_id, name, slug, image, sort, is_active, size_type, gst_rate, keywords, manager_id)
    values (parent.id, v_name,
            trim(both '-' from regexp_replace(lower(coalesce(v_parent || '-', '') || v_name), '[^a-z0-9]+', '-', 'g')),
            nullif(trim(p ->> 'image'), ''),
            coalesce((p ->> 'sort')::int, (select coalesce(max(sort), 0) + 1 from categories
                                            where parent_id is not distinct from parent.id)),
            coalesce((p ->> 'is_active')::boolean, true), p ->> 'size_type', (p ->> 'gst_rate')::numeric,
            coalesce(v_kw, '{}'), (p ->> 'manager_id')::uuid)
    returning * into cur;
  else
    select * into cur from categories where id = (p ->> 'id')::uuid for update;
    if cur.id is null then
      perform _fail('CATEGORY_NOT_FOUND', 'We couldn''t find that category.');
    end if;
    update categories set
      name = coalesce(v_name, name),
      image = case when p ? 'image' then nullif(trim(p ->> 'image'), '') else image end,
      sort = coalesce((p ->> 'sort')::int, sort),
      is_active = coalesce((p ->> 'is_active')::boolean, is_active),
      size_type = case when p ? 'size_type' then p ->> 'size_type' else size_type end,
      gst_rate = case when p ? 'gst_rate' then (p ->> 'gst_rate')::numeric else gst_rate end,
      keywords = coalesce(v_kw, keywords),
      manager_id = case when p ? 'manager_id' then (p ->> 'manager_id')::uuid else manager_id end
    where id = cur.id returning * into cur;
  end if;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'save_catalog_node', 'categories', cur.id::text, to_jsonb(cur));
  return jsonb_build_object('id', cur.id, 'slug', cur.slug);
exception
  when unique_violation then
    perform _fail('DUPLICATE_CATEGORY', 'There''s already one with this name here.');
  when check_violation or invalid_text_representation then
    perform _fail('BAD_VALUE', 'Check the size type and GST (0 to 28%).');
end $$;

-- Moves every product in one node (and under it) to another node, e.g. before removing a category.
create function public.ops_move_catalog_products(p_from text, p_to text) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); dest uuid := (select id from categories where slug = p_to); n int;
begin
  if dest is null or not exists (select 1 from categories where slug = p_from) then
    perform _fail('CATEGORY_NOT_FOUND', 'We couldn''t find that category.');
  end if;
  if dest in (select _category_ids(p_from)) then
    perform _fail('BAD_MOVE', 'Pick a category outside this one.');
  end if;
  update products set category_id = dest where category_id in (select _category_ids(p_from));
  get diagnostics n = row_count;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'move_products', 'categories', p_from, jsonb_build_object('to', p_to, 'products', n));
  return n;
end $$;

-- Removes an empty node (no products, no sub-categories, no banner pointing at it). Otherwise switch it off.
create function public.ops_delete_catalog_node(p_id uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); c categories;
begin
  select * into c from categories where id = p_id;
  if c.id is null then
    perform _fail('CATEGORY_NOT_FOUND', 'We couldn''t find that category.');
  end if;
  if exists (select 1 from categories where parent_id = p_id) then
    perform _fail('HAS_CHILDREN', 'Remove or move what''s inside it first, or switch it off.');
  end if;
  if exists (select 1 from products where category_id = p_id) then
    perform _fail('HAS_PRODUCTS', 'Move its products to another category first, or switch it off.');
  end if;
  if exists (select 1 from offers where link = c.slug) then
    perform _fail('IN_USE', 'A banner opens this category. Change the banner first, or switch it off.');
  end if;
  delete from categories where id = p_id;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'delete_catalog_node', 'categories', p_id::text, to_jsonb(c));
end $$;

select public._apply_grants();
