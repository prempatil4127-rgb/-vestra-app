# Vestra: read before you change anything

Claude also works in this repo. The full rules are in `AGENTS.md`: read it first. The ones that matter most:

1. Read the claim board, `D:\Vetsra\Vetsra\WORKING.md` (one shared file for every worktree, not the `WORKING.md`
   in this repo), before every task, and add your line (task, files, migration numbers, branch) before you edit.
   Don't edit files Claude has claimed there: ask under "Questions" instead.
2. Work on your own branch (`antigravity/<task>`), not on `main`. Commit only when the user asks.
3. Migrations: take the next number from `WORKING.md` and claim it first. Never edit a committed migration. End each
   one with `select public._apply_grants();`. Run `npm run test:db`: every test must pass.
4. Run `dart format -l 140` on `apps/picker` only. Never run `dart format` on other apps or packages. Run
   `flutter analyze` in every app or package you touched.
5. Don't stop or restart the backend (`npm run dev:api`) without writing it in `WORKING.md` first: it resets the
   shared test data. Stop it with `npm run dev:stop` or Ctrl+C, never by killing node: that corrupts its database.
