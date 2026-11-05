---
name: vestra-check
description: Run Vestra's required checks for the current branch (flutter analyze in the apps it touched, the DB tests, and edge-function type checks) and report only failures. Use before saying work is done, and before a merge into main.
context: fork
agent: general-purpose
---

Run the checks `AGENTS.md` requires for the work on this branch, then report. Do not change any file.

What this branch touches compared with `main`:
!`git diff --name-only main...HEAD`
Uncommitted changes:
!`git status --short`
Newest migration on disk: !`git ls-files supabase/migrations | tail -1`

1. Flutter: for every app under `apps/` with a changed file, run `flutter analyze` in that app. If anything in
   `packages/vestra_core` or `packages/vestra_scan` changed, analyze all five apps and that package. "No issues found!"
   is the only pass.
2. Database: if anything under `supabase/` changed, run `npm run test:db` from the repo root. It uses its own
   database, so it is always safe. Capture the summary lines (`ℹ tests`, `ℹ pass`, `ℹ fail`) and the names of failing
   tests only.
3. Edge functions: if anything under `supabase/functions/` changed and `deno` is installed, run
   `deno check supabase/functions/<name>/index.ts` for each changed function.
4. Never run `dart format` (only `apps/picker` may be formatted, and only on purpose). Never start, stop or reset the
   dev API.

Report in under 15 lines: one line per check with pass or fail and counts, then each failure with its file and the
shortest decisive error line. Leave out passing output.
