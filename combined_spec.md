# Combined Specification: Per-Bettor Daily Net Loss Ceiling (Task 213-3)

## Unified Task Overview

This task requires implementing per-bettor daily net loss ceiling enforcement across the sportsbook-odds-platform. The `max_daily_loss` field already exists on the `RiskProfile` model (`risk-exposure-command/app/models.py:60`) and is fully wired through schemas, profile creation, and limit-update endpoints — but is **never enforced**. The complete enforcement pipeline must be built from scratch, connecting settlement events from `wager-settlement-command` through risk tracking in `risk-exposure-command` to the submission gate in `bet-slip-command`, plus analytics cleanup in `trading-analytics-projection`.

The unmodified codebase has these specific gaps:
1. **Phantom field**: `max_daily_loss` is configured but never read by `recalculate_exposure` (routes.py:459)
2. **Silent event drop**: `WagerSettled` events arrive at the settlement queue (workers.py:64-70) but fall through the handler chain's `else` branch (workers.py:162)
3. **Missing payload fields**: `WagerSettled` events lack `bettor_id` and `stake_amount` (wager-settlement-command/routes.py:308-325)
4. **Normalization gap**: `bettor_id` is sent by the recalc client (risk_exposure_command_client.py:44) but dropped by `normalize_exposure_payload` (normalization.py:21-55)
5. **Analytics stale data**: `trading-analytics-projection` has no `WagerSettled` handler (workers.py:191-208), so settled slips inflate exposure

---

## Cross-Component Dependencies

### Component Interaction Map

```
instruction.md
  ├── Describes 3 functional requirements using business language
  ├── Does NOT name files, handlers, or specific code paths
  └── Agent must discover which services/files to change

artifacts.md
  ├── 7 signal items across 5 locations (tickets, threads, DMs, config)
  ├── ~22 noise items diluting signal
  ├── Key signals: SBK-068 (compliance), SBK-069 (analytics), SBK-070 (bettor complaint)
  ├── THREAD-0025 MSG-000723 mentions "max_daily_loss column" in passing
  └── DM D00000011 reveals settlement events "logged and dropped"

cheat_sheet.md
  ├── 6-insight chain with exact file paths and line numbers
  ├── Complete data flow: BetSlipSubmitted → BettorSlipRecord → WagerSettled → BettorDailyLoss → recalc gate
  ├── Integration traps (6 failure modes)
  └── Worked examples with numerical calculations

solution.md
  ├── 8-step implementation with code snippets
  ├── 2 new ORM models (BettorSlipRecord, BettorDailyLoss)
  ├── Modifications to 2-3 services (risk-exposure-command primary, trading-analytics-projection, optional wager-settlement-command)
  └── Architecture diagram

test_guidance.md
  ├── 18 tests (T01-T18) covering all difficulty.json must_capture requirements
  ├── All tests assert on PUBLIC endpoint responses (breached, allowed, HTTP 409, active_slip_count)
  ├── Every test fails on unmodified code (null agent guarantee)
  └── Cross-service end-to-end tests (T02, T18)
```

### Critical Data Flow (All Components Must Agree)

1. **BetSlipSubmitted event** (`bet-slip-command/app/routes.py:672-696`):
   - Fields: `slip_id`, `bettor_id`, `stake_amount`, `tenant_id`, `jurisdiction_code` + others
   - Consumed by: risk-exposure-command worker (`_handle_betslip_submitted` at workers.py:188), trading-analytics-projection

2. **WagerSettled event** (`wager-settlement-command/app/routes.py:308-325`):
   - Fields: `request_id`, `wager_id`, `slip_id`, `market_id`, `fixture_id`, `grade`, `settled_amount`, `tenant_id`, `jurisdiction`, `service`
   - **Missing**: `bettor_id`, `stake_amount` — this is the key trap
   - Currently silently dropped by risk-exposure-command (else branch at workers.py:162)
   - Not handled by trading-analytics-projection (workers.py:191-208)

3. **Recalc endpoint** (`risk-exposure-command/app/routes.py:459`):
   - Input: POST payload with `bettor_id` (sent by client at risk_exposure_command_client.py:44)
   - `bettor_id` dropped during normalization (normalization.py:21-55)
   - Currently: `breached = exposure_ratio > Decimal("1.0")` (line 505)
   - Needed: Also check daily loss vs `profile.max_daily_loss`

4. **Submission gate** (`bet-slip-command/app/routes.py:627-637`):
   - Reads ONLY `breached` (line 630) and `allowed` (line 632)
   - `if allowed is False or breached is True: raise HTTPException(409)` (line 636)
   - Adding new response fields is useless — must set `breached=True`

### Service Port Mapping (from harbor.json)

| Service | Port |
|---------|------|
| bet-slip-command | 8000 |
| risk-exposure-command | 8005 |
| trading-analytics-projection | 8008 |
| wager-settlement-command | 8009 |

---

## Coherence Fixes Applied

### 1. difficulty.json — bettor_id Already Sent by Client (3 fixes)

**Problem**: Two `must_capture` entries incorrectly stated bettor_id needs to be "added to the recalc client payload." In reality, `bettor_id` is already sent at `risk_exposure_command_client.py:44`. The gap is in `normalize_exposure_payload` which drops it.

**Fixes**:
- `cheat_sheet.must_capture[3]`: Changed to "Must document that bettor_id is already sent in the recalc client payload but is dropped by normalize_exposure_payload"
- `solution.must_capture[4]`: Changed to "Must recognize bettor_id is already sent by RiskExposureCommandClient but dropped during normalization"
- `solution.difficulty_threats[0]`: Changed to reference normalization gap instead of client modification
- `instruction.must_capture[4]`: Changed "Must require changes across at least 4 services" to "Must require investigation across at least 4 services but code changes only in 2-3 (bet-slip-command needs no code changes)"

### 2. test_guidance.md — T01 Contradictory Values

**Problem**: T01 setup said `max_daily_loss=500` but the assertion noted `$300 < $500` doesn't trigger breach, then had an inline revision note saying "REVISED: use max_daily_loss=200." The setup and assertion were inconsistent.

**Fix**: Changed setup to `max_daily_loss=200` and cleaned up assertion text to "$300 > $200 triggers breach."

### 3. solution.md — _handle_wager_voided Line Range

**Problem**: Referenced `_handle_wager_voided` at "lines 310-430+" and "after line ~430." Actual function spans lines 310-417.

**Fix**: Updated both references to 310-417 and "after line ~417."

### 4. artifacts.md — WagerSettled Payload Field List

**Problem**: Codebase references section listed 8 fields for WagerSettled payload but omitted `request_id` and `service`. Actual payload has 10 fields.

**Fix**: Added `request_id` and `service` to the field list.

---

## Key Invariants Across All Specs

These facts are consistent across all 5 specs and verified against the codebase:

1. **Loss formula**: `net_loss = stake_amount - settled_amount` (LOSS: positive, WIN: negative, PUSH: zero)
2. **Enforcement mechanism**: Set `breached = True` in recalc response — the ONLY way to trigger rejection
3. **Per-bettor scoping**: Daily loss keyed by `(bettor_id, loss_date)`, not profile-level
4. **UTC day boundary**: `loss_date = datetime.now(tz=timezone.utc).date()`
5. **BettorSlipRecord bridge**: Required because WagerSettled lacks bettor_id and stake_amount
6. **No bet-slip-command code changes**: Client already sends bettor_id, gate already checks breached
7. **Analytics cleanup**: Remove settled slips from `_ACTIVE_SLIPS` (same pattern as WagerVoided at workers.py:205-208)

---

## Test Coverage Matrix

| Requirement | Tests | Services Exercised |
|---|---|---|
| Settlement-driven loss tracking | T01, T03, T04 | risk-exposure-command, wager-settlement-command |
| Loss formula correctness | T04, T05, T06, T12 | risk-exposure-command |
| Daily loss gate in recalc | T10, T15 | risk-exposure-command |
| Per-bettor isolation | T08 | risk-exposure-command |
| Per-profile ceiling variation | T14 | risk-exposure-command |
| UTC day boundary | T07 | risk-exposure-command |
| Cumulative accumulation | T11 | risk-exposure-command |
| Win offset | T05, T13 | risk-exposure-command |
| Push neutrality | T06 | risk-exposure-command |
| Cross-service bettor_id bridging | T16 | risk-exposure-command |
| Analytics settlement cleanup | T09, T17 | trading-analytics-projection |
| End-to-end 3-service chain | T02, T18 | bet-slip-command, risk-exposure-command, wager-settlement-command |
