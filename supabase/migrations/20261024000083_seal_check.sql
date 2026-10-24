-- Vestra Picker: check a scanned seal against the truck before letting it in, so the picker sees green or red at
-- once and "Let the truck in" only lights up for the right seal. Answers only "matches" or not: the seal number
-- itself is never sent to the phone, so it can't be read off a screen.

create function public.picker_check_seal(p_shipment uuid, p_seal text) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sh inbound_shipments;
begin
  select * into sh from inbound_shipments where id = p_shipment and store_id = my_store_id();
  if sh.id is null or sh.status <> 'notified' then
    perform _fail('SHIPMENT_NOT_FOUND', 'This truck isn''t waiting at your store.');
  end if;
  return sh.seal_barcode is null or upper(btrim(coalesce(p_seal, ''))) = upper(btrim(sh.seal_barcode));
end $$;

select public._apply_grants();
