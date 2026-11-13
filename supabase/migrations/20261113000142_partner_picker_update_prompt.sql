-- "Update available" popup for the Partner (rider) and Picker apps, as migration 140 did for the shopping app. Each
-- Android app is its own APK, so each has its own newest build number and download link in Console > Settings.
--   partner_latest_build / picker_latest_build: the newest build number (the pubspec +N). 0 = no popup.
--   partner_update_url / picker_update_url: where Update goes (https only). Empty = no popup.

insert into app_config (key, value, is_public) values
  ('partner_latest_build', '0', true),
  ('partner_update_url', '""', true),
  ('picker_latest_build', '0', true),
  ('picker_update_url', '""', true)
on conflict (key) do nothing;

select public._apply_grants();
