# Difficulty Analysis: Per-Bettor Daily Net Loss Ceiling (Task 213-3)

## Estimated Pass Rate: 15%

This task achieves a 15% estimated pass rate through a chain of 6 non-obvious discoveries where missing any single link produces silently wrong behavior — no errors, no crashes, just permanent non-enforcement.

---

## Component-by-Component Analysis

### Instruction (must_capture: 6 requirements)

**Key constraint**: The instruction uses pure business/PM language — "bettors can keep betting after heavy losses" — and never names files, handlers, model fields, or event types. The agent must translate business symptoms into engineering investigations.

**Must_capture compliance**:
- Describes the feature as "enforce daily loss limits when bettors accumulate too many realized losses" ✓
- Does NOT name `max_daily_loss`, `WagerSettled`, `process_event`, or any specific file ✓
- Does NOT reveal the silent event drop — agent must discover it ✓
- Does NOT reveal the missing payload fields — agent must trace the data flow ✓
- Requires investigation across 4 services (code changes in 2-3) ✓
- Describes symptoms/outcomes, not causes ✓

**Difficulty threats avoidance**: The instruction never provides a checklist of changes or names the `settled_amount` vs `stake_amount` distinction. It describes "net loss" but leaves the computation formula to be discovered.

**Key insight an agent must discover**: The instruction mentions "investigate why settlement outcomes have no effect on risk state" — this requires reading the handler chain to find the silent drop. The instruction cannot say "events are dropped" without collapsing the investigation.

### Artifacts (must_capture: 4 requirements)

**Must_capture compliance**:
- Signal spread across 5 locations: 3 tickets (SBK-068/069/070), 1 Slack thread (THREAD-0025), 1 DM (D00000011), 1 config file, 2 standalone messages ✓
- MSG-000723 in THREAD-0025 casually asks "do we ever use the max_daily_loss column?" — buried in an unrelated schema migration discussion ✓
- `dynamic_config.json` shows `max_daily_loss: "2000.00"` in `default_profile_limits` ✓
- Signal distributed across 5+ artifacts with ~24% signal-to-noise ratio ✓

**Difficulty threats avoidance**: No artifact uses technical language like "WagerSettled handler missing." SBK-068 asks for "evidence of enforcement behaviour" (compliance voice). SBK-070 asks "is the profile field display-only?" (customer support voice). D00000011 says events are "probably logged and dropped" (casual engineering conversation, not a bug report).

**Key insight**: No single artifact reveals the engineering answer. An agent must synthesize: SBK-070 (daily loss not enforced) + THREAD-0025 MSG-000723 (max_daily_loss exists on schema) + D00000011 (settlement events dropped) + MSG-000743 (events ARE flowing) to form a hypothesis about what code to change.

**Trap**: The obvious approach — searching for "daily loss" — finds the `max_daily_loss` field quickly. But knowing the field exists doesn't reveal that WagerSettled events are silently dropped or that the loss formula requires cross-referencing two events.

### Cheat Sheet (must_capture: 5 requirements)

**Must_capture compliance**:
- Documents all 6 insights with exact file paths and line numbers ✓
- Complete data flow: BetSlipSubmitted → BettorSlipRecord → WagerSettled → BettorDailyLoss → recalc gate ✓
- Explains the silent drop: "falls through else branch at workers.py:162" ✓
- Documents bettor_id propagation: already sent by client (line 44) but dropped by normalization (normalization.py:21-55) ✓ (Note: difficulty.json was corrected — the gap is in normalization, not the client)
- Documents breached=True requirement: "Adding a daily_loss_exceeded field is completely invisible to the submission gate" ✓

**Difficulty threats avoidance**: The cheat sheet includes the BettorSlipRecord requirement with full justification (WagerSettled lacks bettor_id and stake_amount). It documents that `breached` must be the enforcement mechanism with a clear explanation of why new fields are ignored.

**Key insight**: Insight 3 (WagerSettled payload lacks stake_amount and bettor_id) combined with Insight 4 (BetSlipSubmitted contains the missing data) reveals the need for the BettorSlipRecord bridge model. This is the deepest integration insight — the agent must realize that data from one event type must be stored to enable processing of another.

### Solution (must_capture: 7 requirements)

**Must_capture compliance**:
- Creates BettorDailyLoss and BettorSlipRecord models in risk-exposure-command ✓
- Adds `_handle_wager_settled` handler in the process_event chain ✓
- Modifies `_handle_betslip_submitted` to store BettorSlipRecord ✓
- Modifies `recalculate_exposure` to check daily loss against `max_daily_loss` ✓
- Recognizes bettor_id is already sent by client but needs normalization fix ✓ (corrected from original must_capture)
- Adds bettor_id extraction to `normalize_exposure_payload` ✓
- Adds WagerSettled branch to trading-analytics-projection `process_message` ✓

**Difficulty threats avoidance**: The solution correctly does NOT modify `bet-slip-command` client (bettor_id already present). It uses `breached=True` as the enforcement mechanism, not a separate field. The loss formula `stake_amount - settled_amount` is applied universally, not special-cased by grade.

**Key insight**: The solution must correctly set `breached = True` (not add a new field) because the submission gate at `bet-slip-command/app/routes.py:636` reads ONLY `breached` and `allowed`. This is documented in Step 5 with the code reference showing `allowed=not breached` at line 596.

### Test Guidance (must_capture: 9 requirements)

**Must_capture compliance**:
- T02, T03, T18: Settlement-driven loss blocks submission ✓
- T01, T04, T05, T06, T10, T16: WagerSettled events processed ✓
- T04, T06, T12: settled_amount vs stake_amount distinction ✓
- T05, T13: WIN grade reduces net daily loss ✓
- T06: PUSH grade zero effect ✓
- T07: UTC day boundary reset ✓
- T08: Per-bettor not per-profile ✓
- T09, T17: Analytics removes settled slips ✓
- T02, T18: End-to-end across 3+ services ✓

**Difficulty threats avoidance**: All tests assert on PUBLIC endpoint responses (`breached`, `allowed`, HTTP 409, `active_slip_count`, `total_exposure`). No test checks for specific table names, handler function names, or internal data structures. The settled_amount trap is tested through calibrated numerical values (T04: stake=250, settled=0, max_daily_loss=200 — only correct formula produces breach).

**Null agent failure guarantee**: Every test fails on unmodified code because:
- `recalculate_exposure` only checks `exposure_ratio > 1.0` (line 505) — with max_total_exposure=100000 and small stakes, ratio is always << 1.0
- Trading-analytics-projection has no WagerSettled handler — `active_slip_count` never decreases after settlement

---

## The 6-Insight Chain: Why Missing Any Link Fails Silently

| Insight | What Happens If Missed | Failure Mode |
|---|---|---|
| 1: max_daily_loss exists but is inert | Agent creates a duplicate field or assumes it "just works" | Wrong field referenced; no enforcement |
| 2: WagerSettled silently dropped | Agent adds recalc check but no settlement processing | Daily loss always reads $0 |
| 3: WagerSettled lacks stake_amount/bettor_id | Agent uses settled_amount as loss ($0 for LOSS grades) | All losses compute as $0 |
| 4: BetSlipSubmitted has the missing data | Agent can't compute losses or attribute to bettors | Loss tracking impossible |
| 5: Only breached=True triggers rejection | Agent adds daily_loss_exceeded field (invisible to gate) | Gate never triggers |
| 6: bettor_id lost in normalization | Agent's recalc can't identify which bettor is submitting | Check always passes |

The critical property is that each failure mode is **silent** — no errors, no exceptions, just daily loss = $0 and breached = false forever. The agent gets no feedback that something is wrong.

---

## Where the Obvious Approaches Fail

1. **"Just check daily loss in bet-slip-command"**: No settlement data available in bet-slip-command. The architecture routes all risk decisions through `/risk/recalc`.

2. **"Just add WagerSettled handler"**: Handler receives grade=LOSS and settled_amount=0, but has no stake_amount (0 tells you nothing about the actual loss). Has no bettor_id (can't attribute the loss).

3. **"Use settled_amount as the loss"**: For LOSS grades, settled_amount = $0 (payout is zero). Every loss computes as $0. Daily ceiling never triggers.

4. **"Add daily_loss_exceeded to recalc response"**: bet-slip-command reads ONLY `breached` and `allowed`. New fields are invisible. The submission always succeeds.

5. **"Track losses per profile"**: Profiles are scoped to (tenant_id, jurisdiction_code) — shared by all bettors in that jurisdiction. One bettor's losses block everyone.

---

## Minimum Viable Understanding

An agent must discover ALL of the following to produce a working solution:

1. `max_daily_loss` exists on RiskProfile but is never checked in recalc
2. WagerSettled events arrive but are silently dropped in the handler chain
3. The loss formula requires `stake_amount` which is NOT in the WagerSettled event
4. `stake_amount` and `bettor_id` are available from BetSlipSubmitted events and must be stored for later lookup
5. The recalc endpoint must set `breached = True` (not a new field) to trigger the submission gate
6. `bettor_id` must be extracted from the recalc payload (it's sent but dropped by normalization)
7. trading-analytics-projection needs a WagerSettled handler to remove settled slips from `_ACTIVE_SLIPS`

Discovering insights 1-6 requires reading code across 4 services. Missing any single insight produces a solution that compiles, runs without errors, and silently fails to enforce the daily loss ceiling.
