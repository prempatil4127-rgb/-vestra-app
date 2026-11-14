# Vestra

Fashion, beauty and home decor from dark stores in Pune, delivered in 10–15 minutes by rider or drone, with try-at-the-door.

One repository, three apps, one backend:

| Folder | What it is | Runs on |
|---|---|---|
| `apps/customer` | Vestra, the shopping app | Android, iOS, web |
| `apps/partner` | Vestra Partner: rider mode and store mode (picked by the account's role) | Android, web |
| `apps/console` | Vestra Console: ops & admin pages, and the brand portal | Web |
| `apps/store` | Vestra Store Console: one dark store's work for its pickers, assistant managers, store manager and fleet coordinators (see `docs/store-console-plan.pdf`) | Web, Android |
| `apps/picker` | Vestra Picker: the shop-floor app for pickers and store managers: shifts, attendance, orders and store tasks (see `docs/picker-app-plan.pdf`) | Android, web |
| `packages/vestra_core` | Shared theme, fonts, login screen, backend calls, widgets | — |
| `supabase/migrations` | The database: 35 tables, access rules, and every business rule as SQL functions | Supabase |
| `supabase/functions` | Edge Functions that hold secret keys (Razorpay) | Supabase |
| `supabase/tests` | Backend tests (run against the real migrations) | Node |
| `supabase/local` | A local stand-in for Supabase, so everything runs without an account or Docker | Node |

## Run it on your computer

You need Node 20+ and Flutter 3.47+.

```bash
npm install
npm run dev:api
```

That starts the backend on http://localhost:54321 and serves the built apps:

| App | Address |
|---|---|
| Customer | http://localhost:3001 |
| Partner (rider / store) | http://localhost:3002 |
| Console | http://localhost:3003 |
| Store Console | http://localhost:3004 |
| Picker | http://localhost:3005 |

Build an app after changing it (once per app): `cd apps/customer && flutter build web`.
Start over with fresh sample data: `node supabase/local/server.mjs --reset`.

**Test logins.** Any 10-digit mobile number works; the code is always `123456`. These numbers get staff roles:

| Number | Role |
|---|---|
| 9000000001 | Admin (console) |
| 9000000002 | Store manager, Baner |
| 9000000003 | Store staff, Baner |
| 9000000004 | Rider, Baner |
| 9000000005 | Rider, Hinjewadi |
| 9000000006 | Brand: Kesari Studio (console) |
| 9000000007 | Store manager, Hinjewadi |
| 9000000008 | New rider, Baner: documents not uploaded yet (try the KYC flow) |

The sample data has two stores (Baner, Hinjewadi), a drone pad at Megapolis Hinjewadi, eight sample brands (one waiting for approval), 31 products with placeholder photos from Unsplash, six home banners and two coupons. The customer app's address screen has test spots for Baner, Megapolis (drone) and Koregaon Park (not served). On the test backend, payments and drone flights are simulated with buttons marked "test".

## Tests

```bash
npm run test:db            # 99 backend checks: orders, stock, payments, refunds, returns, complaints, offers, rider KYC, skips, cash, brand sign-up and team, payouts, push, calls, access rules, setup
cd apps/customer && flutter analyze   # same for apps/partner, apps/console and apps/store
```

## How it fits together

- **All business rules live in the database** (`supabase/migrations/…03` to `…08`). The apps only call functions like `place_order`, `store_mark_packed` or `rider_complete`; each function checks who is calling. Prices, stock and statuses are never trusted from a phone.
- **Access rules**: every table has Row Level Security. Riders never see the delivery code, brands never see customers, customers only see their own orders.
- **Money** is stored in paise (₹1,299 = `129900`), so totals never have rounding errors.
- **Stock can't be oversold**: reservations happen inside the order's database transaction, and a check constraint refuses any reservation above what's on the shelf.
- **Payments** are confirmed only by Razorpay's signed webhook, never by the app. The webhook is safe to receive twice.
- **Settings** (fees, rider pay, return window, refund approval limit, tax rates) live in `app_config` and are editable in Console → Settings without an app release.
- **Surge**: when a store's free riders can't cover the orders already waiting for one, rider deliveries from it pay a high demand fee on top of delivery (`surge_fee`, ₹15 by default; switch off with `surge_enabled`). The customer app shows an "on high demand" banner, and the console dashboard shows which stores are surging. Drone orders never surge. Checkout refuses a total that changed since the customer saw it.
- **Rider cash**: customers can pay the rider cash at the door. A rider may hold up to ₹500 in their first 50 deliveries and ₹1000 after (`cash_limit_new`, `cash_limit`, `cash_new_rider_deliveries`). Over the limit they finish the order in hand but get no new offers until they deposit at their store counter (store app → Cash) or by UPI from the rider app's Cash screen. Console → Riders → Cash shows who holds what. If a customer pays cash and then the UPI QR too, the UPI payment is refunded automatically.
- **Rider skips**: tapping Skip on an offer counts (offers left to time out don't). Riders get 3 free skips a day (`rejection_limit`); past that they lose bonuses for the rest of the day (and any target bonus whose window includes that day) and pay ₹10 per extra skip (`rejection_fee`, 0 turns it off). Counts reset at midnight. Console → Riders → Skips sets both and can waive a rider's day. While the rider app can't reach Vestra (or answers take over 8 seconds) it hides offers and shows an animated "No internet" logo.
- **Store Console access**: Console → Stores → Store access sets, per store code, how many pickers, assistant managers, store managers and fleet coordinators a store can have (seats; defaults 25 / 2 / 1 / 2) and who they are. A person not signed up yet is invited and gets access on first sign-in; an invite takes a seat. Adding past the seats is refused, moving someone ends their access at the old store, and every change is logged. Only these people can open Store Console, which shows their own store and the pages their role allows.
- **Store Console picking**: pickers clock in (and take breaks) in Store Console. Each confirmed order goes to the online picker with the fewest open orders, up to 2 at a time (`picker_max_orders`); "online" means clocked in, not on a break, and the app open in the last 3 minutes, otherwise their unstarted orders go to someone else. Pickers pick from a list in shelf order, scan every piece, pack and get the bag label. Assistant managers and managers see a live board (orders by stage, pickers, riders, alerts), move orders between pickers and clock out a picker who forgot. Every assignment shows in the order timeline. The partner app's store mode still works alongside while stores switch over.
- **Store Console shelves**: every piece of stock is somewhere: on a shelf (codes like A-03-2, with QR labels), in RECEIVING (received or returned, not put away yet) or in PACKED (bagged for a rider). These always add up to the store's stock: received and returned pieces land in RECEIVING, packing moves an order's pieces from its shelves to PACKED, the rider pickup takes them from PACKED, and a cancelled packed order goes back to RECEIVING. Pickers put stock away and move it between shelves; the manager adds and retires shelves and sets each item's pick face (the shelf picked from first). A picker who can't find an item taps "Not on this shelf": the shelf is flagged and skipped, and the pick list sends them to the next shelf with it. Existing bin codes became shelves.
- **Store Console cycle counts**: each day's count list holds shelves where a picker couldn't find an item (the same day), then shelves due a count: weekly if they hold something that sold in the last week, monthly otherwise, up to `count_daily_shelves` (10) a day. Counts are blind: the counter scans what's on the shelf and never sees the expected numbers. A count that doesn't match goes to a recount by someone else; if that differs too, the difference waits for approval: an assistant manager can approve up to `count_small_pieces` (5) pieces and `count_small_paise` (Rs 2,000), the store manager any, or either sends it back to be counted again. Stock changes only on approval and is logged. The page shows what share of counts matched over 30 days and the shelves that miss most.
- **Store Console riders**: the page is titled with the store's name, opens with today's numbers (riders, online, delivered, not delivered yet, running late, cancelled by customers) and a banner for late or over-SLA orders, then shows riders in columns: needs help, active at the store, ongoing deliveries, coming to the store, offline (tap a column or its chip to see every rider in it). Orders going by rider list their distance from the store, when they're due, and a button to track their rider. Every number opens its list (riders, online riders, delivered today, not delivered yet, running late, cancelled by customers), the late banner opens the orders over their SLA step by step, and every order number opens the order: distance, the customer's name, mobile and address, the rider's name and mobile, each item, and the bill with every charge. The customer's delivery code is never shown to the store. Each rider can be tracked live on a map (position every few seconds, drop points of their live orders, the route of the current delivery) until they go offline, when the map keeps their last position. The fleet coordinator runs the store's riders: who is free, offered, delivering, returning, at the cash limit or in SOS; giving a rider to an order, moving it or taking the rider off (with a reason, in the order timeline); marking a returning rider back at the store; clearing a rider's skips for the day; answering an SOS first ("I'm on it", while Vestra's SOS desk closes it); and taking rider cash at the counter. These are the console's own rider functions, which give a store person only riders whose home store is theirs. The store manager can also give and move riders; assistant managers and managers can see the riders page and take cash.
- **Store Console settings, team and reports**: Vestra's central team runs each store's opening hours, pauses and reopens it by hand with a reason (a manual pause stays until central reopens it; the rider-load auto-pause leaves it alone, and the store's leads are notified), and turns auto-pause on or off, all from Console → Stores → Store access, where a dropdown picks the store. Store Console shows these settings to the store's managers read-only. The store manager adds and removes pickers, assistant managers and fleet coordinators within the seats Vestra sets, and sees when each person was last active; only Vestra changes the store manager or the seats. Reports cover any range up to three months: orders, sales, on-time share and late orders, orders by day, time per step against the SLA, picker speed, stock accuracy, and rider times, skips and cash, exported as one CSV file (copied for pasting on Android). Fleet coordinators get the riders part.
- **Inventory & performance**: Console → Stores → Inventory & performance shows, for all of India, a city, a cluster or one store, over 7, 30 or 90 days: stock (pieces, value at selling price, cost owed to brands), sales, contribution (commission on goods kept plus delivery fees, minus discounts, rider pay, stock found missing in counts and written-off returns, so not profit: rent, staff and packaging aren't in the system), losses, returns waiting, unsellable stock (off-sale, damaged on arrival, written off), what customers are asking for against what's left, a map of the stores, and a list of what needs doing at each store. Stores have a city (from their code until central sets one) and a cluster central sets on that page.
- **Planogram**: Console → Stores → Planogram sets up each store's racks and decides where every category goes. A rack is a series letter and number (VS-A1); its bins run VS-A1-01-1A, 1B, 1C, 1D, then VS-A1-02-1A … (7 columns of 4 by default, with levels and pieces per bin set per rack). Each catalog has a series (clothing A, beauty B, footwear S, jewellery J, home decor H, accessories C; changeable per store), and a rack only takes its own series. Central places categories on column ranges; a category without a place uses its series' free columns automatically, and auto-plan shares each series' columns by sales and stock, fast sellers in front. Store Console puts stock away only into the bin the planogram picks (a bin already holding the same item with room, else the first empty bin of its category): one item per bin, never over capacity, and the bin becomes the item's pick face. Stores without racks put away freely as before. Move shelf (Shelves & stock, or Move stock on a shelf's label) moves everything on a shelf, or just the items and number of pieces you choose,, onto another shelf or each item into its planogram bins (using more bins when one fills up), after showing what will move and what stays and why. Export Excel downloads the store's planogram as a workbook (How to use, Racks, Series, Placements, plus Bins and Categories to look things up); edit Racks, Series and Placements and Upload Excel shows what will change, or each problem with its sheet and row, before saving everything at once. Racks can be added from the sheet but not reshaped or removed there.
- **Console drill-down**: every dashboard number opens what's behind it. Orders, Sales, Delivered and Cancelled open today's matching orders; Avg delivery opens delivery times by rider (order to door, ride, pickup, late, skips); the Needs action chips open their pages; a store row opens that store's day (orders, sales, late, waiting for a rider, live orders with promised times, its riders), whose numbers open the orders too.
- **Emergency order controls**: Console → Orders → an order → Emergency controls lets ops (not store teams) move a stuck order on: start picking, mark packed, assign / change / take off the rider (even mid-route), mark dispatched, arrived, settle a try-on (which pieces came back), mark delivered (saying whether the customer paid the rider cash or by UPI), or cancel (after dispatch the store gets the bag back through Returns). Each button runs the real store or rider step, skipping only the scans, GPS check and delivery code, and asks for a reason that shows in the order timeline.
- **Rider profile**: riders upload a profile photo, Aadhaar, PAN, driving licence, vehicle RC, a vehicle photo and bank proof, and fill in their bio data (date of birth, address, emergency contact, blood group). Console → Riders shows it all for approve or send back; a rider is approved only once every document and the bio data are in. Approved riders see it all under Profile.
- Adding a database function: end the migration with `select public._apply_grants();`. Names starting with `_` are internal and can't be called by apps.

## Going live

Do these in order. Steps 1–6 take about an hour once your Razorpay account is active.

1. **Create a Supabase project** in the **Mumbai** region (data stays in India). In *Database → Extensions*, enable `pg_cron` and `pg_net`.
2. **Push the database** (migrations only; the sample data is never sent):
   ```bash
   npx supabase login
   npx supabase link --project-ref <your-project-ref>
   npx supabase db push
   ```
3. **Phone login**: *Authentication → Providers → Phone*. Pick an SMS provider (Textlocal, Twilio, or MSG91 through the *Send SMS* hook). Register the message on the DLT portal with exactly this text: `{{ .Code }} is your Vestra login code. Don't share it with anyone.`
4. **Make yourself admin** before your first sign-in (SQL editor, use your number with 91 in front):
   ```sql
   update app_config set value = value || '{"91XXXXXXXXXX": {"role": "admin", "name": "Your name"}}'
   where key = 'staff_invites';
   ```
   Then add stores, delivery zones and drone pads in Console → Stores and Zones, and invite your team in Console → Team.
5. **Razorpay**: create API keys and a webhook secret, then:
   ```bash
   npx supabase secrets set RAZORPAY_KEY_ID=... RAZORPAY_KEY_SECRET=... RAZORPAY_WEBHOOK_SECRET=...
   npx supabase functions deploy razorpay-order razorpay-qr rider-deposit-qr razorpay-webhook process-refunds
   ```
   In the Razorpay dashboard add the webhook `https://<ref>.supabase.co/functions/v1/razorpay-webhook` with events `payment.captured`, `qr_code.credited`, `refund.processed`, `refund.failed`. Ask Razorpay to enable **QR Codes** (used for pay-at-door).
6. **Send refunds every minute** (SQL editor):
   ```sql
   select vault.create_secret('https://<ref>.supabase.co', 'project_url');
   select vault.create_secret('<service role key>', 'service_role_key');
   select cron.schedule('vestra-refunds', '* * * * *', $$
     select net.http_post(
       url := (select decrypted_secret from vault.decrypted_secrets where name = 'project_url') || '/functions/v1/process-refunds',
       headers := jsonb_build_object('Authorization', 'Bearer ' ||
                  (select decrypted_secret from vault.decrypted_secrets where name = 'service_role_key')))
   $$);
   ```
7. **Push notifications** (Firebase, free):
   - Create a Firebase project and add four Android apps: `in.vestra.vestra_customer`, `in.vestra.vestra_partner`, `in.vestra.vestra_picker` (new-order offers ring pickers through it) and `in.vestra.vestra_store` (manager alerts such as rider cash short); plus the iOS customer app, with an APNs key uploaded under *Cloud Messaging*. Note each app's *App ID*, and the project's *Web API key*, *Sender ID* and *Project ID*.
   - *Project settings → Service accounts → Generate new private key*, then: `npx supabase secrets set FIREBASE_SERVICE_ACCOUNT="$(cat key.json)"` and `npx supabase functions deploy send-push`.
   - Every new notification (new order offer, rider on the way, refund sent…) is now pushed to that person's phones. Step 6's Vault secrets are reused. Rider and picker offers are sent as urgent and expire after 30 seconds.
8. **Masked calls** (Exotel): get an ExoPhone (your virtual Vestra number) and API credentials from the Exotel dashboard, then:
   ```bash
   npx supabase secrets set EXOTEL_SID=... EXOTEL_API_KEY=... EXOTEL_API_TOKEN=... EXOTEL_CALLER_ID=<ExoPhone>
   npx supabase functions deploy connect-call
   ```
   "Call" in either app makes Exotel ring the caller from the ExoPhone and connect them to the other side. It works only between an order's customer and its assigned rider while the delivery is under way; calls are capped at 10 minutes and not recorded. Accounts outside Exotel's Mumbai cluster also set `EXOTEL_SUBDOMAIN=api.exotel.com`.
9. **Build the apps** against your project (the publishable key is in *Project Settings → API Keys*):
   ```bash
   flutter build appbundle --dart-define-from-file=../../dart_defines.json \
     --dart-define=SUPABASE_URL=https://<ref>.supabase.co --dart-define=SUPABASE_KEY=<publishable key> \
     --dart-define=FIREBASE_APP_ID=<this app's App ID> \
     --dart-define=FIREBASE_API_KEY=... --dart-define=FIREBASE_SENDER_ID=... --dart-define=FIREBASE_PROJECT_ID=...
   flutter build web --dart-define-from-file=../../dart_defines.json --dart-define=SUPABASE_URL=... --dart-define=SUPABASE_KEY=...
   ```
   Maps use Vestra's Mapbox styles. The Mapbox token is not in the code: copy `dart_defines.example.json` to
   `dart_defines.json` at the repo root (git ignores it), put the public `pk.` token in it, and pass it as above. Without
   it the maps fall back to OpenStreetMap's free tiles, which are for development only. In Mapbox, give that token only
   the public scopes, and use a separate URL-restricted token for websites (URL restrictions don't apply to phone apps).
   `--dart-define=MAP_TILES=<tile url>` still overrides every map. Leave out the `FIREBASE_*` values and the app simply runs without push. Android releases need a signing key (see Flutter's *Build and release an Android app* guide). The iOS app needs a Mac with Xcode to build.

Before launch: have a security firm test the apps (VAPT), and have a CA confirm the TCS and TDS rates in Settings.

## Not built yet

These have their data model or settings in place but no finished screens or integrations:

- **Push extras**: tapping a push opens the app but not the specific order, and the web apps get no pushes (only the phone apps do).
- **Drone partner API**: flights are simulated on the test backend. The webhook entry point (`drone_event`) is ready for the partner's API.
- **Hindi and Marathi app text**: the language choice is saved and the fonts are bundled; the translations aren't written.
- **AI features** (size advice, demand forecasting, visual search, support chat) are Phase 2.
- **Custom zone shapes**: zones are circles around a store for now.
- **The bag** isn't saved if the customer closes the app.
