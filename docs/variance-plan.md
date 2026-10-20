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

## Damage cases (decided 2026-10-20, replaces charging on approval)

| Topic | Decision |
|---|---|
| Staff codes | Every picker and manager gets an employee code (`EMP-BAN01-001`), every rider a rider code (`RDR-PNQ-0001`). Shown in the person dropdown, their apps and Vestra Console. |
| Raising a case | A store manager or assistant raises a case on any approved damage or written-off return: who (dropdown by code), charge by % of the selling price or a ₹ amount (never more than the pieces' cost), 1 to 3 photos (at least one), and details. Approving damage still takes the pieces out of stock at once. |
| Their side | The picker or rider sees the case as Under review, with the photos, and can reply once. |
| Central review | Vestra Console marks a case genuine (the deduction lands in the rider's earnings or the picker's charges) or not genuine (dropped). No dispute afterwards. A later reversal of the variance waives a charged case. |
| Photo access | The uploader, the store's managers, Vestra Console and the person the case is against. |

## Tickets (decided 2026-10-20, replaces damage cases)

| Topic | Decision |
|---|---|
| One system | Damage cases become tickets; existing cases carry over. Store variance keeps a **Raise a ticket** button that opens the form pre-filled with its VAR ID and item. |
| Who raises | The store manager or assistant store manager, from a new **Tickets** page in Store Console. |
| What a ticket holds | The central team it goes to (Store operations, Rider operations, Customer support, Finance); what happened (Damaged, Torn, Missing, Used / worn, Customer not genuine, Something else); the product (scan or search) and pieces; optionally a VAR ID or an order number; optionally a rider or picker by code, and then optionally a charge (% of the selling price or ₹, never more than the pieces' cost); 1 to 3 photos; details. ID `TKT-BAN01-000001`. |
| Their side | A rider or picker named on a ticket sees it under review with the photos and can reply once. |
| Central | A new **Tickets** page in Vestra Console. Every ops/admin user sees every ticket and filters by team, status, reason and store. Approve (genuine; any charge is deducted then) or reject (not genuine, dropped), both with a note; a deducted ticket can be waived later. Exports, including deductions for payroll. |
| Counts & variances | Loses ticket approval (tickets show read-only, linking to Tickets). Central still approves, declines or reverses variances there. |

Build steps: (1) database and tests, (2) Store Console Tickets page, form and the rider's and picker's view, (3) Vestra Console Tickets page and the Counts & variances clean-up.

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
