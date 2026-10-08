-- Who can see what. Row Level Security on every table; the apps read through these rules
-- and change money, stock and status only through the functions in later migrations.

create function public.my_role() returns public.user_role
language sql stable security definer set search_path = public, extensions as $$
  select role from profiles where id = auth.uid()
$$;

create function public.is_ops() returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select coalesce((select role in ('ops', 'admin') from profiles where id = auth.uid()), false)
$$;

create function public.my_store_id() returns uuid
language sql stable security definer set search_path = public, extensions as $$
  select store_id from profiles where id = auth.uid() and role in ('store_staff', 'store_manager')
$$;

create function public.my_brand_ids() returns setof uuid
language sql stable security definer set search_path = public, extensions as $$
  select brand_id from brand_users where user_id = auth.uid()
$$;

-- Nobody gets table access by default; grant only what the policies below allow.
revoke all on all tables in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
grant usage on schema public to anon, authenticated, service_role;
grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;
grant select on all tables in schema public to authenticated;

grant insert, update, delete on public.products, public.product_images, public.skus to authenticated;
grant insert, update on public.stores, public.zones, public.drone_pads, public.categories, public.coupons,
                        public.app_config, public.brands to authenticated;
grant insert on public.kyc_documents, public.support_tickets to authenticated;
grant delete on public.addresses to authenticated;
grant update (read_at) on public.notifications to authenticated;

do $$
declare t text;
begin
  for t in select tablename from pg_tables where schemaname = 'public' loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
end $$;

-- People & places
create policy profiles_read on public.profiles for select using (id = auth.uid() or is_ops());
create policy stores_read on public.stores for select using (true);
create policy stores_ops on public.stores for all using (is_ops()) with check (is_ops());
create policy zones_read on public.zones for select using (true);
create policy zones_ops on public.zones for all using (is_ops()) with check (is_ops());
create policy pads_read on public.drone_pads for select using (true);
create policy pads_ops on public.drone_pads for all using (is_ops()) with check (is_ops());
create policy addresses_own on public.addresses for select using (user_id = auth.uid() or is_ops());
create policy addresses_delete on public.addresses for delete using (user_id = auth.uid());
create policy riders_read on public.rider_profiles for select using (user_id = auth.uid() or is_ops());
create policy kyc_read on public.kyc_documents for select using (user_id = auth.uid() or is_ops());
create policy kyc_upload on public.kyc_documents for insert
  with check (user_id = auth.uid() and status = 'pending' and reviewed_by is null);

-- Catalog
create policy brands_read on public.brands for select using (id in (select my_brand_ids()) or is_ops());
create policy brands_ops on public.brands for all using (is_ops()) with check (is_ops());
create policy brand_users_read on public.brand_users for select using (user_id = auth.uid() or is_ops());
create policy categories_read on public.categories for select using (true);
create policy categories_ops on public.categories for all using (is_ops()) with check (is_ops());

create policy products_read on public.products for select
  using (status = 'live' or brand_id in (select my_brand_ids()) or is_ops());
create policy products_brand_insert on public.products for insert
  with check (brand_id in (select my_brand_ids()) and status = 'draft');
create policy products_brand_update on public.products for update
  using (brand_id in (select my_brand_ids()) and status in ('draft', 'rejected', 'in_review'))
  with check (brand_id in (select my_brand_ids()) and status in ('draft', 'in_review'));
create policy products_brand_delete on public.products for delete
  using (brand_id in (select my_brand_ids()) and status = 'draft');
create policy products_ops on public.products for all using (is_ops()) with check (is_ops());

create policy images_read on public.product_images for select
  using (exists (select 1 from products p where p.id = product_id));
create policy images_brand on public.product_images for all
  using (exists (select 1 from products p where p.id = product_id and p.brand_id in (select my_brand_ids())))
  with check (exists (select 1 from products p where p.id = product_id and p.brand_id in (select my_brand_ids())));
create policy images_ops on public.product_images for all using (is_ops()) with check (is_ops());

create policy skus_read on public.skus for select
  using (exists (select 1 from products p where p.id = product_id));
create policy skus_brand on public.skus for all
  using (exists (select 1 from products p where p.id = product_id and p.brand_id in (select my_brand_ids())))
  with check (exists (select 1 from products p where p.id = product_id and p.brand_id in (select my_brand_ids())));
create policy skus_ops on public.skus for all using (is_ops()) with check (is_ops());

-- Stock (customers see stock only as "in stock" through browse functions)
create policy inventory_read on public.inventory for select
  using (store_id = my_store_id() or is_ops()
         or exists (select 1 from skus s join products p on p.id = s.product_id
                    where s.id = sku_id and p.brand_id in (select my_brand_ids())));
create policy movements_read on public.inventory_movements for select
  using (store_id = my_store_id() or is_ops());
create policy shipments_read on public.inbound_shipments for select
  using (store_id = my_store_id() or brand_id in (select my_brand_ids()) or is_ops());
create policy shipment_items_read on public.inbound_items for select
  using (exists (select 1 from inbound_shipments s where s.id = shipment_id));

-- Orders & money
create policy coupons_read on public.coupons for select
  using ((is_active and now() between valid_from and valid_to) or is_ops());
create policy coupons_ops on public.coupons for all using (is_ops()) with check (is_ops());
create policy orders_read on public.orders for select
  using (customer_id = auth.uid() or store_id = my_store_id() or is_ops());
create policy order_items_read on public.order_items for select
  using (exists (select 1 from orders o where o.id = order_id));
create policy payments_read on public.payments for select
  using (exists (select 1 from orders o where o.id = order_id and (o.customer_id = auth.uid() or is_ops())));
create policy refunds_read on public.refunds for select
  using (exists (select 1 from orders o where o.id = order_id and (o.customer_id = auth.uid() or is_ops())));
create policy payouts_read on public.payouts for select using (brand_id in (select my_brand_ids()) or is_ops());
create policy earnings_read on public.rider_earnings for select using (rider_id = auth.uid() or is_ops());

-- Delivery & returns (riders and stores read through rider_jobs() / store_queue(), which hide the OTP)
create policy deliveries_read on public.deliveries for select
  using (exists (select 1 from orders o where o.id = order_id and (o.customer_id = auth.uid() or is_ops())));
create policy rider_locations_read on public.rider_locations for select
  using (rider_id = auth.uid() or is_ops()
         or exists (select 1 from orders o where o.id = order_id and o.customer_id = auth.uid()));
create policy drone_jobs_read on public.drone_jobs for select
  using (exists (select 1 from orders o where o.id = order_id and (o.customer_id = auth.uid() or is_ops())));
create policy returns_read on public.returns for select
  using (exists (select 1 from orders o where o.id = order_id));
create policy return_items_read on public.return_items for select
  using (exists (select 1 from returns r where r.id = return_id));

-- System
create policy notifications_own on public.notifications for select using (user_id = auth.uid());
create policy notifications_mark_read on public.notifications for update
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy tickets_read on public.support_tickets for select using (user_id = auth.uid() or is_ops());
create policy tickets_create on public.support_tickets for insert
  with check (user_id = auth.uid() and status = 'open' and assigned_to is null);
create policy audit_admin on public.audit_logs for select using (my_role() = 'admin');
create policy config_read on public.app_config for select using (is_public or is_ops());
create policy config_ops on public.app_config for all using (is_ops()) with check (is_ops());
