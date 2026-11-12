-- "Update available" popup in the customer app. Ops set the newest build number and where to get it in Console >
-- Settings; a shopper on an older build sees the popup on opening the app, with an Update button that opens the link
-- (the APK download while the app is outside the Play Store). min_app_build (migration 097) still blocks builds that
-- must not be used any more; its screen now offers the same link.
--   latest_app_build: the newest customer app build number (the +N in pubspec, e.g. 3). 0 = no popup.
--   app_update_url: where the Update button goes. Empty = the popup and the block screen show no button.

insert into app_config (key, value, is_public) values
  ('latest_app_build', '0', true),
  ('app_update_url', '""', true)
on conflict (key) do nothing;

select public._apply_grants();
