-- The store's look. A public setting the customer app reads: 'diwali' for the festival look, 'default' for the everyday
-- one. Ops change it in Console > Settings, so a festival can start or end without an app update.

insert into app_config (key, value, is_public) values ('store_theme', '"diwali"', true) on conflict (key) do nothing;

select public._apply_grants();
