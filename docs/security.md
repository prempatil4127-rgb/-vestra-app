# Security baseline review — 29 October 2026

Branch: `codex/security-baseline`, based on main `d539b3e`. This is a local code review and hardening pass,
not a production penetration test. Claude's checkout and the running demo were not changed.

## Implemented

- Migration 109 removes direct customer INSERT grants on KYC documents and support tickets. Those writes now
  require the existing RPCs, which validate document paths, order ownership, and message fields.
- Privileged application SQL functions explicitly search `pg_catalog, public, extensions, pg_temp`.
  This prevents temporary relations from impersonating application tables. Extension-owned functions are excluded.
- API roles cannot create objects in `public`. New functions default to private for the migration owner;
  `_apply_grants()` reapplies the existing customer/service split and safe privileged search paths.
- Every Edge Function requires POST (browser preflights remain supported). JSON endpoints validate object bodies;
  payment/call identifiers must be UUIDs. Bodies are limited to 16 KiB, webhooks to 256 KiB, including streamed
  requests without Content-Length. Service credentials and webhook secrets fail closed when missing.
- JSON responses use no-store and nosniff headers.
- Provider requests have atomic database counters per account, shared across Edge Function instances: 3 calls,
  10 payment requests, 5 door QR requests and 5 deposit QR requests per minute. Excess attempts return HTTP 429.
- Flutter private files are cached per account and cleared on sign-out and authentication changes.
- Try-on downloads accept object paths or public URLs in this project's own storage bucket. External garment
  URLs must be uploaded to product-images first, unless their https host is listed in `TRYON_IMAGE_HOSTS` (e.g. `images.unsplash.com` for the demo catalog). Redirects are disabled; download size is bounded at 8 MiB and
  decoded image dimensions at 25 million pixels. Private requests never accept an absolute URL.

## Repeatable checks

`npm run test:security` checks production-mode database permissions (without dev.sql), anonymous denial,
all service-only jobs, private default function grants, RLS on every application table, customer isolation,
direct-write restrictions, temporary-table shadowing, durable provider quotas, HTTP validation, and missing credentials.

`npm run test:db` runs these alongside the existing business/payment/access regressions, with two concurrent
files to bound PGlite memory use while another developer is working.

Worker URL checks: `python -m unittest discover -s tryon-worker -p test_*.py`.
On this workstation use `C:\Python314\python.exe`.

Type check the seven Edge Function entry points with `deno check --config supabase/functions/deno.json`.
The worker image must be rebuilt so `storage_url.py` is included.

## Validation results

- Full database suite: **308 passed, 0 failed**.
- Focused security suite: **12 passed**; worker URL tests: **3 passed**.
- Deno type checks: all seven Edge Function entry points passed.
- Flutter analyze: shared vestra_core package and customer, partner, console, store, picker apps all report no issues.
- npm audit: zero known vulnerabilities in the Node dependency tree.
- Tracked-source scan for common key formats: only a runtime-generated key marker in push.test.mjs matched.
  This is a limited pattern scan, not a history/build-artifact secrets audit.
- Validation logs are saved outside the checkout in `D:\Vetsra\security-validation-20261029`.

Claude added migration 108 while this work was underway. The security migration uses **109** to avoid conflict.
Integration still needs testing with Claude's finished changes; this suite ran against the security branch's base.
Rebuild/release the Flutter apps to deliver the cache fix, in addition to deploying the backend changes.

## Existing protections inspected

All application tables enable RLS. Authentication is provided by Supabase; the database resolves roles from
profiles. Payment/order/worker mutations are service-only and payment webhooks authenticate their raw body
with HMAC. KYC, complaints, and try-on buckets are private with owner-folder policies. Storage migrations
declare file-size and image MIME limits. Existing tests cover payments, refunds, staff roles, stores, and brands.

## Required release verification / remaining work

- Apply migration 109 and redeploy the Edge Functions and worker before these changes protect a hosted app.
  Do not deploy `supabase/local/server.mjs` or `dev.sql`: they intentionally support a fixed OTP and simulated
  payments. The running demo was not restarted or migrated.
- Verify actual hosted Supabase policies/grants, private bucket settings, signed URL behavior and realtime
  access with two real accounts. PGlite skips `-- supabase-only` migrations and cannot establish those results.
- Verify hosted OTP resend/verification throttles, SMS abuse protection, approved redirect URLs, token/session
  lifetimes and privileged-user MFA. These account settings were not available in this review.
- Add payment/QR creation idempotency and concurrency-safe try-on quotas. Per-account provider limits are now
  enforced, but do not replace gateway/IP abuse protection or prevent multi-account abuse.
- Review release builds for HTTPS endpoints and publishable keys only; scan build artifacts and repository
  history for secrets. No live secrets were read, rotated, or changed in this pass.
- Verify backup restoration, alerting for failed logins/payment anomalies, audit retention, and dependency scanning
  in deployment CI. npm audit covers the two Node test dependencies only, not Flutter, Python or hosted services.
- New service-only RPCs must be added to the service list in `_apply_grants()` and to the regression list. The
  existing grant convention still exposes non-underscore functions to signed-in users after applying grants;
  those functions must validate caller role and resource ownership.

No commits, merge, deployment, cloud configuration changes, or production claims are implied by this report.
