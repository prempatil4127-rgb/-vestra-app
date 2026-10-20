# Cycle counts and store variance: plan

Decided with Prem on 2026-10-20. Builds on the cycle counts in `supabase/migrations/20261019000042_counts.sql`
(blind counts, a recount by someone else, then approval) and Store Console's `apps/store/lib/counts.dart`.

## Decisions

| Topic | Decision |
|---|---|
| Wrong-shelf scan | Shows the item's photo and the shelf it belongs on. **Add to this shelf** counts it here. **It's from R012** leaves it out of this count and sends it to put-away so it goes back. |
| Loss / gain | Shown after hand-in, never while scanning (counts stay blind). Shows missing pieces and ₹ (loss) and extra pieces and ₹ (gain). |
| No difference | Closes automatically and is recorded as a zero variance. |
| Recount | Kept: a mismatch is recounted by someone else before anyone approves it. |
| Approvers | The store manager and assistant store manager can each decide any size (the small-difference limit goes). |
| Buttons | **Approve** (stock changes), **Decline** (stock stays, reason required, closes as declined), **Count again**. |
| Variance sources | Cycle count differences, damaged on the shelf (a new **Mark damaged** action), damaged at receiving, return write-offs, missing at pick, picker damage and rider damage. |
| IDs | Store code + a running number per store: `VAR-BAN01-000123`, `CC-BAN01-000045`. |
| Picker / rider deduction | The default is a % of the selling price set centrally, capped at the piece's cost. The approver can change it from ₹0 up to cost. |
| Where it goes | Riders: a penalty line in rider earnings tied to the variance ID, shown in the partner app. Pickers: a deduction record by variance ID that central exports for payroll. |
| Dispute | The picker or rider can dispute once, with a note. Central waives or keeps the charge in Vestra Console. |
| Central (Vestra Console) | View and track (by India, city, cluster or store; search by CC or VAR ID; history; export). Also approve or decline anything still waiting, and reverse a store's decision later with a reason. Reversing undoes the stock change. |

## Phases

1. **Database.** These tables:
   - `variances`: the ID, store, source, status, pieces and ₹ in both directions, who and when.
   - `variance_lines`: one row per item: expected, counted, the difference, cost and price.
   - `variance_events`: the history of every step, with who, when and a note.
   - `staff_deductions`: who is charged, the amount, the variance, and the dispute state.

   Count tasks also get a CC ID, and past counts are copied in as variances.
2. **Wrong-shelf scan** in the count screen.
3. **Loss / gain summary** after hand-in.
4. **Approve / Decline / Count again** for the store manager and assistant store manager, with auto-close at zero. Each decision writes the variance and its history.
5. **Store variance page** in Store Console, in two parts:
   - 5a, done: every variance with filters and each one's history; Mark damaged on the shelf; approving damage can
     charge a picker or rider (riders' charges go into their earnings).
   - 5b, done: automatic variances from damage at receiving, return write-offs and missing at pick; pickers and riders
     see their charges (Store Console and the partner app) and can dispute once.
6. **Vestra Console**: a Counts & variances page for India, city, cluster or store:
   - search by ID and see each one's history;
   - approve or decline what is still waiting, reverse a decision, decide disputes;
   - export, including picker deductions for payroll.
