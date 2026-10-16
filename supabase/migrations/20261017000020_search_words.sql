-- Search words in the customer app, editable in Console → Settings: the example words the search box cycles
-- through, and the "Popular in Pune" chips on the search screen. Public, so they reach the app in me().settings.

insert into app_config (key, value, is_public) values
  ('search_hints', '["kurta", "candle", "kajal", "linen shirt", "lip tint", "cushion"]', true),
  ('popular_searches', '["kurta", "party top", "linen", "lip tint", "sunscreen", "candle", "cushion", "kajal", "shirt"]', true)
on conflict (key) do nothing;

-- As before, plus: a word list must be 1–20 words or short phrases, so a typo in Console can't break the search box.
create or replace function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if p_key = 'staff_invites' then
    perform _fail('NOT_ALLOWED', 'Use Users & roles to invite staff.');
  end if;
  if p_key in ('search_hints', 'popular_searches') and not (
       jsonb_typeof(p_value) = 'array'
       and jsonb_array_length(p_value) between 1 and 20
       and not exists (select 1 from jsonb_array_elements(p_value) w
                       where jsonb_typeof(w) <> 'string' or length(btrim(w #>> '{}')) not between 1 and 30)) then
    perform _fail('BAD_WORDS', 'Use 1 to 20 words or short phrases, each up to 30 letters.');
  end if;
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

select public._apply_grants();
