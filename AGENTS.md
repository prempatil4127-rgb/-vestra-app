# Working on Vestra (for every AI and person)

More than one AI works in this repo. These rules keep us from overwriting each other. Read them before your
first change, and read `WORKING.md` before every task.

## 1. Claim before you change anything

`WORKING.md` is the claim board: **`D:\Vetsra\Vetsra\WORKING.md`**, one shared file outside git, so every worktree
sees the same claims. (The `WORKING.md` in this repo only points there.) Before you edit, add one line: who you are, what you're doing, which files or
folders, and which migration numbers you're taking. Remove your line when your work is committed.

- Don't edit files someone else has claimed. If you need to, write a note under "Questions" in `WORKING.md` and
  wait for the user.
- Shared code needs a claim even for a one-line change: `packages/vestra_core`, `packages/vestra_scan` and
  `supabase/local`.

## 2. Database migrations (`supabase/migrations`)

- Names are `YYYYMMDD` + a 6-digit running number + `_name.sql`, and the number only goes up. Take the next free
  number and claim it in `WORKING.md` before you write the file, so two of us never use the same number.
- Never edit a migration that's already committed. To change a function, add a new migration with
  `create or replace function`, copied from the latest version of that function (grep every migration, take the
  last one) and then changed.
- End every migration with `select public._apply_grants();`.
- New logic needs a test in `supabase/tests/*.test.mjs`. Run `npm run test:db`: every test must pass.

## 3. Flutter code

- Formatting: run `dart format -l 140` on `apps/picker` only. Every other app and package is formatted by hand.
  Never run `dart format` there: it rewrites thousands of lines. Match the code around your change.
- Run `flutter analyze` in each app or package you touched: "No issues found!" is required.
- Changing `packages/vestra_core` affects all five apps: analyze all of them.
- Words in the app are plain, everyday English: short sentences, no jargon.

## 4. Git

- Work on your own branch, ideally in your own git worktree (`git worktree add ../vestra-<you> -b <you>/<task>`).
  `main` gets only finished work, merged when the user asks.
- Commit only when the user asks. Never rewrite history (`reset --hard`, `push --force`, rebase of shared
  branches) and never delete someone else's branch.
- Before merging into `main`: merge `main` into your branch first, re-run `npm run test:db` and `flutter analyze`,
  then merge.
- End commit messages with your own `Co-Authored-By:` line.

## 5. The local backend

- `npm run dev:api` runs the API on `localhost:54321` (sign-in code `123456`) and the built web apps on ports 3001
  (customer), 3002 (partner), 3003 (console), 3004 (store) and 3005 (picker). Only one copy can run.
- Its database is saved in `supabase/local/.data` (in the folder it runs from) and survives restarts. A new migration
  isn't in that saved data: apply it, or restart with `--reset` for fresh seed data. `npm run demo` is a fresh reset
  with the Baner rider kept online, for showing the app. Don't stop, restart or reset it while the other AI is
  testing: say so in `WORKING.md` first.
- Stop it with `npm run dev:stop` (or Ctrl+C in its terminal). Never kill the node process: the database is only safe
  on disk once it's closed, and a killed server leaves `.data` unreadable. `.claude/settings.json` blocks `taskkill`
  and `Stop-Process` for Claude for this reason.
- The tests (`npm run test:db`) use their own database, so they're always safe to run.
- The web apps are served from `apps/*/build/web`. After changing an app, run `flutter build web` in it.

## 6. Logins for testing (local only)

Code `123456` for all: 9000000001 admin, 9000000002 store manager (Baner), 9000000003 store staff,
9000000004 rider.
