-- Store Console roles. On their own because Postgres can't use a new enum value in the transaction that adds it.
-- store_staff is the picker role; store_manager stays as it is.
alter type public.user_role add value if not exists 'assistant_store_manager';
alter type public.user_role add value if not exists 'fleet_coordinator';
