# Test Guidance: Per-Bettor Daily Net Loss Ceiling with Settlement-Driven Enforcement

## Part 1: High-Level Overview

### What This Test Suite Validates

This suite validates the complete implementation of per-bettor daily net loss ceiling enforcement — a feature that requires coordinated changes across at least 3-4 services in the sportsbook-odds-platform. The feature connects settlement events from `wager-settlement-command` through risk tracking in `risk-exposure-command` to submission gating in `bet-slip-command`, plus analytics updates in `trading-analytics-projection`.

The unmodified codebase has these characteristics:
- `max_daily_loss` field exists on `RiskProfile` model (`risk-exposure-command/app/models.py:60`) but is **never enforced** — the `recalculate_exposure` endpoint (`routes.py:459`) only checks `exposure_ratio > 1.0`
- `WagerSettled` events arrive at the risk-exposure-command settlement queue (`workers.py:64-70`) but are **silently dropped** — the `process_event` handler chain (`workers.py:154-166`) has no branch for `WagerSettled`, falling through to `else: logger.warning("unknown_event_type")`
- The `WagerSettled` event payload (`wager-settlement-command/app/routes.py:308-325`) does **not include** `stake_amount` or `bettor_id` — only `grade`, `settled_amount`, `wager_id`, `slip_id`, `market_id`, `fixture_id`, `tenant_id`, `jurisdiction`
- `trading-analytics-projection/app/workers.py:172` `process_message` handles `BetSlipSubmitted` (line 191) and `WagerVoided` (line 205) but has **no handler for WagerSettled** — settled slips remain in `_ACTIVE_SLIPS` indefinitely
- `normalize_exposure_payload` (`normalization.py:21-55`) does **not extract** `bettor_id` from payloads, even though the recalc client sends it (`risk_exposure_command_client.py:44`)
- `bet-slip-command` submission gate (`routes.py:636`) checks **only** `breached` and `allowed` from the recalc response — any new response field is ignored unless it sets `breached=True`

### What Makes These Tests Hard

1. **Silent failures are invisible**: WagerSettled events are accepted, pass idempotency, are recorded in `consumed_events`, but produce no behavioral effect. An agent must trace the full handler chain to notice the gap.

2. **Cross-service data bridging**: The WagerSettled event lacks `bettor_id` and `stake_amount`. The agent must realize these come from `BetSlipSubmitted` events and build a lookup mechanism. Using `settled_amount` as the loss (the obvious but wrong approach) yields $0 for LOSS grades and wrong numbers for everything else.

3. **The enforcement gate is one-way**: Adding a `daily_loss_exceeded` field to the recalc response is useless unless it sets `breached=True`. The agent must trace the submission flow to discover this.

4. **Four services must change**: Missing any one link (event processing, data bridging, enforcement gate, analytics) breaks the chain.

### Why This Achieves 10-25% Pass Rate

- Every test fails on the unmodified codebase because the daily loss enforcement pipeline is completely absent
- Tests target observable API responses (`breached`, `allowed`, HTTP status codes) and analytics state (`active_slip_count`) — not implementation details
- The settled_amount trap, bettor_id propagation gap, and enforcement gate requirement each independently cause large groups of tests to fail
- Cross-service integration tests require correct implementation in 3+ services simultaneously

## Part 2: Individual Test Specifications

### Test Inventory

```json
[
  {
    "test_id": "T01_wager_settled_events_not_dropped",
    "test_content": {
      "setup": [
        "Create a RiskProfile via POST /risk/profiles on risk-exposure-command (port 8005) with max_daily_loss=200, max_total_exposure=100000",
        "Process a BetSlipSubmitted event through risk-exposure-command worker with slip_id=S1, bettor_id=BETTOR_A, stake_amount=300, tenant_id and jurisdiction_code matching the profile",
        "Grade the wager via POST /wagers/S1/grade on wager-settlement-command (port 8009) with grade=LOSS, settled_amount=0",
        "Process the resulting WagerSettled event through risk-exposure-command's settlement queue worker"
      ],
      "action": "Call POST /risk/recalc on risk-exposure-command with bettor_id=BETTOR_A, tenant_id, jurisdiction_code, and a small stake_amount (e.g. 10)",
      "assertions": [
        "The recalc response has breached=true (net_loss=$300 from the processed LOSS settlement exceeds max_daily_loss=$200)",
        "The recalc response has allowed=false OR breached=true",
        "This proves WagerSettled was processed (not silently dropped) because on unmodified code, WagerSettled falls through to unknown_event_type and no daily loss is recorded"
      ]
    },
    "why_its_difficult": "The settlement queue IS configured in risk-exposure-command (workers.py:64-70), and WagerSettled events DO arrive and are recorded in consumed_events. An agent might assume they're already processed without reading the if/elif/else handler chain at workers.py:154-166 to discover the silent drop.",
    "why_its_fair": "The handler chain is 12 lines of simple if/elif/else. The missing WagerSettled branch is discoverable by reading process_event. The settlement queue config explicitly shows events should arrive.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "Agent must add WagerSettled handling in process_event, track daily losses, and integrate loss checking into recalculate_exposure. The test checks behavioral outcome (breached response) not implementation structure.",
    "behavioral_check": "Asserts on the PUBLIC recalc endpoint response (breached/allowed fields that exist in the baseline RecalcResult schema at schemas.py:104-112). Does NOT assert on new table names, column names, or handler function names."
  },
  {
    "test_id": "T02_end_to_end_submission_rejection",
    "test_content": {
      "setup": [
        "Create a RiskProfile with max_daily_loss=500, max_total_exposure=100000",
        "Create a bet slip in OPEN state via bet-slip-command (port 8000)",
        "Submit it → triggers recalc → BetSlipSubmitted event published",
        "Ensure the BetSlipSubmitted event is processed by risk-exposure-command worker (so bettor→slip mapping is stored)",
        "Grade the wager LOSS (settled_amount=0, stake was $300) via wager-settlement-command",
        "Process the WagerSettled event through risk-exposure-command",
        "Repeat with a second bet: submit ($300 stake), grade LOSS, process settlement",
        "Now net_loss = $300 + $300 = $600 > $500"
      ],
      "action": "Create and submit a third bet slip for the same bettor ($50 stake) via bet-slip-command POST /bet-slips/{id}/submit",
      "assertions": [
        "The submission returns HTTP 409 (risk service rejected submission) because the recalc gate sets breached=true due to daily loss exceeding max_daily_loss",
        "This exercises the full 3-service chain: wager-settlement-command (grading) → risk-exposure-command (loss tracking + recalc) → bet-slip-command (submission gate at routes.py:636)"
      ]
    },
    "why_its_difficult": "Requires correct implementation across 3 services: WagerSettled handler in risk-exposure-command, daily loss tracking with bettor_id correlation, and breach flag integration in recalc. Missing any single link allows the submission to succeed.",
    "why_its_fair": "The submission gate (bet-slip-command routes.py:636) is plainly visible: `if allowed is False or breached is True: raise HTTPException(409)`. The recalc endpoint's response schema is documented.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test MUST exercise the end-to-end flow through actual HTTP calls to all 3 services. Do not mock the recalc response.",
    "behavioral_check": "Asserts on HTTP status code (409) from a PUBLIC bet-slip-command endpoint. The 409 response and its meaning already exist in baseline code (routes.py:637)."
  },
  {
    "test_id": "T03_settlements_drive_daily_loss_not_bet_placement",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=500, max_total_exposure=100000",
        "Submit two bets ($300 each) for bettor A, so two BetSlipSubmitted events are processed",
        "Do NOT grade either wager — no WagerSettled events exist"
      ],
      "action": "Call POST /risk/recalc for bettor A with a small stake",
      "assertions": [
        "Recalc returns breached=false and allowed=true (no settlements means daily loss is $0, well under $500)",
        "THEN grade both wagers as LOSS (settled_amount=0) and process WagerSettled events",
        "Call POST /risk/recalc again for bettor A",
        "Now recalc returns breached=true (net_loss=$600 > $500)",
        "This proves daily loss is driven by settlements, not by bet placement"
      ]
    },
    "why_its_difficult": "An agent might track daily loss at bet submission time (from BetSlipSubmitted) instead of at settlement time (from WagerSettled). This test catches that mistake by verifying the loss only appears after settlements are processed.",
    "why_its_fair": "The feature description says 'realized losses' which clearly means settled, not just wagered. The data flow from WagerSettled → loss tracking is the natural implementation path.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test must have two phases: pre-settlement (not breached) and post-settlement (breached). The first phase verifies no premature blocking; the second verifies correct blocking after settlements.",
    "behavioral_check": "Both assertions are on the PUBLIC recalc endpoint response (breached/allowed). No implementation details checked."
  },
  {
    "test_id": "T04_loss_equals_stake_minus_settled_not_settled_alone",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=200, max_total_exposure=100000",
        "Submit a bet with stake_amount=250 for bettor A",
        "Process BetSlipSubmitted through risk-exposure-command",
        "Grade the wager LOSS via wager-settlement-command: grade=LOSS, settled_amount=0",
        "Process WagerSettled through risk-exposure-command"
      ],
      "action": "Call POST /risk/recalc for bettor A",
      "assertions": [
        "Recalc returns breached=true (net_loss = stake_amount - settled_amount = $250 - $0 = $250, exceeds max_daily_loss of $200)",
        "If the implementation incorrectly used settled_amount as the loss (the trap), net_loss would be $0, and breached would be false",
        "The test specifically catches the settled_amount trap: on a LOSS grade, settled_amount is 0 (no payout), but the actual loss is the full stake"
      ]
    },
    "why_its_difficult": "The WagerSettled event includes settled_amount which SOUNDS like it could be the loss. But settled_amount is the PAYOUT amount (0 for losses). The actual loss must be computed as stake_amount - settled_amount, requiring the agent to recover stake_amount from the BetSlipSubmitted data since it's not in the WagerSettled payload.",
    "why_its_fair": "The WagerSettled event payload (wager-settlement-command/routes.py:308-325) explicitly shows its fields. Reading it reveals settled_amount is present but stake_amount is not. The BetSlipSubmitted event (bet-slip-command/routes.py:672-696) explicitly includes stake_amount.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test values are chosen so that only the correct formula (stake - settled) produces a breach. Any formula using settled_amount alone yields $0 loss → no breach → test fails.",
    "behavioral_check": "Asserts on breached=true from the PUBLIC recalc endpoint. The distinction between correct and incorrect loss calculation is embedded in the test data, not in checking implementation details."
  },
  {
    "test_id": "T05_win_grade_reduces_net_daily_loss",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=400, max_total_exposure=100000",
        "Bettor A: submit bet $300, grade LOSS (settled_amount=0) → loss_contribution = $300 - $0 = $300",
        "Process BetSlipSubmitted and WagerSettled events through risk-exposure-command",
        "Bettor A: submit bet $200, grade WIN (settled_amount=500, i.e., 2.5x odds return) → loss_contribution = $200 - $500 = -$300",
        "Process BetSlipSubmitted and WagerSettled events"
      ],
      "action": [
        "Call POST /risk/recalc for bettor A. Net loss should be $300 + (-$300) = $0",
        "Assert breached=false (0 < 400)",
        "THEN: Bettor A: submit bet $500, grade LOSS (settled_amount=0) → loss_contribution = $500",
        "Process events. Net loss now = $0 + $500 = $500",
        "Call POST /risk/recalc for bettor A",
        "Assert breached=true ($500 > $400)"
      ],
      "assertions": [
        "First recalc: breached=false (win offset the loss, net_loss=$0)",
        "Second recalc: breached=true (new loss pushes net over ceiling)",
        "This proves WIN grades produce negative loss contributions that reduce the running total"
      ]
    },
    "why_its_difficult": "The agent must implement loss = stake - settled for all grades, not just LOSS. For WIN, settled_amount > stake_amount, producing a negative loss (i.e., a gain). The test ensures this offset is correctly applied.",
    "why_its_fair": "The loss formula stake - settled naturally handles all grades: LOSS ($X - $0 = $X loss), WIN ($X - $Y = negative loss when Y>X), PUSH ($X - $X = $0).",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test uses a sequence where the WIN exactly offsets the LOSS, then a new LOSS pushes past the ceiling. The second assertion (breached=true) fails on null; the first assertion (breached=false after win offset) validates win handling on oracle.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint responses. The test data embeds the win-offset scenario; no implementation details checked."
  },
  {
    "test_id": "T06_push_grade_zero_effect_on_daily_loss",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=300, max_total_exposure=100000",
        "Bettor A: submit bet $250, grade LOSS (settled_amount=0) → net_loss=$250",
        "Process events through risk-exposure-command",
        "Bettor A: submit bet $100, grade PUSH (settled_amount=100, i.e., stake returned) → loss_contribution = $100 - $100 = $0",
        "Process events through risk-exposure-command",
        "Bettor A: submit bet $100, grade LOSS (settled_amount=0) → loss_contribution = $100",
        "Process events. Net_loss now = $250 + $0 + $100 = $350"
      ],
      "action": "Call POST /risk/recalc for bettor A",
      "assertions": [
        "Recalc returns breached=true (net_loss=$350 > $300)",
        "If PUSH incorrectly counted as a loss ($100), net_loss would be $450 — also breached, but for the wrong reason",
        "If PUSH incorrectly reduced loss ($250 + (-$100) + $100 = $250), net_loss=$250 < $300 → not breached (wrong)",
        "The test confirms PUSH has zero effect: the breach is caused by the two LOSSes ($250 + $100 = $350), not the PUSH"
      ]
    },
    "why_its_difficult": "PUSH returns the original stake (settled_amount = stake_amount), so loss = stake - settled = 0. An agent that doesn't handle PUSH correctly might double-count or incorrectly subtract.",
    "why_its_fair": "PUSH semantics (stake returned) are standard sportsbook domain knowledge. The formula stake - settled naturally yields 0 for PUSH.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test data is calibrated so only the correct PUSH handling (zero effect) produces the expected breach at exactly $350. Test must have the breach assertion to fail on null.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint. PUSH handling correctness is tested through carefully chosen amounts, not by inspecting code."
  },
  {
    "test_id": "T07_utc_day_boundary_scoping",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=200, max_total_exposure=100000",
        "Process settlement events that accumulate net_loss > max_daily_loss for the current UTC date"
      ],
      "action": "Call POST /risk/recalc for the bettor",
      "assertions": [
        "Recalc returns breached=true for the current UTC day's accumulated losses",
        "This verifies the system tracks losses per UTC date — the loss is attributed to today",
        "Stronger assertion (if time manipulation is possible): simulate a UTC date change and verify breached=false for the new day (losses reset)",
        "Minimum assertion: after today's settlements, the system correctly sums losses for today only. The breach flag demonstrates active daily loss tracking with date scope"
      ]
    },
    "why_its_difficult": "The agent must implement date-scoped loss tracking (losses keyed by UTC date). Without date scoping, losses accumulate forever and the ceiling becomes a lifetime cap rather than a daily cap. Testing across actual day boundaries requires time manipulation.",
    "why_its_fair": "The feature description explicitly says 'daily loss' and 'UTC day'. Keying by UTC date is the natural implementation.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test must at minimum verify that same-day losses accumulate and trigger breach. If the testing framework supports time manipulation (e.g., freezegun), include a cross-midnight reset test. The breach assertion ensures failure on null.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint. Date scoping is verified through behavioral outcome (breach after sufficient same-day losses), not by querying date columns in implementation-specific tables."
  },
  {
    "test_id": "T08_per_bettor_isolation_not_per_profile",
    "test_content": {
      "setup": [
        "Create a RiskProfile with max_daily_loss=300, max_total_exposure=100000 (shared by tenant/jurisdiction)",
        "Bettor A: submit bet $250, grade LOSS → net_loss_A = $250",
        "Bettor B: submit bet $250, grade LOSS → net_loss_B = $250",
        "Process all BetSlipSubmitted and WagerSettled events through risk-exposure-command",
        "Combined loss = $500 > $300, but individual losses ($250 each) < $300"
      ],
      "action": [
        "Call POST /risk/recalc for bettor A with a $10 stake bet",
        "Assert breached=false (A's daily loss $250 < $300)",
        "THEN: Bettor A: submit bet $100, grade LOSS → net_loss_A now = $350",
        "Process events. Call POST /risk/recalc for bettor A",
        "Assert breached=true ($350 > $300)"
      ],
      "assertions": [
        "First recalc: breached=false — proves losses are per-bettor, not aggregated across the profile",
        "Second recalc: breached=true — proves daily loss tracking still works per-bettor",
        "If implemented per-profile (combined), the first recalc would show breached=true at $500 combined — wrong",
        "The second assertion (breached=true) fails on null, ensuring the test fails on unmodified code"
      ]
    },
    "why_its_difficult": "The WagerSettled event doesn't include bettor_id. The agent must recover bettor_id from BetSlipSubmitted data stored earlier. If tracking is per-profile instead of per-bettor, both bettors get blocked at $500 combined when they shouldn't be.",
    "why_its_fair": "The feature description says 'per-bettor daily loss'. The BetSlipSubmitted event includes bettor_id. The agent can store a slip→bettor mapping at BetSlipSubmitted time.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "Both assertions are required. The first (not breached) validates per-bettor isolation. The second (breached) ensures null fails. Without both, the test is incomplete.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint for different bettor_id values. Per-bettor isolation is verified through data setup, not by inspecting internal data structures."
  },
  {
    "test_id": "T09_analytics_settled_slips_removed_from_active",
    "test_content": {
      "setup": [
        "Process a BetSlipSubmitted event through trading-analytics-projection (port 8008) worker with slip_id=S1, stake_amount=200",
        "Verify GET /analytics/exposure returns active_slip_count >= 1 and total_exposure includes $200"
      ],
      "action": [
        "Process a WagerSettled event through trading-analytics-projection worker with slip_id=S1 (matching the BetSlipSubmitted), grade=LOSS, settled_amount=0",
        "Call GET /analytics/exposure on trading-analytics-projection"
      ],
      "assertions": [
        "active_slip_count has decreased (slip S1 removed from active tracking)",
        "total_exposure has decreased by the settled slip's stake amount",
        "On unmodified code, WagerSettled falls through with no handler in process_message (workers.py:172-220), so the slip stays in _ACTIVE_SLIPS forever"
      ]
    },
    "why_its_difficult": "The settlement queue consumer is configured (workers.py:25: WagerSettled from wager-settlement-events), so events arrive. But the process_message handler chain (lines 191-208) only handles BetSlipSubmitted and WagerVoided. WagerSettled is silently ignored.",
    "why_its_fair": "The process_message function is ~50 lines. The missing WagerSettled branch is immediately visible when reading the if/elif chain. The WagerVoided handler shows the pattern for removing slips.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test must verify active_slip_count and/or total_exposure changes after WagerSettled processing. The exposure endpoint is a PUBLIC GET endpoint at /analytics/exposure.",
    "behavioral_check": "Asserts on PUBLIC /analytics/exposure endpoint response fields (active_slip_count, total_exposure) which already exist in the baseline code (workers.py:95-112)."
  },
  {
    "test_id": "T10_recalc_breached_specifically_from_daily_loss",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=200, max_total_exposure=100000 (very high, so exposure ratio is never breached)",
        "Submit bet $250 for bettor A, grade LOSS (settled_amount=0), process all events through risk-exposure-command",
        "Net daily loss = $250 > $200 = max_daily_loss"
      ],
      "action": "Call POST /risk/recalc for bettor A with stake_amount=10 (very low exposure)",
      "assertions": [
        "breached=true despite very low exposure ratio (10/100000 = 0.0001)",
        "This proves the breach is from daily loss ceiling, NOT from exposure ratio",
        "On unmodified code, breached is only set when exposure_ratio > 1.0 (routes.py:505). With stake=10 and limit=100000, ratio=0.0001 << 1.0, so breached=false on null"
      ]
    },
    "why_its_difficult": "The existing recalc only checks exposure ratio. The agent must ADD daily loss checking as a second breach condition. If the agent only modifies the exposure ratio check, this test fails.",
    "why_its_fair": "The recalculate_exposure endpoint code (routes.py:504-505) clearly shows breached = exposure_ratio > 1.0. Adding a second condition for daily loss is straightforward once the agent understands the requirement.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test uses very high max_total_exposure to ensure exposure ratio is never breached. The only way breached=true is via daily loss enforcement. Stake_amount in the recalc request is kept small to eliminate exposure ratio as a breach source.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint. Test data is designed so the ONLY source of breach is daily loss."
  },
  {
    "test_id": "T11_multiple_loss_settlements_accumulate",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=1000, max_total_exposure=100000",
        "Submit and grade 5 bets for bettor A, each $250 stake, all LOSS (settled_amount=0)",
        "Process all BetSlipSubmitted and WagerSettled events through risk-exposure-command"
      ],
      "action": "Call POST /risk/recalc for bettor A",
      "assertions": [
        "breached=true (net_loss = 5 × $250 = $1250 > $1000)",
        "This verifies cumulative accumulation: each settlement adds to the running daily loss total",
        "On null, no daily loss is tracked, so breached=false"
      ]
    },
    "why_its_difficult": "The agent must implement an upsert/accumulation pattern for daily loss records. Each WagerSettled must ADD to the existing daily total, not overwrite it. If the agent creates a new record per settlement without summing, the last settlement's loss ($250) would be the daily total, not the sum ($1250).",
    "why_its_fair": "Cumulative tracking is standard. The upsert pattern is used elsewhere in the codebase (e.g., policy decisions, exposure snapshots).",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "Use 5 separate settlements to verify accumulation. The per-settlement loss ($250) is below the ceiling ($1000), but the sum ($1250) exceeds it. Only correct cumulative tracking triggers breach.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint. Accumulation is tested through multiple settlements with amounts below individual threshold but above cumulative threshold."
  },
  {
    "test_id": "T12_partial_win_still_positive_loss",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=100, max_total_exposure=100000",
        "Submit bet $200, grade WIN with settled_amount=150 (partial win, less than stake)",
        "loss_contribution = $200 - $150 = $50 (positive, still a net loss despite WIN grade)",
        "Process events",
        "Submit bet $200, grade WIN with settled_amount=120 → loss_contribution = $200 - $120 = $80",
        "Process events. Total net_loss = $50 + $80 = $130"
      ],
      "action": "Call POST /risk/recalc for the bettor",
      "assertions": [
        "breached=true ($130 > $100)",
        "Even though both settlements were graded WIN, the settled amounts were less than the stakes",
        "A correct implementation treats loss = stake - settled for ANY grade, so partial wins still contribute positive loss"
      ]
    },
    "why_its_difficult": "An agent might special-case WIN grades to always produce negative loss. But when settled_amount < stake_amount (e.g., partial cashout, reduced odds), a WIN grade still results in a net loss. The formula stake - settled correctly handles this case.",
    "why_its_fair": "The universal formula (stake - settled) handles all cases naturally. No special casing needed per grade.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "Use WIN grades with settled_amount < stake to test the edge case. The breach from two partial wins proves correct formula application.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint. Grade is WIN but the behavioral outcome (breach) reflects the actual financial loss."
  },
  {
    "test_id": "T13_large_win_offsets_losses_below_ceiling",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=400, max_total_exposure=100000",
        "Bettor A: bet $500, LOSS (settled_amount=0) → loss=$500",
        "Process events → net_loss=$500 > $400",
        "Verify: recalc returns breached=true (this assertion ensures test fails on null)"
      ],
      "action": [
        "Bettor A: bet $100, WIN with settled_amount=300 → loss_contribution = $100 - $300 = -$200",
        "Process events → net_loss = $500 + (-$200) = $300",
        "Call POST /risk/recalc for bettor A"
      ],
      "assertions": [
        "First recalc (after LOSS): breached=true ($500 > $400) — this assertion fails on null",
        "Second recalc (after WIN offset): breached=false ($300 < $400)",
        "This proves large wins correctly reduce accumulated daily loss below the ceiling"
      ]
    },
    "why_its_difficult": "The agent must correctly handle the sign of loss contributions. A WIN with settled > stake produces a negative loss that reduces the daily total. The recalc must check the CURRENT daily total after all settlements.",
    "why_its_fair": "The formula stake - settled naturally produces negative values for wins. The sum of all contributions gives the net daily loss.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test has two phases: breach (after LOSS) and un-breach (after WIN). The first phase ensures null fails. The second phase validates win offset on oracle.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint at two points in time. No implementation internals checked."
  },
  {
    "test_id": "T14_two_profiles_different_ceilings",
    "test_content": {
      "setup": [
        "Create Profile X for tenant-1/US-NJ with max_daily_loss=500, max_total_exposure=100000",
        "Create Profile Y for tenant-2/US-PA with max_daily_loss=200, max_total_exposure=100000",
        "Bettor in Profile X: bet $300, LOSS → net_loss_X=$300",
        "Bettor in Profile Y: bet $300, LOSS → net_loss_Y=$300",
        "Process all events through risk-exposure-command"
      ],
      "action": "Call POST /risk/recalc for each bettor",
      "assertions": [
        "Recalc for Profile X bettor: breached=false ($300 < $500)",
        "Recalc for Profile Y bettor: breached=true ($300 > $200)",
        "The breached=true assertion for Profile Y fails on null",
        "The breached=false for Profile X (while Y is breached) validates that different profiles enforce different ceilings independently"
      ]
    },
    "why_its_difficult": "The agent must look up the correct RiskProfile's max_daily_loss during recalc, not use a global setting. Different profiles have different ceilings. The recalc endpoint resolves profiles by tenant_id/jurisdiction_code.",
    "why_its_fair": "The existing recalc already resolves profiles by tenant/jurisdiction and uses profile.max_total_exposure. Using profile.max_daily_loss follows the same pattern.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "Both assertions needed: the breach (Profile Y) ensures null fails, the non-breach (Profile X) ensures per-profile ceiling application.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint for different tenant/jurisdiction combinations. Profile resolution already exists in baseline."
  },
  {
    "test_id": "T15_recalc_allowed_false_when_daily_loss_breached",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=300, max_total_exposure=100000",
        "Submit bet $400, grade LOSS (settled_amount=0) → net_loss=$400",
        "Process events through risk-exposure-command"
      ],
      "action": "Call POST /risk/recalc for the bettor",
      "assertions": [
        "Response has breached=true",
        "Response has allowed=false",
        "Both fields must be set correctly because bet-slip-command checks BOTH (routes.py:636: `if allowed is False or breached is True`)",
        "On unmodified code, breached=false and allowed=true when exposure ratio < 1.0"
      ]
    },
    "why_its_difficult": "The agent must set breached=true AND ensure allowed=false (or at least not true). The existing code at routes.py:596 sets `allowed=not breached`. If the agent adds a daily loss check that sets breached=True before the response construction, allowed will automatically be False. But if the agent adds a separate field, the submission gate ignores it.",
    "why_its_fair": "The RecalcEnvelope (schemas.py:115-117) has both breached (in result) and allowed fields. The submission gate at bet-slip-command routes.py:627-637 checks both.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "Test must verify both breached and allowed fields in the recalc response. This catches agents that add a separate field without setting breached/allowed.",
    "behavioral_check": "Asserts on breached and allowed from PUBLIC recalc endpoint response. Both fields exist in baseline RecalcEnvelope schema."
  },
  {
    "test_id": "T16_bettor_slip_mapping_enables_loss_tracking",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=200, max_total_exposure=100000",
        "Process BetSlipSubmitted event through risk-exposure-command with slip_id=S1, bettor_id=BETTOR_C, stake_amount=300",
        "Note: The WagerSettled event for S1 will only include slip_id=S1, grade=LOSS, settled_amount=0 — NO bettor_id or stake_amount",
        "Grade wager S1 LOSS via wager-settlement-command, process resulting WagerSettled through risk-exposure-command"
      ],
      "action": "Call POST /risk/recalc with bettor_id=BETTOR_C",
      "assertions": [
        "breached=true (net_loss=$300 > $200)",
        "This proves: (1) BetSlipSubmitted stored the slip_id→bettor_id→stake_amount mapping, (2) WagerSettled handler recovered bettor_id and stake_amount via this mapping, (3) Loss was correctly calculated as stake - settled = $300",
        "On null, WagerSettled is dropped, so no loss tracked → breached=false"
      ]
    },
    "why_its_difficult": "The WagerSettled event (wager-settlement-command/routes.py:312-323) only has wager_id, slip_id, grade, settled_amount, market_id, fixture_id, tenant_id, jurisdiction. The bettor_id and stake_amount must come from elsewhere. The agent must build this cross-reference from BetSlipSubmitted event data.",
    "why_its_fair": "The BetSlipSubmitted event (bet-slip-command/routes.py:672-696) includes bettor_id, stake_amount, and slip_id. The agent can store this at BetSlipSubmitted processing time (which already has a handler at workers.py:188).",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test verifies end-to-end cross-referencing by checking that a recalc with bettor_id reflects losses from settlements where bettor_id was only available via BetSlipSubmitted data.",
    "behavioral_check": "Asserts on breached from PUBLIC recalc endpoint. The cross-referencing is tested through the behavioral outcome, not by querying internal tables."
  },
  {
    "test_id": "T17_analytics_exposure_rollup_after_settlement",
    "test_content": {
      "setup": [
        "Process BetSlipSubmitted events for 3 slips through trading-analytics-projection: S1 ($100), S2 ($200), S3 ($300)",
        "GET /analytics/exposure → active_slip_count=3, total_exposure=$600"
      ],
      "action": [
        "Process WagerSettled event for S2 (grade=LOSS, settled_amount=0) through trading-analytics-projection",
        "GET /analytics/exposure"
      ],
      "assertions": [
        "active_slip_count=2 (S2 removed)",
        "total_exposure=$400 ($100 + $300, S2's $200 removed)",
        "On unmodified code, active_slip_count stays at 3 and total_exposure stays at $600 because WagerSettled is not handled"
      ]
    },
    "why_its_difficult": "The agent must add WagerSettled handling to trading-analytics-projection's process_message, following the pattern of WagerVoided handling (workers.py:205-208). Without it, settled wagers inflate exposure/handle metrics forever.",
    "why_its_fair": "The WagerVoided handler at workers.py:205-208 shows exactly how to remove a slip from _ACTIVE_SLIPS. The WagerSettled handler follows the same pattern.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "The test must verify BOTH active_slip_count AND total_exposure changes. Checking either one alone might pass if the agent partially implements (e.g., removes from count but not from rollup).",
    "behavioral_check": "Asserts on active_slip_count and total_exposure from PUBLIC /analytics/exposure endpoint. Both fields exist in baseline code (workers.py:95-112)."
  },
  {
    "test_id": "T18_three_service_chain_grade_track_gate",
    "test_content": {
      "setup": [
        "Create RiskProfile with max_daily_loss=400, max_total_exposure=100000",
        "Create and submit bet slip ($250) for bettor A via bet-slip-command (port 8000) → BetSlipSubmitted event published",
        "Process BetSlipSubmitted through risk-exposure-command worker",
        "Grade wager LOSS via POST /wagers/{id}/grade on wager-settlement-command (port 8009) → WagerSettled event published",
        "Process WagerSettled through risk-exposure-command worker → net_loss = $250",
        "Repeat: submit + grade another $250 LOSS → net_loss = $500 > $400"
      ],
      "action": "Create and attempt to submit a new bet slip ($50) for bettor A via bet-slip-command",
      "assertions": [
        "Submission returns HTTP 409",
        "The response indicates risk rejection",
        "This exercises the complete 3-service chain: wager-settlement-command publishes WagerSettled → risk-exposure-command processes settlement and tracks daily loss → bet-slip-command's submit_slip calls recalc which returns breached=true → submission rejected at routes.py:636-637"
      ]
    },
    "why_its_difficult": "The full chain requires: (1) WagerSettled handler in risk-exposure-command, (2) bettor-slip mapping from BetSlipSubmitted, (3) correct loss calculation, (4) daily loss check in recalc, (5) breached flag set correctly, (6) bet-slip-command reads breached. Missing any link breaks the chain.",
    "why_its_fair": "Each link in the chain is discoverable by reading the relevant service's code. The submission gate is plainly visible at bet-slip-command/routes.py:636.",
    "what_must_be_implemented_to_preserve_fairness_and_difficulty": "This MUST be a true end-to-end test using actual HTTP calls to all 3 services. No mocking of intermediate services. Events must flow through actual queues/workers.",
    "behavioral_check": "Asserts on HTTP 409 status code from PUBLIC bet-slip-command endpoint. This status code already exists in baseline for exposure breaches."
  }
]
```

### Cross-Referencing: Required Captures Coverage

| Difficulty Contract Requirement | Tests That Cover It |
|---|---|
| Daily loss blocks submission ONLY after settlements push net loss above ceiling | T02, T03, T18 |
| WagerSettled events processed (not silently dropped) by risk-exposure-command | T01, T04, T05, T06, T10, T16 |
| settled_amount vs stake_amount distinction (loss = stake - settled) | T04, T06, T12 |
| WIN grade reduces net daily loss | T05, T13 |
| PUSH grade does not affect daily loss | T06 |
| UTC day boundary reset | T07 |
| Daily loss is per-bettor not per-profile | T08 |
| trading-analytics-projection removes settled slips from active tracking | T09, T17 |
| Tests exercise at least 3 services end-to-end | T02, T18 |

### Null Agent Failure Guarantee

Every test fails on the unmodified codebase because:
- **T01-T08, T10-T16, T18**: Assert `breached=true` from recalc or HTTP 409 from submission. On unmodified code, `recalculate_exposure` (routes.py:505) only sets `breached = exposure_ratio > Decimal("1.0")`. With `max_total_exposure=100000` and small stakes, exposure ratio is always << 1.0, so `breached=false` always. No daily loss enforcement exists.
- **T09, T17**: Assert that `active_slip_count` decreases after WagerSettled processing in trading-analytics-projection. On unmodified code, `process_message` (workers.py:172-220) has no WagerSettled handler, so settled slips stay in `_ACTIVE_SLIPS` forever.

### Key Codebase References (Verified)

| File | Line(s) | What |
|---|---|---|
| `risk-exposure-command/app/models.py` | 60 | `max_daily_loss` field on RiskProfile (unused) |
| `risk-exposure-command/app/workers.py` | 64-70 | Settlement queue consumer config |
| `risk-exposure-command/app/workers.py` | 154-166 | Handler chain with no WagerSettled branch |
| `risk-exposure-command/app/workers.py` | 188 | `_handle_betslip_submitted` (exists, must be extended) |
| `risk-exposure-command/app/routes.py` | 459-597 | `recalculate_exposure` endpoint (only checks exposure_ratio) |
| `risk-exposure-command/app/routes.py` | 504-505 | `breached = exposure_ratio > Decimal("1.0")` |
| `risk-exposure-command/app/schemas.py` | 51-63 | `RecalcExposureRequest` with `extra="allow"` |
| `risk-exposure-command/app/normalization.py` | 21-55 | Does NOT extract bettor_id from payload |
| `wager-settlement-command/app/routes.py` | 308-325 | WagerSettled event payload (no stake_amount, no bettor_id) |
| `bet-slip-command/app/routes.py` | 636 | `if allowed is False or breached is True` gate |
| `bet-slip-command/app/routes.py` | 672-696 | BetSlipSubmitted event (includes bettor_id, stake_amount) |
| `bet-slip-command/app/clients/risk_exposure_command_client.py` | 44 | Already sends bettor_id in recalc payload |
| `trading-analytics-projection/app/workers.py` | 191-208 | process_message: BetSlipSubmitted + WagerVoided only |
| `trading-analytics-projection/app/workers.py` | 79-93 | `_recompute_rollup` (uses _ACTIVE_SLIPS) |
