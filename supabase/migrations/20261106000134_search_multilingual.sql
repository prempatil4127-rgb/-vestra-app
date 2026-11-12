-- Multilingual search. Shoppers type English, Hindi (देवनागरी), Hinglish ("laal kurta"), Marathi or Tamil, with
-- typos, and still find products:
--   - every product gets search tags in en/hi/hinglish/mr/ta: from a built-in dictionary straight away, then from a
--     local AI (search-worker/, Ollama) through a queue table; ops can edit them by hand
--   - a query is split into words, each word expanded through ops' synonyms and the dictionary, and matched against
--     title, brand, category and tags, with trigram similarity for typos
--   - every search is logged with its speed, clicks and add-to-bags, so Console can show the searches that found
--     nothing (each one is a lost order) and how search is doing by city
--   - AI tags wait for a person to approve them before search uses them; dictionary tags apply at once
--   - intent chips under the search box ("Shaadi ke liye", "दिवाळी सजावट") are synonyms ops mark as intents
-- Postgres only: the queue is a table, the worker pulls from it with the service key.

-- Text helpers ---------------------------------------------------------------------------------------------------------

-- One spelling for matching: lower case, Unicode NFC (so ड़ typed two ways is one letter), punctuation to spaces
-- (hyphens kept: "t-shirt"), zero-width joiners dropped, single spaces. Devanagari and Tamil are kept as they are.
create function public._search_norm(p text) returns text language sql immutable as $$
  select nullif(trim(regexp_replace(
           translate(lower(normalize(coalesce(p, ''), NFC)), '!"#$%&''()*+,./:;<=>?@[\]^_`{|}~।॥' || chr(8204) || chr(8205),
                     repeat(' ', 33)),
           '\s+', ' ', 'g')), '')
$$;

-- All of a product's tags as one lowercase line, for matching and the trigram index.
create function public._search_tags_text(p_tags jsonb) returns text language sql immutable as $$
  select coalesce(string_agg(distinct v, ' '), '')
  from jsonb_each(coalesce(p_tags, '{}')) l
  cross join lateral jsonb_array_elements_text(case when jsonb_typeof(l.value) = 'array' then l.value else '[]' end) v
$$;

-- Tables ---------------------------------------------------------------------------------------------------------------

create table public.product_search_tags (
  product_id uuid primary key references public.products (id) on delete cascade,
  tags jsonb not null default '{}',                     -- {"en": [...], "hi": [...], "hinglish": [...], "mr": [...], "ta": [...]}
  search_text text generated always as (public._search_tags_text(tags)) stored,
  source text not null default 'dictionary' check (source in ('ai', 'dictionary', 'manual')),
  -- The AI's tags wait here until ops approve them (then they join `tags`) or reject them. Search never reads them.
  pending_tags jsonb,
  review_status text not null default 'none' check (review_status in ('none', 'needs_review', 'approved', 'rejected')),
  reviewed_by uuid references public.profiles (id) on delete set null,
  reviewed_at timestamptz,
  updated_at timestamptz not null default now()
);
create index product_search_tags_review_idx on public.product_search_tags (updated_at) where review_status = 'needs_review';
create index product_search_tags_trgm_idx on public.product_search_tags using gin (search_text extensions.gin_trgm_ops);
alter table public.product_search_tags enable row level security;

-- The tagging queue. One pending job per product; a product changed while its job is being worked on gets a new one.
create table public.search_tag_jobs (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products (id) on delete cascade,
  reason text not null check (reason in ('new', 'changed', 'retag')),
  status text not null default 'pending' check (status in ('pending', 'working', 'done', 'failed', 'cancelled')),
  attempts int not null default 0,
  priority int not null default 0,                      -- 1: ops pressed "Generate with AI" and are waiting
  retry_at timestamptz,                                 -- after a failure, not before this
  last_error text,
  created_at timestamptz not null default now(),
  started_at timestamptz,
  finished_at timestamptz,
  updated_at timestamptz not null default now()
);
create unique index search_tag_jobs_one_pending_idx on public.search_tag_jobs (product_id) where status = 'pending';
create index search_tag_jobs_queue_idx on public.search_tag_jobs (created_at) where status in ('pending', 'working');
alter table public.search_tag_jobs enable row level security;

-- Ops' own words: "sangeet" → {lehenga, saree}. Applied to every query. One with an intent label is also a chip
-- under the app's search box.
create table public.search_synonyms (
  term text primary key,
  expands_to text[] not null,
  intent_label text,
  sort int not null default 0,
  updated_by uuid references public.profiles (id) on delete set null,
  updated_at timestamptz not null default now()
);
alter table public.search_synonyms enable row level security;

-- One row per search (the first page only). Lean: no product ids, no device. The city comes from the store.
create table public.search_events (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references public.profiles (id) on delete set null,
  store_id uuid references public.stores (id) on delete set null,
  query text not null,
  normalized text not null,
  results int not null,
  out_of_stock_only boolean not null default false,     -- it found things, but none in stock at that store
  from_suggestion boolean not null default false,
  latency_ms int not null default 0,
  created_at timestamptz not null default now()
);
create index search_events_created_idx on public.search_events (created_at);
create index search_events_user_idx on public.search_events (user_id, created_at);
create index search_events_zero_idx on public.search_events (created_at, normalized) where results = 0;
alter table public.search_events enable row level security;

-- What shoppers did with a search's results: opened a product, or put it in the bag. Once each per product.
create table public.search_actions (
  event_id uuid not null references public.search_events (id) on delete cascade,
  product_id uuid not null references public.products (id) on delete cascade,
  action text not null check (action in ('click', 'add_to_cart')),
  created_at timestamptz not null default now(),
  primary key (event_id, product_id, action)
);
create index search_actions_created_idx on public.search_actions (created_at);
alter table public.search_actions enable row level security;

-- The built-in dictionary: one concept (an English word) and what it is called in each language. Used to tag products
-- when the AI is down and to expand every query. Kind says what product text it is matched against when tagging.
create table public.search_dictionary (
  concept text not null,
  kind text not null check (kind in ('item', 'colour', 'occasion')),
  lang text not null check (lang in ('en', 'hi', 'hinglish', 'mr', 'ta')),
  term text not null,
  primary key (concept, lang, term),
  check (lang not in ('en', 'hinglish') or term ~ '^[a-z0-9 -]+$')
);
create index search_dictionary_term_idx on public.search_dictionary (term);
create index search_dictionary_trgm_idx on public.search_dictionary using gin (term extensions.gin_trgm_ops);
alter table public.search_dictionary enable row level security;

insert into public.search_dictionary (concept, kind, lang, term)
select d.concept, d.kind, l.lang, public._search_norm(t)
from (values
  -- Clothing and accessories
  ('kurta', 'item', '{kurta,kurti}'::text[], '{कुर्ता,कुर्ती,कुरता}'::text[], '{kurta,kurti,kurtaa,kurtha,kurtee}'::text[],
   '{कुर्ता,कुडता,कुर्ती}'::text[], '{குர்தா,குர்த்தா,குர்தி}'::text[]),
  ('saree', 'item', '{saree,sari}', '{साड़ी,साडी}', '{saree,sari,saadi,sadi,saari,saadee}', '{साडी,साड़ी,लुगडं,पातळ}', '{புடவை,சேலை,சாரி}'),
  ('lehenga', 'item', '{lehenga,ghagra}', '{लहंगा,लहँगा,घाघरा}', '{lehenga,lehnga,lahanga,ghagra,ghaghra}', '{लेहेंगा,घागरा}', '{லெஹங்கா,பாவாடை}'),
  ('dupatta', 'item', '{dupatta,stole}', '{दुपट्टा,चुनरी,चुन्नी}', '{dupatta,duppata,chunni,chunri,odhni}', '{ओढणी,दुपट्टा}', '{துப்பட்டா}'),
  ('salwar', 'item', '{salwar,churidar}', '{सलवार,चूड़ीदार}', '{salwar,shalwar,churidar}', '{सलवार}', '{சல்வார்}'),
  ('jeans', 'item', '{jeans,denim}', '{जींस,जीन्स}', '{jeans,jins}', '{जीन्स}', '{ஜீன்ஸ்}'),
  ('shirt', 'item', '{shirt}', '{शर्ट,कमीज़,कमीज}', '{shirt,kameez,kamij}', '{शर्ट,सदरा}', '{சட்டை,ஷர்ட்}'),
  ('t-shirt', 'item', '{t-shirt,tshirt,tee}', '{टी-शर्ट,टीशर्ट}', '{tshirt,t-shirt,tee}', '{टी-शर्ट}', '{டி-ஷர்ட்,டீஷர்ட்}'),
  ('dress', 'item', '{dress,frock,gown}', '{ड्रेस,फ्रॉक}', '{dress,frock}', '{ड्रेस,फ्रॉक}', '{உடை,கவுன்,டிரஸ்}'),
  ('top', 'item', '{top,blouse}', '{टॉप,ब्लाउज़,ब्लाउज}', '{top,blouse}', '{टॉप,ब्लाउज}', '{டாப்,ரவிக்கை}'),
  ('jacket', 'item', '{jacket,coat,blazer}', '{जैकेट,कोट}', '{jacket,coat}', '{जॅकेट,कोट}', '{ஜாக்கெட்,கோட்}'),
  ('trousers', 'item', '{trousers,pants}', '{पैंट,पतलून}', '{pant,pants,patloon}', '{पॅन्ट,विजार}', '{பேண்ட்,கால்சட்டை}'),
  ('co-ord', 'item', '{co-ord,coord}', '{को-ऑर्ड}', '{coord,co-ord,matching set}', '{को-ऑर्ड}', '{கோ-ஆர்ட்}'),
  ('jutti', 'item', '{jutti,mojari}', '{जूती,मोजड़ी}', '{jutti,juti,jooti,mojari}', '{मोजडी,जुती}', '{ஜூட்டி}'),
  ('shoes', 'item', '{shoes,footwear,sneakers,sandals}', '{जूते,जूता,चप्पल}', '{joote,joota,chappal}', '{बूट,चप्पल,पादत्राणे}', '{காலணி,செருப்பு,ஷூ}'),
  ('earrings', 'item', '{earrings,earring,jhumka}', '{झुमका,झुमके,बाली}', '{jhumka,jhumke,baali,earring}', '{झुमके,कानातले,डूल}', '{ஜிமிக்கி,கம்மல்,தோடு}'),
  ('bangles', 'item', '{bangles,bangle,kada,bracelet}', '{चूड़ी,चूड़ियाँ,कंगन}', '{choodi,chudi,churi,chudiyan,kangan}', '{बांगडी,बांगड्या}', '{வளையல்}'),
  ('necklace', 'item', '{necklace,choker}', '{हार,माला}', '{haar,mala,necklace}', '{हार,माळ}', '{நெக்லஸ்,ஆரம்}'),
  ('bag', 'item', '{bag,handbag,purse,tote,clutch,potli}', '{बैग,थैला,पर्स}', '{bag,thaila,jhola,purse,potli}', '{पिशवी,बॅग,पर्स}', '{பை,கைப்பை}'),
  -- Beauty
  ('kajal', 'item', '{kajal,kohl}', '{काजल}', '{kajal,kaajal,surma}', '{काजळ}', '{கண் மை,மை}'),
  ('eyeliner', 'item', '{eyeliner,liner}', '{आईलाइनर}', '{eyeliner}', '{आयलाइनर}', '{ஐலைனர்}'),
  ('lipstick', 'item', '{lipstick,lip tint,lip colour,lip gloss}', '{लिपस्टिक,लाली}', '{lipstick,lipistick}', '{लिपस्टिक}', '{லிப்ஸ்டிக்,உதட்டுச்சாயம்}'),
  ('nail polish', 'item', '{nail polish,nail paint,nail colour}', '{नेल पॉलिश,नेलपॉलिश}', '{nail polish,nailpolish,nail paint}', '{नेल पॉलिश}', '{நெயில் பாலிஷ்,நகப்பூச்சு}'),
  ('sunscreen', 'item', '{sunscreen,sunblock,spf}', '{सनस्क्रीन}', '{sunscreen,sun cream}', '{सनस्क्रीन}', '{சன்ஸ்கிரீன்}'),
  ('mehendi', 'item', '{mehendi,mehndi,henna}', '{मेहंदी,मेंहदी}', '{mehendi,mehndi,mehandi,menhdi}', '{मेंदी}', '{மருதாணி,மெஹந்தி}'),
  ('bindi', 'item', '{bindi}', '{बिंदी}', '{bindi,tikli}', '{टिकली}', '{பொட்டு}'),
  ('perfume', 'item', '{perfume,fragrance,attar,deo}', '{परफ्यूम,इत्र}', '{perfume,itr,ittar,attar}', '{अत्तर,परफ्यूम}', '{அத்தர்,சென்ட்,வாசனை திரவியம்}'),
  ('face wash', 'item', '{face wash,cleanser}', '{फेस वॉश}', '{face wash,facewash}', '{फेस वॉश}', '{ஃபேஸ் வாஷ்}'),
  -- Home decor
  ('diya', 'item', '{diya,deepak,oil lamp}', '{दीया,दिया,दीपक}', '{diya,diye,deepak,diva}', '{दिवा,पणती,दिवे,पणत्या}', '{அகல் விளக்கு,விளக்கு,தீபம்}'),
  ('candle', 'item', '{candle}', '{मोमबत्ती,कैंडल}', '{mombatti,candle}', '{मेणबत्ती}', '{மெழுகுவர்த்தி}'),
  ('toran', 'item', '{toran,bandhanwar,door hanging}', '{तोरण,बंदनवार}', '{toran,bandarwal,bandhanwar}', '{तोरण}', '{தோரணம்}'),
  ('rangoli', 'item', '{rangoli}', '{रंगोली}', '{rangoli}', '{रांगोळी}', '{கோலம்,ரங்கோலி}'),
  ('cushion', 'item', '{cushion,cushion cover}', '{कुशन,तकिया}', '{cushion,takiya}', '{उशी,कुशन}', '{குஷன்,தலையணை}'),
  ('curtain', 'item', '{curtain,drape}', '{पर्दा,पर्दे}', '{parda,parde,curtain}', '{पडदा,पडदे}', '{திரைச்சீலை}'),
  ('lamp', 'item', '{lamp,lantern}', '{लैंप,लालटेन}', '{lamp,lantern,laltain}', '{लॅम्प,कंदील}', '{மின் விளக்கு,லாந்தர்}'),
  ('vase', 'item', '{vase}', '{फूलदान}', '{phooldan,guldan,vase}', '{फुलदाणी}', '{பூச்சாடி,ஜாடி}'),
  ('bedsheet', 'item', '{bedsheet,bed sheet,bedding}', '{चादर,बेडशीट}', '{chadar,chaddar,bedsheet}', '{चादर,बेडशीट}', '{படுக்கை விரிப்பு,பெட்ஷீட்}'),
  ('wall art', 'item', '{wall art,painting,wall hanging}', '{पेंटिंग,दीवार सजावट}', '{painting,wall hanging,wall decor}', '{भिंत सजावट,चित्र}', '{சுவர் அலங்காரம்,ஓவியம்}'),
  ('planter', 'item', '{planter,pot}', '{गमला}', '{gamla}', '{कुंडी}', '{தொட்டி}'),
  -- Colours
  ('red', 'colour', '{red}', '{लाल}', '{laal,lal}', '{लाल}', '{சிவப்பு}'),
  ('black', 'colour', '{black}', '{काला,काली}', '{kaala,kala,kaali,kali}', '{काळा,काळी}', '{கருப்பு}'),
  ('white', 'colour', '{white}', '{सफ़ेद,सफेद}', '{safed,safaid}', '{पांढरा,पांढरी}', '{வெள்ளை}'),
  ('gold', 'colour', '{gold,golden}', '{सुनहरा,सुनहरी}', '{sunehra,sunehri,golden}', '{सोनेरी}', '{தங்க நிறம்,பொன்னிறம்}'),
  ('pink', 'colour', '{pink}', '{गुलाबी}', '{gulabi,rani pink}', '{गुलाबी}', '{இளஞ்சிவப்பு}'),
  ('blue', 'colour', '{blue,indigo,navy}', '{नीला,नीली}', '{neela,neeli,nila}', '{निळा,निळी}', '{நீலம்}'),
  ('green', 'colour', '{green,sage,olive}', '{हरा,हरी}', '{hara,hari}', '{हिरवा,हिरवी}', '{பச்சை}'),
  ('yellow', 'colour', '{yellow,mustard,marigold}', '{पीला,पीली}', '{peela,peeli,pila}', '{पिवळा,पिवळी}', '{மஞ்சள்}'),
  ('orange', 'colour', '{orange,saffron,rust}', '{नारंगी,केसरी}', '{narangi,kesari,bhagwa}', '{केशरी,नारिंगी}', '{ஆரஞ்சு,காவி}'),
  -- Occasions
  ('wedding', 'occasion', '{wedding,bridal}', '{शादी,विवाह,ब्याह}', '{shaadi,shadi,byah,vivah}', '{लग्न}', '{திருமணம்,கல்யாணம்}'),
  ('party', 'occasion', '{party}', '{पार्टी}', '{party}', '{पार्टी}', '{பார்ட்டி,விருந்து}'),
  ('festive', 'occasion', '{festive,festival,diwali,puja}', '{त्योहार,दिवाली,दीवाली,पूजा}', '{tyohar,diwali,deepawali,puja,pooja}',
   '{सण,दिवाळी,पूजा}', '{பண்டிகை,தீபாவளி,பூஜை}'),
  ('office', 'occasion', '{office,work,formal}', '{ऑफिस,दफ़्तर}', '{office,daftar}', '{ऑफिस,कार्यालय}', '{அலுவலகம்,ஆபீஸ்}'),
  ('haldi', 'occasion', '{haldi}', '{हल्दी}', '{haldi}', '{हळद}', '{மஞ்சள் நீராட்டு}')
) as d(concept, kind, en, hi, hinglish, mr, ta)
cross join lateral (values ('en', d.en), ('hi', d.hi), ('hinglish', d.hinglish), ('mr', d.mr), ('ta', d.ta)) l(lang, terms)
cross join lateral unnest(l.terms) t
on conflict do nothing;

-- Intent chips: what shoppers say they need, in their words, and what it should show.
insert into public.search_synonyms (term, expands_to, intent_label, sort)
select public._search_norm(x.term), x.expands_to, x.label, x.sort
from (values
  ('shaadi ke liye', '{lehenga,saree,sherwani,bridal,jutti,bangles}'::text[], 'Shaadi ke liye', 1),
  ('party look', '{dress,co-ord,sequin,bomber,lipstick}', 'Party look', 2),
  ('diwali ghar sajana', '{diya,toran,rangoli,candle,fairy lights,cushion}', 'Diwali ghar sajana', 3),
  ('office wear', '{kurta,shirt,trousers,chinos,kurti}', 'Office wear', 4),
  ('makeup', '{kajal,lipstick,eyeliner,nail paint,sunscreen,bindi}', 'Makeup', 5),
  ('शादी के लिए', '{lehenga,saree,sherwani,bridal,jutti,bangles}', 'शादी के लिए', 6),
  ('दिवाळी सजावट', '{diya,toran,rangoli,candle,fairy lights,cushion}', 'दिवाळी सजावट', 7),
  ('கல்யாண உடை', '{lehenga,saree,sherwani,bridal}', 'கல்யாண உடை', 8),
  -- The same intents in other words, without a chip of their own.
  ('party ke liye', '{dress,co-ord,sequin,bomber,lipstick}', null, 0),
  ('लग्नासाठी', '{lehenga,saree,sherwani,bridal,jutti,bangles}', null, 0),
  ('दफ्तर', '{kurta,shirt,trousers,chinos,kurti}', null, 0),
  ('मेकअप', '{kajal,lipstick,eyeliner,nail paint,sunscreen,bindi}', null, 0)
) as x(term, expands_to, label, sort);

-- Tagging --------------------------------------------------------------------------------------------------------------

-- The dictionary concepts some text is: every concept whose English or Hinglish word is in the item text (title and
-- category), the colour text or the occasion text.
create function public._search_text_concepts(p_items text, p_colours text, p_occasions text) returns text[]
language sql stable security definer set search_path = public, extensions as $$
  with f as (select ' ' || coalesce(_search_norm(p_items), '') || ' ' as items,
                    ' ' || coalesce(_search_norm(p_colours), '') || ' ' as colours,
                    ' ' || coalesce(_search_norm(p_occasions), '') || ' ' as occasions)
  select coalesce(array_agg(distinct d.concept), '{}')
  from search_dictionary d, f
  where d.lang in ('en', 'hinglish')
    and (case d.kind when 'colour' then f.colours when 'occasion' then f.occasions else f.items end)
        ~ (' ' || d.term || '(s|es)? ')
$$;

-- The dictionary concepts a product is: from its title and category (items), its colours and its occasions. The
-- description is left out: it is full of words that aren't what the product is ("no white cast").
create function public._search_dict_concepts(p_product uuid) returns text[]
language sql stable security definer set search_path = public, extensions as $$
  select _search_text_concepts(concat_ws(' ', p.title, c.name, pc.name, array_to_string(c.keywords, ' ')),
                               concat_ws(' ', p.title, (select string_agg(s.colour, ' ') from skus s
                                                        where s.product_id = p.id and s.is_active)),
                               concat_ws(' ', p.title, array_to_string(p.occasions, ' ')))
  from products p join categories c on c.id = p.category_id left join categories pc on pc.id = c.parent_id
  where p.id = p_product
$$;

-- Every word of some concepts, in all five languages, at most 25 per language.
create function public._search_concept_tags(p_concepts text[]) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_object_agg(lang, to_jsonb(terms[1:25])), '{}')
  from (select d.lang, array_agg(distinct d.term) as terms from search_dictionary d
        where d.concept = any (p_concepts) group by d.lang) x
$$;

-- Dictionary tags for a product.
create function public._search_dict_tags(p_product uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select _search_concept_tags(_search_dict_concepts(p_product))
$$;

-- Two tag sets as one: a's tags first, then b's, no repeats, at most 25 per language.
create function public._search_merge_tags(a jsonb, b jsonb) returns jsonb language sql immutable as $$
  select coalesce(jsonb_object_agg(lang, to_jsonb(tags[1:25])), '{}')
  from (select lang, array_agg(t order by src, n) as tags
        from (select distinct on (lang, t) lang, t, src, n
              from (select l.key as lang, v.t, s.src, v.n
                    from (values (1, a), (2, b)) s(src, j)
                    cross join lateral jsonb_each(coalesce(s.j, '{}')) l
                    cross join lateral jsonb_array_elements_text(l.value) with ordinality v(t, n)) x
              order by lang, t, src, n) y
        group by lang) z
$$;

-- Tags from the AI or Console, checked: known languages only, at most 25 per language, each 1 to 40 letters after
-- junk (emoji, punctuation, other scripts) is stripped. English, Devanagari and Tamil letters are allowed.
create function public._search_clean_tags(p_tags jsonb) returns jsonb
language plpgsql immutable as $$
declare
  l record;
  v jsonb;
  t text;
  out jsonb := '{}';
  list text[];
begin
  if p_tags is null or jsonb_typeof(p_tags) <> 'object' then
    perform _fail('BAD_TAGS', 'Tags must be a list of words for each language.');
  end if;
  for l in select key, value from jsonb_each(p_tags) loop
    if not (l.key = any (array['en', 'hi', 'hinglish', 'mr', 'ta'])) then
      perform _fail('BAD_LANGUAGE', 'Tags can be in en, hi, hinglish, mr or ta.');
    end if;
    if jsonb_typeof(l.value) <> 'array' then
      perform _fail('BAD_TAGS', 'Tags must be a list of words for each language.');
    end if;
    if jsonb_array_length(l.value) > 25 then
      perform _fail('TOO_MANY_TAGS', 'Up to 25 tags for each language.');
    end if;
    list := '{}';
    for v in select value from jsonb_array_elements(l.value) loop
      if jsonb_typeof(v) <> 'string' then
        perform _fail('BAD_TAGS', 'Tags must be a list of words for each language.');
      end if;
      t := _search_norm(regexp_replace(lower(normalize(v #>> '{}', NFC)), '[^a-z0-9 ऀ-ॿ஀-௿-]', ' ', 'g'));
      t := nullif(trim(both '-' from t), '');
      if char_length(t) > 40 then
        perform _fail('BAD_TAG', 'Each tag is 1 to 40 letters.');
      end if;
      if t is not null and not (t = any (list)) then
        list := list || t;
      end if;
    end loop;
    if cardinality(list) > 0 then
      out := out || jsonb_build_object(l.key, to_jsonb(list));
    end if;
  end loop;
  return out;
end $$;

-- Queues a product for the tagger (at most one pending job each). New and changed products get fresh dictionary tags
-- at once, so search finds them before the AI has run; approved AI tags (and AI tags waiting for review) may no longer
-- fit a changed product, so they make way until new ones are approved. Products ops tagged by hand keep their tags
-- and are only queued when ops ask (retag).
create function public._search_enqueue(p_product uuid, p_reason text, p_priority int default 0) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_source text;
  v_new int;
begin
  select source into v_source from product_search_tags where product_id = p_product;
  if v_source = 'manual' and p_reason <> 'retag' then
    return false;
  end if;
  if p_reason <> 'retag' then
    insert into product_search_tags (product_id, tags, source) values (p_product, _search_dict_tags(p_product), 'dictionary')
    on conflict (product_id) do update set tags = excluded.tags, source = 'dictionary', pending_tags = null,
      review_status = 'none', updated_at = now();
  end if;
  insert into search_tag_jobs (product_id, reason, priority) values (p_product, p_reason, p_priority)
  on conflict (product_id) where status = 'pending' do update set priority = excluded.priority
    where search_tag_jobs.priority < excluded.priority;
  get diagnostics v_new = row_count;
  return v_new > 0;
end $$;

create function public._search_product_changed() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_enqueue(new.id, case tg_op when 'INSERT' then 'new' else 'changed' end);
  return null;
end $$;

create trigger search_tag_new after insert on public.products
  for each row execute function public._search_product_changed();
create trigger search_tag_changed after update of title, description, category_id, brand_id, occasions on public.products
  for each row when (old.title is distinct from new.title or old.description is distinct from new.description
                     or old.category_id is distinct from new.category_id or old.brand_id is distinct from new.brand_id
                     or old.occasions is distinct from new.occasions)
  execute function public._search_product_changed();

-- Colours live on SKUs: new SKUs (one statement may add many) and a changed colour retag their product.
create function public._search_skus_added() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_enqueue(x.product_id, 'changed') from (select distinct product_id from added) x;
  return null;
end $$;

create function public._search_sku_colour_changed() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _search_enqueue(new.product_id, 'changed');
  return null;
end $$;

create trigger search_tag_skus_added after insert on public.skus referencing new table as added
  for each statement execute function public._search_skus_added();
create trigger search_tag_sku_colour after update of colour on public.skus
  for each row when (old.colour is distinct from new.colour) execute function public._search_sku_colour_changed();

-- Matching -------------------------------------------------------------------------------------------------------------

-- One query word (or a dictionary/synonym phrase of up to three words) and everything it may mean: itself, ops'
-- synonyms, and every word of the dictionary concepts it is (or, for a typo of 4+ letters, looks like).
create function public._search_group(p_gram text) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with alts as (
    select p_gram as term, 'query' as via, 0 as ord, 0::bigint as k
    union all
    select _search_norm(u.x), 'synonym', 1, u.k from search_synonyms s cross join lateral unnest(s.expands_to) with ordinality u(x, k)
    where s.term = p_gram
    union all
    select e.term, 'dictionary', 2, 0
    from search_dictionary d join search_dictionary e on e.concept = d.concept
    where d.term = p_gram or (char_length(p_gram) >= 4 and similarity(d.term, p_gram) >= 0.6)),
  one as (select distinct on (term) term, via, ord, k from alts where term is not null order by term, ord, k)
  select jsonb_build_object('gram', p_gram, 'terms', jsonb_agg(term order by ord, k, term), 'via', jsonb_agg(via order by ord, k, term))
  from one
$$;

-- A query as groups, longest dictionary or synonym phrase first ("nail polish" is one group, "laal saadi" two).
-- Filler words ("for", "ke", "लिए") are left out unless they are part of a phrase ("shaadi ke liye"). At most 8 words.
create function public._search_groups(p_query text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  w text[] := (regexp_split_to_array(_search_norm(left(p_query, 120)), ' '))[1:8];
  n int := coalesce(cardinality(w), 0);
  i int := 1;
  len int;
  gram text;
  out jsonb := '[]';
begin
  while i <= n loop
    len := 1;
    for k in reverse least(3, n - i + 1) .. 2 loop
      gram := array_to_string(w[i:i + k - 1], ' ');
      if exists (select 1 from search_synonyms where term = gram) or exists (select 1 from search_dictionary where term = gram) then
        len := k;
        exit;
      end if;
    end loop;
    gram := array_to_string(w[i:i + len - 1], ' ');
    if len > 1 or not (gram = any (array['with', 'for', 'and', 'the', 'ke', 'ki', 'ka', 'liye', 'wala', 'wali', 'ko', 'hai',
                                         'hain', 'mein', 'me', 'mujhe', 'chahiye', 'pe', 'par', 'के', 'की', 'का', 'लिए',
                                         'को', 'है', 'में', 'मुझे', 'चाहिए', 'साठी', 'ला', 'ஓட'])) then
      out := out || jsonb_build_array(_search_group(gram));
    end if;
    i := i + len;
  end loop;
  return out;
end $$;

-- Every live product that matches at least one group, with how many groups it matched, a score and why.
-- Words match whole (plus a plural s/es), so लाल doesn't match लालटेन. Per group the best match counts: the shopper's own word in the title or brand 3, in the category 2.5, in the tags 2;
-- a synonym or dictionary word half a point less; a typo-tolerant (trigram) match 1, only for words of 5+ letters ("ghar" is not a typo of "ghagra") the dictionary
-- and synonyms don't know ("दिवा" is a diya, not a near-miss of दिवाली). Brands match only the shopper's own word: a
-- dictionary word must not pull in a whole brand ("काजल" means kohl, but not every product of the brand Kohl & Co).
-- shortcut: scans every live product per search (fine for a few thousand); add a trigram prefilter when it grows.
create function public._search_hits(p_groups jsonb)
returns table (product_id uuid, matched int, score numeric, reasons jsonb)
language sql stable security definer set search_path = public, extensions as $$
  with g as (
    select x.n, x.g ->> 'gram' as gram,
           array(select jsonb_array_elements_text(x.g -> 'terms')) as terms,
           array(select jsonb_array_elements_text(x.g -> 'via')) as via
    from jsonb_array_elements(coalesce(p_groups, '[]')) with ordinality x(g, n)),
  prod as (
    select p.id, t.tags,
      ' ' || coalesce(_search_norm(p.title), '') || ' ' as title,
      ' ' || coalesce(_search_norm(b.name), '') || ' ' as brand,
      ' ' || coalesce(_search_norm(concat_ws(' ', c.name, pc.name, gc.name, array_to_string(c.keywords, ' '),
               array_to_string(pc.keywords, ' '), array_to_string(gc.keywords, ' '), array_to_string(p.occasions, ' '), p.gender,
               (select string_agg(distinct s.colour, ' ') from skus s where s.product_id = p.id and s.is_active))), '') || ' ' as cat,
      ' ' || coalesce(t.search_text, '') || ' ' as tagtext
    from products p
    join brands b on b.id = p.brand_id and b.status = 'approved'
    join categories c on c.id = p.category_id
    left join categories pc on pc.id = c.parent_id
    left join categories gc on gc.id = pc.parent_id
    left join product_search_tags t on t.product_id = p.id
    where p.status = 'live'),
  m as (
    select p.id, p.tags, g.n, g.gram, best.score, best.field, best.term, best.via
    from prod p cross join g
    cross join lateral (
      select o.* from (
        select (case h.field when 'tag' then 2.0 when 'category' then 2.5 else 3.0 end)
                 - (case when a.via = 'query' then 0 else 0.5 end) as score, h.field, a.term, a.via
        from unnest(g.terms, g.via) a(term, via)
        cross join lateral (values ('title', p.title), ('brand', p.brand), ('category', p.cat), ('tag', p.tagtext)) h(field, txt)
        where (h.field <> 'brand' or a.via = 'query')
          and (strpos(h.txt, ' ' || a.term || ' ') > 0 or strpos(h.txt, ' ' || a.term || 's ') > 0
               or strpos(h.txt, ' ' || a.term || 'es ') > 0)
        union all
        select 1.0, 'fuzzy', g.gram, 'query'
        where char_length(g.gram) >= 5 and cardinality(g.terms) = 1 and word_similarity(g.gram, p.title || p.brand || p.cat || p.tagtext) >= 0.6
      ) o order by o.score desc limit 1) best)
  select m.id, count(*)::int, sum(m.score),
         jsonb_agg(jsonb_build_object('group', m.gram, 'field', m.field, 'term', m.term, 'via', m.via,
           'lang', case when m.field = 'tag' then
                     (select l.key from jsonb_each(m.tags) l
                      where exists (select 1 from jsonb_array_elements_text(l.value) v where strpos(' ' || v || ' ', ' ' || m.term || ' ') > 0)
                      order by l.key = 'en' desc, l.key limit 1) end) order by m.n)
  from m group by m.id
$$;

-- The products a query finds, best first: only those matching the most groups ("laal saadi": red sarees, not every
-- red thing), in stock at the store first, then by score and newest. At most 500.
create function public._search_ranked(p_store uuid, p_query text)
returns table (product_id uuid, matched int, score numeric, reasons jsonb, in_stock boolean)
language sql stable security definer set search_path = public, extensions as $$
  with h as (select * from _search_hits(_search_groups(p_query))),
  top as (select * from h where h.matched = (select max(matched) from h)),
  st as (select top.*, p.created_at,
                exists (select 1 from skus s join inventory v on v.sku_id = s.id and v.store_id = p_store
                        where s.product_id = p.id and s.is_active and v.on_hand - v.reserved > 0) as in_stock
         from top join products p on p.id = top.product_id)
  select st.product_id, st.matched, st.score, st.reasons, st.in_stock
  from st order by st.in_stock desc, st.score desc, st.created_at desc, st.product_id
  limit 500
$$;

-- Browse cards for ids in the given order, with browse's filters. browse returns at most 100 cards a call, so the
-- ids go in chunks until the page is full.
create function public._search_cards(p_ids uuid[], p_store uuid, p_category text, p_occasion text, p_limit int, p_offset int,
                                     p_express boolean, p_brand uuid, p_min_price bigint, p_max_price bigint, p_sizes text[],
                                     p_brands uuid[], p_colours text[], p_occasions text[]) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_need int := greatest(coalesce(p_offset, 0), 0) + least(greatest(coalesce(p_limit, 40), 1), 100);
  v_out jsonb := '[]';
  v_chunk uuid[];
  i int := 1;
begin
  while i <= coalesce(cardinality(p_ids), 0) and jsonb_array_length(v_out) < v_need loop
    v_chunk := p_ids[i:i + 99];
    v_out := v_out || coalesce((
      select jsonb_agg(e order by array_position(v_chunk, (e ->> 'id')::uuid))
      from jsonb_array_elements(browse(p_store, p_category, null, p_occasion, 100, 0, p_express, v_chunk, p_brand, null,
                                       p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions)) e), '[]');
    i := i + 100;
  end loop;
  return coalesce((select jsonb_agg(e order by n) from jsonb_array_elements(v_out) with ordinality x(e, n)
                   where n > greatest(coalesce(p_offset, 0), 0) and n <= v_need), '[]');
end $$;

-- Shopper search ------------------------------------------------------------------------------------------------------

-- Search in any of the five languages. Same filter arguments (minus p_ids) as browse. Returns
-- {event_id, results}: results are browse cards; event_id names this search for track_search_action (null for later
-- pages, an empty query, p_log false, or past 30 logged searches a minute for one person; the app keeps page one's).
-- With p_sort the matches are sorted like browse; without it, best match first. p_from_suggestion: the shopper picked
-- a suggestion or an intent chip. p_log false: a reload for new filters, not a new search.
create function public.search_products(p_store uuid, p_query text, p_category text default null, p_occasion text default null,
                                       p_limit int default 40, p_offset int default 0, p_express boolean default null,
                                       p_brand uuid default null, p_sort text default null, p_min_price bigint default null,
                                       p_max_price bigint default null, p_sizes text[] default null, p_brands uuid[] default null,
                                       p_colours text[] default null, p_occasions text[] default null,
                                       p_from_suggestion boolean default false, p_log boolean default true) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  v_started timestamptz := clock_timestamp();
  v_norm text := _search_norm(left(p_query, 120));
  v_uid uuid := (select id from profiles where id = auth.uid());
  v_ids uuid[];
  v_cards jsonb;
  v_event uuid;
begin
  if v_norm is null then
    return jsonb_build_object('event_id', null, 'results',
      browse(p_store, p_category, null, p_occasion, p_limit, p_offset, p_express, null, p_brand, p_sort,
             p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions));
  end if;
  v_ids := coalesce((select array_agg(r.product_id order by r.n)
                      from _search_ranked(p_store, v_norm) with ordinality r(product_id, matched, score, reasons, in_stock, n)),
                     '{}');
  v_cards := case when p_sort is not null
                  then browse(p_store, p_category, null, p_occasion, p_limit, p_offset, p_express, v_ids, p_brand, p_sort,
                              p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions)
                  else _search_cards(v_ids, p_store, p_category, p_occasion, p_limit, p_offset, p_express, p_brand,
                                     p_min_price, p_max_price, p_sizes, p_brands, p_colours, p_occasions) end;
  -- Results are what the shopper saw after filters. Logging stops at 30 searches a minute per person (rate limit).
  if coalesce(p_offset, 0) <= 0 and coalesce(p_log, true)
     and (select count(*) from search_events where user_id is not distinct from v_uid
                                                and created_at > now() - interval '1 minute') < 30 then
    insert into search_events (user_id, store_id, query, normalized, results, out_of_stock_only, from_suggestion, latency_ms)
    values (v_uid, (select id from stores where id = p_store), left(trim(p_query), 120), v_norm, jsonb_array_length(v_cards),
            jsonb_array_length(v_cards) > 0
              and not exists (select 1 from jsonb_array_elements(v_cards) c where (c ->> 'in_stock')::boolean),
            coalesce(p_from_suggestion, false),
            greatest(0, round(extract(epoch from clock_timestamp() - v_started) * 1000))::int)
    returning id into v_event;
  end if;
  return jsonb_build_object('event_id', v_event, 'results', v_cards);
end $$;

-- The shopper opened a product (click) or put it in the bag (add_to_cart) from their own search. Once each.
create function public.track_search_action(p_event uuid, p_action text, p_product uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := _uid();
begin
  if p_action is null or p_action not in ('click', 'add_to_cart') then
    perform _fail('BAD_ACTION', 'Action is click or add_to_cart.');
  end if;
  if not exists (select 1 from search_events where id = p_event and user_id = v_uid) then
    perform _fail('NOT_FOUND', 'No such search.');
  end if;
  if not exists (select 1 from products where id = p_product and status = 'live') then
    perform _fail('NOT_FOUND', 'No such product.');
  end if;
  insert into search_actions (event_id, product_id, action) values (p_event, p_product, p_action) on conflict do nothing;
end $$;

-- Up to 8 chips for under the app's search box: tapping one searches its query (with p_from_suggestion).
create function public.search_intents() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('label', intent_label, 'query', term,
                                               'script', case when term ~ '[\u0B80-\u0BFF]' then 'tamil'
                                                              when term ~ '[\u0900-\u097F]' then 'devanagari'
                                                              else 'latin' end) order by sort, term), '[]')
  from (select * from search_synonyms where intent_label is not null order by sort, term limit 8) x
$$;

-- 20261024000099_account_filters_bag.sql, plus: words in other languages and Hinglish suggest the categories they
-- mean ("कुर्ता", "saadi"), and products are found by their tags too.
create or replace function public.search_suggest(p_query text, p_store uuid default null) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with q as (select _search_norm(left(p_query, 60)) as term),
  -- English words the query means, also while it is still being typed: "कुर्" → kurta, kurti.
  en as (
    select coalesce(array_agg(distinct e.term), '{}') as words
    from search_dictionary d join search_dictionary e on e.concept = d.concept and e.lang = 'en'
    where char_length((select term from q)) >= 2 and d.term like (select term from q) || '%'),
  hits as (
    select 'category' as kind, c.name as label, c.slug as ref, 3 as weight,
           case when lower(c.name) like (select term from q) || '%' then 2 else 1 end as starts
    from categories c
    where (select term from q) is not null and _category_visible(c.id) and _category_has_live(c.id)
      and (strpos(lower(c.name), (select term from q)) > 0
           or c.keywords && (select words from en)
           or exists (select 1 from unnest((select words from en)) w where strpos(lower(c.name), w) > 0))
    union all
    select 'brand', b.name, b.id::text, 2, case when lower(b.name) like (select term from q) || '%' then 2 else 1 end
    from brands b
    where (select term from q) is not null and b.status = 'approved' and strpos(lower(b.name), (select term from q)) > 0
      and exists (select 1 from products p where p.brand_id = b.id and p.status = 'live')
    union all
    select 'product', p.title, p.id::text, 1, case when lower(p.title) like (select term from q) || '%' then 2 else 1 end
    from products p join brands b on b.id = p.brand_id and b.status = 'approved'
    left join product_search_tags t on t.product_id = p.id
    where (select term from q) is not null and p.status = 'live'
      and (strpos(lower(p.title), (select term from q)) > 0 or word_similarity((select term from q), lower(p.title)) > 0.5
           or strpos(' ' || t.search_text, ' ' || (select term from q)) > 0)
  )
  select coalesce(jsonb_agg(jsonb_build_object('kind', kind, 'label', label, 'ref', ref)
                            order by starts desc, weight desc, label), '[]')
  from (select * from (select distinct on (kind, lower(label)) * from hits order by kind, lower(label), starts desc) d
        order by starts desc, weight desc, label limit 8) top
$$;

-- Worker (service key only) --------------------------------------------------------------------------------------------

-- Takes up to p_limit pending jobs, ops' "Generate with AI" first (other workers skip them), and returns what the AI
-- needs about each product.
-- A job left 'working' for 10 minutes (a worker that died) goes back to the queue; a failed one waits for retry_at.
-- The worker claims one job at a time, so started_at is when it really started.
create function public.search_claim_tag_jobs(p_limit int default 5) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_ids uuid[];
begin
  update search_tag_jobs j set status = case when exists (select 1 from search_tag_jobs o
                                                           where o.product_id = j.product_id and o.status = 'pending')
                                             then 'cancelled' else 'pending' end,
                               last_error = 'timed out', updated_at = now()
  where j.status = 'working' and j.started_at < now() - interval '10 minutes';

  with picked as (
    select j.id from search_tag_jobs j
    where j.status = 'pending' and (j.retry_at is null or j.retry_at <= now())
      and not exists (select 1 from search_tag_jobs w where w.product_id = j.product_id and w.status = 'working')
    order by j.priority desc, j.created_at
    limit least(greatest(coalesce(p_limit, 5), 1), 50)
    for update skip locked),
  claimed as (
    update search_tag_jobs j set status = 'working', started_at = now(), updated_at = now()
    from picked where j.id = picked.id
    returning j.id)
  select array_agg(id) into v_ids from claimed;

  return (
    select coalesce(jsonb_agg(jsonb_build_object(
             'job_id', c.id, 'product_id', p.id, 'title', p.title, 'description', p.description, 'brand', b.name,
             'category', cat.name, 'parent_category', pc.name, 'gender', p.gender, 'fabric', p.fabric,
             'colours', (select coalesce(jsonb_agg(distinct s.colour), '[]') from skus s where s.product_id = p.id and s.is_active),
             'occasions', to_jsonb(p.occasions), 'attempts', c.attempts, 'priority', c.priority,
             'known_tags', _search_dict_tags(p.id))
           order by c.priority desc, c.created_at), '[]')
    from search_tag_jobs c
    join products p on p.id = c.product_id
    join brands b on b.id = p.brand_id
    join categories cat on cat.id = p.category_id
    left join categories pc on pc.id = cat.parent_id
    where c.id = any (v_ids));
end $$;

-- Drops item words that are not this product from AI tags: small models mix words up (Tamil "shirt" on a saree). A tag
-- that names the product's own item keeps every word ("saree blouse", "lehenga choli dupatta").
create function public._search_drop_foreign(p_tags jsonb, p_product uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_concepts text[] := _search_dict_concepts(p_product);
  l record;
  v record;
  f record;
  t text;
  list jsonb;
  out jsonb := '{}';
begin
  for l in select key, value from jsonb_each(coalesce(p_tags, '{}')) loop
    list := '[]';
    for v in select x.tag from jsonb_array_elements_text(l.value) with ordinality x(tag, n) order by x.n loop
      t := ' ' || v.tag || ' ';
      if not exists (select 1 from search_dictionary d where d.kind = 'item' and d.concept = any (v_concepts)
                                                         and strpos(t, ' ' || d.term || ' ') > 0) then
        for f in select d.term from search_dictionary d
                 where d.kind = 'item' and not (d.concept = any (v_concepts)) and strpos(t, ' ' || d.term || ' ') > 0
                 order by char_length(d.term) desc loop
          t := replace(t, ' ' || f.term || ' ', ' ');
        end loop;
      end if;
      t := _search_norm(t);
      if t is not null and not (list ? t) then
        list := list || to_jsonb(t);
      end if;
    end loop;
    if jsonb_array_length(list) > 0 then
      out := out || jsonb_build_object(l.key, list);
    end if;
  end loop;
  return out;
end $$;

-- Saves the worker's result for a product and closes its job (p_job; a job requeued meanwhile is closed too). AI tags
-- are not used by search yet: they wait for ops to review them (pending_tags, review_status 'needs_review'), unless
-- they add nothing to what search already has (status 'unchanged', so a nightly retag doesn't flood the review
-- queue). p_tags null (or source 'dictionary') refreshes the dictionary tags only. Tags ops set by hand are kept
-- unless ops asked for this job.
create function public.search_save_tags(p_product uuid, p_tags jsonb, p_source text default 'ai', p_job uuid default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_clean jsonb;
  v_source text;
  v_live jsonb;
  v_tags jsonb;
  v_status text;
begin
  if p_source is null or p_source not in ('ai', 'dictionary') then
    perform _fail('BAD_SOURCE', 'Tags come from ai or dictionary.');
  end if;
  v_clean := case when p_tags is null or p_source = 'dictionary' then '{}' else _search_clean_tags(p_tags) end;
  if not exists (select 1 from products where id = p_product) then
    perform _fail('NOT_FOUND', 'No such product.');
  end if;
  select source, tags into v_source, v_live from product_search_tags where product_id = p_product;
  if v_source = 'manual' and not exists (select 1 from search_tag_jobs where product_id = p_product and status = 'working') then
    return jsonb_build_object('product_id', p_product, 'saved', false, 'source', 'manual');
  end if;
  v_clean := _search_drop_foreign(v_clean, p_product);
  if v_clean <> '{}' and not exists (select 1 from jsonb_each(v_clean) l cross join lateral jsonb_array_elements_text(l.value) v(t)
                                     where not (coalesce(v_live -> l.key, '[]') ? v.t)) then
    v_status := 'unchanged';
    v_source := 'ai';
    v_tags := v_clean;
  elsif v_clean <> '{}' then
    insert into product_search_tags (product_id, tags, source, pending_tags, review_status)
    values (p_product, _search_dict_tags(p_product), 'dictionary', v_clean, 'needs_review')
    on conflict (product_id) do update set pending_tags = excluded.pending_tags, review_status = 'needs_review',
                                           updated_at = now();
    v_status := 'needs_review';
    v_source := 'ai';
    v_tags := v_clean;
  else
    v_tags := _search_dict_tags(p_product);
    v_source := 'dictionary';
    v_status := 'applied';
    insert into product_search_tags (product_id, tags, source) values (p_product, v_tags, 'dictionary')
    on conflict (product_id) do update set tags = case when product_search_tags.source = 'dictionary' then excluded.tags
                                                       else product_search_tags.tags end,
                                           updated_at = now();
  end if;
  update search_tag_jobs set status = 'done', last_error = null, finished_at = now(), updated_at = now()
  where product_id = p_product and (status = 'working' or (id = p_job and status = 'pending'));
  return jsonb_build_object('product_id', p_product, 'saved', true, 'source', v_source, 'status', v_status, 'tags', v_tags);
end $$;

-- A job the worker couldn't finish (the AI failed or answered badly, or saving failed): the error is kept, and it goes
-- back to the queue to try again in a few minutes, or is failed after the third attempt. A job that already finished
-- (or was requeued after a timeout) is not an error: its current state is returned.
create function public.search_fail_tag_job(p_job uuid, p_error text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare j search_tag_jobs;
begin
  update search_tag_jobs t set attempts = t.attempts + 1, last_error = left(coalesce(p_error, 'unknown error'), 300),
         updated_at = now(),
         status = case when t.attempts + 1 >= 3 then 'failed'
                       when t.status = 'working' and exists (select 1 from search_tag_jobs o
                                                             where o.product_id = t.product_id and o.status = 'pending')
                         then 'cancelled'
                       else 'pending' end,
         retry_at = now() + make_interval(mins => 2 * (t.attempts + 1)),
         finished_at = case when t.attempts + 1 >= 3 then now() end
  where t.id = p_job and t.status in ('working', 'pending')
  returning t.* into j;
  if j.id is null then
    select * into j from search_tag_jobs where id = p_job;
    if j.id is null then
      perform _fail('NOT_FOUND', 'No such job.');
    end if;
  end if;
  return jsonb_build_object('job_id', j.id, 'status', j.status, 'attempts', j.attempts, 'retry_at', j.retry_at);
end $$;

-- Retention: searches lose who made them after 30 days and are deleted after 90 (with their clicks). Daily (cron).
create function public.search_purge() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_anon int;
  v_deleted int;
begin
  update search_events set user_id = null where user_id is not null and created_at < now() - interval '30 days';
  get diagnostics v_anon = row_count;
  delete from search_events where created_at < now() - interval '90 days';
  get diagnostics v_deleted = row_count;
  return jsonb_build_object('anonymised', v_anon, 'deleted', v_deleted);
end $$;

-- Console: Search -----------------------------------------------------------------------------------------------------

-- Console > Search dashboard for the last p_days days (1, 7 or 30), optionally one city.
create function public.ops_search_overview(p_days int default 7, p_city text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_since timestamptz;
begin
  perform _ops();
  if p_days is null or p_days not in (1, 7, 30) then
    perform _fail('BAD_PERIOD', 'Pick 1, 7 or 30 days.');
  end if;
  v_since := now() - make_interval(days => p_days);
  return (
  with _search_period as (
    select e.id, e.user_id, e.normalized, e.results, e.latency_ms, e.out_of_stock_only, e.from_suggestion,
           coalesce(_city_of(s), 'Unknown') as city, e.created_at
    from search_events e left join stores s on s.id = e.store_id
    where e.created_at > v_since and (p_city is null or coalesce(_city_of(s), 'Unknown') = p_city))
  select jsonb_build_object(
    'days', p_days, 'city', p_city,
    'searches', (select jsonb_build_object(
                   'total', count(*), 'unique_visitors', count(distinct user_id),
                   'signed_in_visitors', count(distinct user_id), 'guest_searches', count(*) filter (where user_id is null),
                   'zero_results', count(*) filter (where results = 0),
                   'zero_rate', coalesce(round(count(*) filter (where results = 0)::numeric / nullif(count(*), 0), 3), 0),
                   'out_of_stock_only', count(*) filter (where out_of_stock_only),
                   'from_suggestions', count(*) filter (where from_suggestion),
                   'clicked', (select count(distinct a.event_id) from search_actions a join _search_period e on e.id = a.event_id
                               where a.action = 'click'),
                   'click_through_rate', coalesce(round((select count(distinct a.event_id) from search_actions a
                                                         join _search_period e on e.id = a.event_id where a.action = 'click')::numeric
                                                        / nullif(count(*), 0), 3), 0),
                   'add_to_cart', (select count(*) from search_actions a join _search_period e on e.id = a.event_id
                                   where a.action = 'add_to_cart'),
                   'latency_p50_ms', coalesce(round(percentile_cont(0.5) within group (order by latency_ms))::int, 0),
                   'latency_p95_ms', coalesce(round(percentile_cont(0.95) within group (order by latency_ms))::int, 0))
                 from _search_period),
    'by_city', (select coalesce(jsonb_agg(jsonb_build_object('city', city, 'searches', n, 'zero_results', z) order by n desc, city), '[]')
                from (select city, count(*) as n, count(*) filter (where results = 0) as z from _search_period group by city) c),
    'zero_queries', (select coalesce(jsonb_agg(jsonb_build_object('query', z.q, 'count', z.n, 'last_at', z.last_at)
                                               order by z.n desc, z.last_at desc), '[]')
                     from (select normalized as q, count(*) as n, max(created_at) as last_at from _search_period
                           where results = 0 group by normalized order by n desc, last_at desc limit 20) z),
    'top_queries', (select coalesce(jsonb_agg(jsonb_build_object('query', z.q, 'count', z.n, 'results', z.r)
                                              order by z.n desc, z.q), '[]')
                    from (select normalized as q, count(*) as n, (array_agg(results order by created_at desc))[1] as r
                          from _search_period group by normalized order by n desc, q limit 20) z),
    'top_clicked', (select coalesce(jsonb_agg(jsonb_build_object('product_id', z.id, 'title', z.title, 'clicks', z.clicks,
                                                                 'add_to_cart', z.carts) order by z.clicks desc, z.title), '[]')
                    from (select p.id, p.title, count(*) filter (where a.action = 'click') as clicks,
                                 count(*) filter (where a.action = 'add_to_cart') as carts
                          from search_actions a join _search_period e on e.id = a.event_id join products p on p.id = a.product_id
                          group by p.id, p.title order by clicks desc, p.title limit 20) z),
    'tags', (select jsonb_build_object(
               'learned', coalesce((select sum(jsonb_array_length(l.value)) from product_search_tags t
                                    cross join lateral jsonb_each(t.tags) l
                                    where t.source in ('ai', 'manual') and t.reviewed_at > v_since), 0),
               'needs_review', (select count(*) from product_search_tags where review_status = 'needs_review'))),
    'queue', (select jsonb_object_agg(s, (select count(*) from search_tag_jobs j where j.status = s))
              from unnest(array['pending', 'working', 'done', 'failed', 'cancelled']) s),
    'products', (select jsonb_build_object('live', count(*), 'tagged', count(*) filter (where t.search_text <> ''),
                                           'untagged', count(*) filter (where coalesce(t.search_text, '') = ''))
                 from products p left join product_search_tags t on t.product_id = p.id where p.status = 'live'),
    'sources', (select jsonb_build_object('ai', count(*) filter (where t.source = 'ai'),
                                          'dictionary', count(*) filter (where t.source = 'dictionary'),
                                          'manual', count(*) filter (where t.source = 'manual'))
                from product_search_tags t join products p on p.id = t.product_id and p.status = 'live')));
end $$;

-- Recent searches, newest first, with what came of them. p_query_filter matches the typed or normalized query.
create function public.ops_search_log(p_days int default 7, p_query_filter text default null, p_limit int default 50,
                                      p_offset int default 0) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare v_q text := _search_norm(p_query_filter);
begin
  perform _ops();
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', x.id, 'created_at', x.created_at, 'query', x.query, 'normalized', x.normalized, 'results', x.results,
             'clicks', x.clicks, 'add_to_cart', x.carts, 'latency_ms', x.latency_ms, 'city', x.city,
             'out_of_stock_only', x.out_of_stock_only, 'from_suggestion', x.from_suggestion, 'signed_in', x.signed_in)
           order by x.created_at desc, x.id), '[]')
    from (select e.*, coalesce(_city_of(s), 'Unknown') as city, e.user_id is not null as signed_in,
                 (select count(*) from search_actions a where a.event_id = e.id and a.action = 'click') as clicks,
                 (select count(*) from search_actions a where a.event_id = e.id and a.action = 'add_to_cart') as carts
          from search_events e left join stores s on s.id = e.store_id
          where e.created_at > now() - make_interval(days => least(greatest(coalesce(p_days, 7), 1), 90))
            and (v_q is null or strpos(e.normalized, v_q) > 0)
          order by e.created_at desc, e.id
          limit least(greatest(coalesce(p_limit, 50), 1), 200) offset greatest(coalesce(p_offset, 0), 0)) x);
end $$;

-- What a query finds and why: the groups and words it was expanded to, and for each result which group matched
-- where (title, brand, category, tag with its language, or fuzzy) and through what (query, synonym, dictionary).
-- Not logged.
create function public.ops_search_test(p_store uuid, p_query text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_norm text;
  v_hits jsonb;
  v_cards jsonb;
begin
  perform _ops();
  v_norm := _search_norm(left(p_query, 120));
  select coalesce(jsonb_agg(jsonb_build_object('id', r.product_id, 'matched', r.matched, 'score', r.score, 'reasons', r.reasons)), '[]')
  into v_hits from (select * from _search_ranked(p_store, v_norm) limit 100) r;
  v_cards := _search_cards(array(select (h ->> 'id')::uuid from jsonb_array_elements(v_hits) h), p_store, null, null, 100, 0,
                           null, null, null, null, null, null, null, null);
  return jsonb_build_object(
    'query', p_query, 'normalized', v_norm, 'groups', _search_groups(v_norm),
    'total', jsonb_array_length(v_hits),
    'results', coalesce((select jsonb_agg(e || (h - 'id') order by x.n)
                         from jsonb_array_elements(v_cards) with ordinality x(e, n)
                         join jsonb_array_elements(v_hits) h on h ->> 'id' = e ->> 'id'), '[]'));
end $$;

-- Products with their tags, for Console to read and edit. p_query matches the title, brand or any tag.
create function public.ops_product_tags(p_query text default null, p_limit int default 50, p_offset int default 0) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare v_q text := _search_norm(p_query);
begin
  perform _ops();
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', x.id, 'title', x.title, 'status', x.status, 'brand', x.brand, 'category', x.category, 'image', x.image,
             'tags', coalesce(x.tags, '{}'), 'source', x.source, 'pending_tags', x.pending_tags,
             'review_status', coalesce(x.review_status, 'none'), 'updated_at', x.updated_at, 'job', x.job)
           order by x.title, x.id), '[]')
    from (select p.id, p.title, p.status, b.name as brand, c.name as category, t.tags, t.source, t.updated_at,
                 t.pending_tags, t.review_status,
                 (select i.file_path from product_images i where i.product_id = p.id order by i.sort limit 1) as image,
                 (select jsonb_build_object('status', j.status, 'reason', j.reason, 'attempts', j.attempts,
                                            'last_error', j.last_error, 'updated_at', j.updated_at)
                  from search_tag_jobs j where j.product_id = p.id order by j.created_at desc limit 1) as job
          from products p
          join brands b on b.id = p.brand_id
          join categories c on c.id = p.category_id
          left join product_search_tags t on t.product_id = p.id
          where v_q is null or strpos(lower(p.title), v_q) > 0 or strpos(lower(b.name), v_q) > 0
                or strpos(' ' || t.search_text, ' ' || v_q) > 0
          order by p.title, p.id
          limit least(greatest(coalesce(p_limit, 50), 1), 100) offset greatest(coalesce(p_offset, 0), 0)) x);
end $$;

-- Ops set a product's tags by hand. They stay until ops change them or ask for a retag; any queued job is cancelled.
create function public.ops_set_product_tags(p_product uuid, p_tags jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_tags jsonb;
begin
  perform _ops();
  v_tags := _search_clean_tags(p_tags);
  if not exists (select 1 from products where id = p_product) then
    perform _fail('NOT_FOUND', 'No such product.');
  end if;
  insert into product_search_tags (product_id, tags, source, reviewed_by, reviewed_at)
  values (p_product, v_tags, 'manual', _uid(), now())
  on conflict (product_id) do update set tags = excluded.tags, source = 'manual', pending_tags = null,
    review_status = case when product_search_tags.review_status = 'needs_review' then 'rejected'
                         else product_search_tags.review_status end,
    reviewed_by = excluded.reviewed_by, reviewed_at = now(), updated_at = now();
  update search_tag_jobs set status = 'cancelled', last_error = 'tags set by hand', finished_at = now(), updated_at = now()
  where product_id = p_product and status in ('pending', 'working');
  return jsonb_build_object('product_id', p_product, 'source', 'manual', 'tags', v_tags);
end $$;

-- The nightly batch: queues the whole live catalogue for the AI except hand-tagged products and products whose AI
-- tags were approved and that haven't changed since. Run by cron (migration 135) and by ops_retag with no product.
create function public._search_retag_all() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare v_n int;
begin
  insert into search_tag_jobs (product_id, reason)
  select p.id, 'retag' from products p left join product_search_tags t on t.product_id = p.id
  where p.status = 'live' and t.source is distinct from 'manual'
    and not (t.source = 'ai' and t.review_status = 'approved' and p.updated_at <= t.reviewed_at)
  on conflict (product_id) where status = 'pending' do nothing;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- Queues one product for the AI again (even one tagged by hand), or with no product the nightly batch now.
create function public.ops_retag(p_product uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_n int := 0;
begin
  perform _ops();
  if p_product is not null then
    if not exists (select 1 from products where id = p_product) then
      perform _fail('NOT_FOUND', 'No such product.');
    end if;
    v_n := case when _search_enqueue(p_product, 'retag') then 1 else 0 end;
  else
    v_n := _search_retag_all();
  end if;
  return jsonb_build_object('queued', v_n, 'pending', (select count(*) from search_tag_jobs where status = 'pending'));
end $$;

-- AI tags waiting for a person, oldest first: what search uses now (tags) next to what the AI suggests.
create function public.ops_tag_review_queue(p_limit int default 20, p_offset int default 0) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', p.id, 'title', p.title, 'brand', b.name, 'category', c.name,
             'image', (select i.file_path from product_images i where i.product_id = p.id order by i.sort limit 1),
             'tags', t.tags, 'suggested', t.pending_tags, 'source', t.source, 'updated_at', t.updated_at)
           order by t.updated_at, p.id), '[]')
    from (select * from product_search_tags where review_status = 'needs_review' order by updated_at, product_id
          limit least(greatest(coalesce(p_limit, 20), 1), 100) offset greatest(coalesce(p_offset, 0), 0)) t
    join products p on p.id = t.product_id
    join brands b on b.id = p.brand_id
    join categories c on c.id = p.category_id);
end $$;

-- Approves a product's AI tags as they are (p_tags null: source 'ai') or as ops edited them (source 'manual'). Search
-- uses them from now on, with the dictionary's tags alongside. On a hand-tagged product the hand tags stay too
-- (source stays 'manual').
create function public.ops_approve_tags(p_product uuid, p_tags jsonb default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_uid uuid := _ops();
  v_row product_search_tags;
  v_tags jsonb;
  v_source text;
begin
  select * into v_row from product_search_tags where product_id = p_product for update;
  if p_tags is null and (v_row.product_id is null or v_row.review_status <> 'needs_review') then
    perform _fail('NOTHING_TO_REVIEW', 'This product has no AI tags waiting.');
  end if;
  if p_tags is not null and not exists (select 1 from products where id = p_product) then
    perform _fail('NOT_FOUND', 'No such product.');
  end if;
  v_tags := _search_merge_tags(case when p_tags is null then v_row.pending_tags else _search_clean_tags(p_tags) end,
                               case when v_row.source = 'manual' then v_row.tags else '{}' end);
  v_tags := _search_merge_tags(v_tags, _search_dict_tags(p_product));
  v_source := case when p_tags is null and v_row.source is distinct from 'manual' then 'ai' else 'manual' end;
  insert into product_search_tags (product_id, tags, source, pending_tags, review_status, reviewed_by, reviewed_at)
  values (p_product, v_tags, v_source, null, 'approved', v_uid, now())
  on conflict (product_id) do update set tags = excluded.tags, source = excluded.source, pending_tags = null,
    review_status = 'approved', reviewed_by = v_uid, reviewed_at = now(), updated_at = now();
  return jsonb_build_object('product_id', p_product, 'source', v_source, 'review_status', 'approved', 'tags', v_tags);
end $$;

-- Throws a product's waiting AI tags away; search keeps using what it had.
create function public.ops_reject_tags(p_product uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid := _ops();
begin
  update product_search_tags set pending_tags = null, review_status = 'rejected', reviewed_by = v_uid,
                                 reviewed_at = now(), updated_at = now()
  where product_id = p_product and review_status = 'needs_review';
  if not found then
    perform _fail('NOTHING_TO_REVIEW', 'This product has no AI tags waiting.');
  end if;
  return jsonb_build_object('product_id', p_product, 'review_status', 'rejected');
end $$;

-- Console's add-product form, while ops type the name: the brand it probably is and the dictionary's tags ("Quick
-- tags"). Nothing is saved.
create function public.ops_quick_tags(p_title text, p_category_slug text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_title text := left(coalesce(p_title, ''), 200);
  v_cat text;
  v_brand jsonb;
begin
  perform _ops();
  select concat_ws(' ', c.name, pc.name, array_to_string(c.keywords, ' ')) into v_cat
  from categories c left join categories pc on pc.id = c.parent_id where c.slug = p_category_slug;
  select jsonb_build_object('id', b.id, 'name', b.name) into v_brand
  from brands b
  where b.status = 'approved' and _search_norm(v_title) is not null
    and (strpos(' ' || _search_norm(v_title) || ' ', ' ' || _search_norm(b.name) || ' ') > 0
         or word_similarity(lower(b.name), lower(v_title)) >= 0.6)
  order by strpos(' ' || _search_norm(v_title) || ' ', ' ' || _search_norm(b.name) || ' ') > 0 desc,
           word_similarity(lower(b.name), lower(v_title)) desc, b.name
  limit 1;
  return jsonb_build_object('brand_guess', v_brand,
    'tags', _search_concept_tags(_search_text_concepts(concat_ws(' ', v_title, v_cat), v_title, v_title)));
end $$;

-- "Generate with AI" in Console: the product jumps the worker's queue. Its tags land in the review queue; Console
-- watches ops_product_tags (job, review_status) for them.
create function public.ops_request_ai_tags(p_product uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if not exists (select 1 from products where id = p_product) then
    perform _fail('NOT_FOUND', 'No such product.');
  end if;
  perform _search_enqueue(p_product, 'retag', 1);
  return (select jsonb_build_object('product_id', p_product, 'job_id', j.id, 'status', j.status, 'priority', j.priority)
          from search_tag_jobs j where j.product_id = p_product and j.status in ('pending', 'working')
          order by j.status = 'pending' desc limit 1);
end $$;

create function public.ops_synonyms() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object('term', term, 'expands_to', expands_to, 'intent_label', intent_label,
                                                       'sort', sort, 'updated_at', updated_at)
                                    order by intent_label is null, sort, term), '[]') from search_synonyms);
end $$;

-- Adds or replaces a synonym: one word or phrase (up to 60 letters) for 1 to 20 others. With an intent label (up to
-- 30 letters) it is also a chip under the app's search box, in sort order. Returns the whole list.
create function public.ops_save_synonym(p_term text, p_expands_to text[], p_intent_label text default null,
                                        p_sort int default 0) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_uid uuid := _ops();
  v_term text := _search_norm(p_term);
  v_to text[];
begin
  v_to := array(select distinct _search_norm(x) from unnest(coalesce(p_expands_to, '{}')) x
                where _search_norm(x) is not null and _search_norm(x) is distinct from v_term);
  if v_term is null or char_length(v_term) > 60 or cardinality(v_to) not between 1 and 20
     or exists (select 1 from unnest(v_to) x where char_length(x) > 60)
     or char_length(trim(p_intent_label)) not between 1 and 30 then
    perform _fail('BAD_SYNONYM', 'A synonym is a word of up to 60 letters for 1 to 20 others.');
  end if;
  insert into search_synonyms (term, expands_to, intent_label, sort, updated_by)
  values (v_term, v_to, nullif(trim(p_intent_label), ''), coalesce(p_sort, 0), v_uid)
  on conflict (term) do update set expands_to = excluded.expands_to, intent_label = excluded.intent_label,
    sort = excluded.sort, updated_by = excluded.updated_by, updated_at = now();
  return ops_synonyms();
end $$;

create function public.ops_delete_synonym(p_term text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  delete from search_synonyms where term = _search_norm(p_term);
  return ops_synonyms();
end $$;

-- 20261029000109_security_baseline.sql, plus the search worker's functions as service-only.
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit', 'picker_check',
                               'refund_not_sent', 'register_gift_card_payment',
                               'tryon_claim', 'tryon_finish', 'tryon_expired', 'tryon_purge',
                               'release_scheduled_orders',
                               'search_claim_tag_jobs', 'search_save_tags', 'search_fail_tag_job', 'search_purge'];
  triggers text[] := array['set_updated_at', 'audit_row', 'handle_new_user'];
begin
  -- Future migrations must opt in to exposing routines; CREATE FUNCTION otherwise grants PUBLIC execute.
  execute 'alter default privileges revoke execute on functions from public, anon, authenticated';
  execute 'alter default privileges in schema public revoke execute on functions from public, anon, authenticated';
  execute 'revoke execute on all functions in schema public from public, anon, authenticated';
  for f in select p.oid::regprocedure as sig, p.proname, p.prosecdef
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f'
             and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass
                             and d.objid = p.oid and d.deptype = 'e') loop
    if f.prosecdef then
      -- pg_temp must be explicit and last: otherwise temporary relations are searched first.
      execute format('alter function %s set search_path = pg_catalog, public, extensions, pg_temp', f.sig);
    end if;
    execute format('grant execute on function %s to service_role', f.sig);
    if left(f.proname, 1) <> '_' and not (f.proname = any (service_only)) and not (f.proname = any (triggers)) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

select public._apply_grants();
