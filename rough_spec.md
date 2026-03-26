# Per-Bettor Daily Net Loss Ceiling with Settlement-Driven Enforcement

## correct_approach

### The Answer Key

The `max_daily_loss` field already exists on the `RiskProfile` model in risk-exposure-command (`risk-exposure-command/app/models.py:60`) and is fully plumbed through the `RiskLimitsPayload` schema, profile creation, and limit update endpoints — but it is **never enforced anywhere**. The recalc endpoint (`/risk/recalc`) only checks `total_exposure / effective_limit` for its `breached` flag. The entire daily loss enforcement pipeline is missing.

**Correct implementation requires changes to 4 services:**

1. **risk-exposure-command** (primary — models, workers, routes):
   - Add a new `BettorDailyLoss` model/table to track per-bettor, per-UTC-date cumulative net losses. Fields: `bettor_id`, `tenant_id`, `jurisdiction_code`, `loss_date` (DATE in UTC), `net_loss` (NUMERIC), `settled_count` (INT), `last_event_id` (for idempotency).
   - Add a `BettorSlipRecord` model/table to store the mapping of `slip_id → {bettor_id, stake_amount, tenant_id, jurisdiction_code}` populated when BetSlipSubmitted events are processed. This is required because the WagerSettled event does NOT contain `stake_amount` or `bettor_id`.
   - Add a `_handle_wager_settled` handler in `workers.py`'s `process_event` method. Currently, WagerSettled events arrive at the configured settlement queue but fall through to the `else: logger.warning("unknown_event_type")` branch and are silently dropped. The new handler must:
     a) Look up the BettorSlipRecord by `slip_id`/`wager_id` to recover `bettor_id` and `stake_amount`
     b) Compute the loss: if `grade == "LOSS"` → loss = stake_amount; if `grade == "WIN"` → loss = -(settled_amount); if `grade == "PUSH"` → loss = 0
     c) Upsert BettorDailyLoss for the current UTC date, adding the computed loss
   - Modify the `_handle_betslip_submitted` handler to also create a `BettorSlipRecord` storing `slip_id`, `bettor_id`, `stake_amount` from the event payload (which does include all three).
   - Modify the `recalculate_exposure` endpoint (`routes.py:459`) to include daily loss checking AFTER the existing exposure check: look up BettorDailyLoss for today's UTC date using the bettor_id from the request (extractable via the slip_id → BettorSlipRecord lookup or passed in the recalc payload). If `net_loss > max_daily_loss` (and `max_daily_loss > 0`), set `breached = True`. This leverages the existing recalc gate — bet-slip-command already checks `breached`/`allowed`.

2. **wager-settlement-command** (event enrichment):
   - Modify the WagerSettled event payload in `routes.py` to include `stake_amount` and `bettor_id` from the wager record. Currently, the event only includes `grade`, `settled_amount`, `wager_id`, `slip_id`, `market_id`, `fixture_id`, `tenant_id`, `jurisdiction`. The agent should also include `stake_amount: wager.get('stake_amount')` and `bettor_id: wager.get('bettor_id')` or `payload.get('bettor_id')`.
   - Note: The wager record in STATE is built via `_upsert_wager` which merges payloads. If the grade request includes `stake_amount` and `bettor_id`, they'll be in the merged record. But the agent must also ensure the grade endpoint accepts these fields.

3. **bet-slip-command** (submission enrichment):
   - The existing submission flow in `routes.py:459` calls `risk_recalc_client.trigger_recalculation()` and checks `breached`/`allowed`. If the recalc now sets `breached=True` for daily loss excess, the submission is automatically rejected (existing check at line 636: `if allowed is False or breached is True`).
   - However, the `trigger_recalculation` call in `risk_exposure_command_client.py` does NOT pass `bettor_id` in its payload to the `/risk/recalc` endpoint. The agent must add `bettor_id` to the recalc request payload so that risk-exposure-command can look up the bettor's daily loss.
   - The recalc request schema (`RecalcExposureRequest`) uses `extra="allow"`, so extra fields like `bettor_id` can be passed through without schema changes.

4. **trading-analytics-projection** (analytics exposure):
   - The `process_message` function in `workers.py` handles BetSlipSubmitted (adds to `_ACTIVE_SLIPS`) and WagerVoided (removes from `_ACTIVE_SLIPS`), but has **no handler for WagerSettled**. Settled wagers stay in `_ACTIVE_SLIPS` indefinitely, making exposure and hold calculations wrong.
   - Add WagerSettled handling to: (a) remove the slip from `_ACTIVE_SLIPS`, (b) track per-bettor daily loss aggregates in a new in-memory dict (e.g., `_BETTOR_DAILY_LOSSES`).
   - Expose daily loss aggregates via the existing `/analytics/exposure` endpoint or a new `/analytics/daily-losses` endpoint.

### Why simpler bolt-on approaches fail

- **Approach: "Just add a check in bet-slip-command"** — Fails because bet-slip-command doesn't receive WagerSettled events (only WagerVoided) and doesn't have settlement data. The existing architecture routes risk decisions through the recalc endpoint.
- **Approach: "Just add WagerSettled handler in risk-exposure-command without BettorSlipRecord"** — Fails because WagerSettled events don't contain `stake_amount` or `bettor_id`. Without cross-referencing BetSlipSubmitted data, the handler can't compute losses or attribute them to bettors.
- **Approach: "Check daily loss in a separate endpoint"** — Fails because bet-slip-command only checks the recalc endpoint's `breached`/`allowed` response. A separate check would be ignored unless the submission flow is also modified.

## trigger_map

### Write path: POST /wagers/{wager_id}/grade (wager-settlement-command)
- **Must update**: WagerSettled event payload → include `stake_amount`, `bettor_id`
- **Downstream**: risk-exposure-command settlement queue → BettorDailyLoss table → daily loss aggregation
- **Downstream**: trading-analytics-projection settlement queue → _ACTIVE_SLIPS removal → _BETTOR_DAILY_LOSSES update

### Write path: POST /risk/recalc (risk-exposure-command)
- **Must update**: Check BettorDailyLoss for today's UTC date → set `breached=True` if `net_loss > max_daily_loss`
- **Downstream**: bet-slip-command reads `breached`/`allowed` → rejects submission

### Write path: BetSlipSubmitted event → risk-exposure-command worker
- **Must update**: Create BettorSlipRecord with `slip_id`, `bettor_id`, `stake_amount`
- **Downstream**: Used by WagerSettled handler for stake/bettor lookup

### Write path: WagerSettled event → risk-exposure-command worker
- **Must update**: Create/update BettorDailyLoss with computed loss for UTC date
- **Must update**: Create ExposureSnapshot for the settlement

### Write path: WagerSettled event → trading-analytics-projection worker
- **Must update**: Remove slip from _ACTIVE_SLIPS
- **Must update**: Update _BETTOR_DAILY_LOSSES aggregation
- **Must update**: Recompute ROLLUP

## trap_analysis

### Trap 1: The Phantom Field
**Obvious approach**: Agent searches for "daily loss" or "max_daily_loss" and finds the field on RiskProfile. Assumes it's already enforced somewhere and only needs minor wiring.
**Reality**: The field is completely inert. It's set during profile creation/updates and included in the RiskLimitsPayload schema, but ZERO enforcement code exists. The recalc endpoint only checks `total_exposure / effective_limit`. The agent must add an entirely new enforcement path.
**When it breaks**: Agent deploys thinking the existing field "just needs to be turned on" → daily losses are never checked → all submissions pass.

### Trap 2: The Silent Event Drop
**Obvious approach**: Agent sees the settlement queue is configured in risk-exposure-command's worker `__init__` and assumes WagerSettled events are processed.
**Reality**: The `process_event` method's if/elif chain handles BetSlipSubmitted, MarketCreated, PolicySetPublished, WagerVoided — but NOT WagerSettled. Events arrive at the queue, pass through the idempotency layer, and hit `else: logger.warning("unknown_event_type")`. They're silently dropped.
**When it breaks**: Agent modifies the recalc endpoint to check daily losses but never adds the WagerSettled handler → daily losses are always 0 → ceiling is never hit.

### Trap 3: The Missing Stake
**Obvious approach**: Agent reads the WagerSettled event payload and assumes `settled_amount` is the loss amount for LOSS grades.
**Reality**: `settled_amount` is the PAYOUT (0 for losses, positive for wins). The original `stake_amount` is NOT in the WagerSettled event — it only includes `grade`, `settled_amount`, `wager_id`, `slip_id`, `market_id`, `fixture_id`, `tenant_id`, `jurisdiction`. To compute the actual loss, the agent needs the original stake, which must be recovered from BetSlipSubmitted event data stored in risk-exposure-command.
**When it breaks**: Agent computes loss from `settled_amount` alone → all losses are computed as $0 → daily loss ceiling never triggers.

### Trap 4: The Missing Bettor
**Obvious approach**: Agent adds WagerSettled handler in risk-exposure-command and tries to aggregate losses per bettor using the event payload.
**Reality**: The WagerSettled event has `tenant_id` and `jurisdiction` but NO `bettor_id`. Risk profiles are tenant+jurisdiction scoped, not bettor-scoped. To track per-bettor losses, the agent needs to either: (a) store a slip→bettor mapping from BetSlipSubmitted events, or (b) modify wager-settlement-command to include bettor_id in the event.
**When it breaks**: Agent tracks losses at the profile level (all bettors combined) → one bettor's losses trigger the ceiling for all bettors → or the agent can't attribute losses to individual bettors at all.

### Trap 5: The One-Way Gate
**Obvious approach**: Agent adds a new field like `daily_loss_exceeded: bool` to the recalc response and expects bet-slip-command to check it.
**Reality**: bet-slip-command's submission flow (`routes.py:627-637`) ONLY checks `breached` (from `result.breached`) and `allowed` (from the envelope). It does NOT check any other fields. If the agent adds a new field without either: (a) making it set `breached=True`, or (b) modifying the submission flow, the new check is invisible.
**When it breaks**: Agent adds daily_loss_exceeded=True to recalc response → bet-slip-command ignores it → submissions proceed regardless of daily losses.

### Trap 6: The Analytics Blind Spot
**Obvious approach**: Agent assumes trading-analytics-projection already processes WagerSettled events since the settlement queue consumer is configured.
**Reality**: The `process_message` function has explicit branches for BetSlipSubmitted and WagerVoided only. WagerSettled falls through with no processing. Settled wagers remain in `_ACTIVE_SLIPS` indefinitely, making exposure/handle/hold calculations permanently inflated.
**When it breaks**: Agent adds a daily loss analytics endpoint → it shows 0 because WagerSettled is never processed → or the agent doesn't realize the existing analytics are wrong.

### What→How Gap
**What the instruction says**: "Enforce daily loss limits using the existing max_daily_loss configuration when bettors accumulate too many realized losses in a UTC day."
**What the agent must figure out**:
1. WHERE max_daily_loss lives and that it's completely unused
2. WHERE WagerSettled events go and that they're silently dropped
3. WHAT data is missing from WagerSettled events (stake, bettor_id)
4. HOW to bridge the data gap (BettorSlipRecord from BetSlipSubmitted)
5. WHERE the enforcement gate is (recalc → breached → bet-slip-command)
6. WHAT other services need changes (wager-settlement-command event, trading-analytics-projection)

## cross_concerns

### Daily Loss Tracking × Exposure Calculation
The recalc endpoint currently computes `exposure_ratio = total_exposure / effective_limit` and sets `breached = exposure_ratio > 1.0`. The daily loss check must set `breached = True` if EITHER the exposure ratio exceeds 1.0 OR the daily net loss exceeds `max_daily_loss`. Getting the exposure check right but missing the daily loss check (or vice versa) means the feature only works in one dimension.

### BetSlipSubmitted Handling × WagerSettled Handling
The BetSlipSubmitted handler in risk-exposure-command must populate BettorSlipRecord BEFORE any WagerSettled events arrive for that slip. If the agent only adds the WagerSettled handler without the BettorSlipRecord population, the lookup will fail and losses won't be tracked. The two handlers have a temporal dependency.

### Event Enrichment × Consumer Expectations
If the agent modifies the WagerSettled event in wager-settlement-command to include `stake_amount` and `bettor_id`, this helps risk-exposure-command. But if the agent relies on event enrichment INSTEAD of BettorSlipRecord, the solution breaks for wagers graded before the enrichment is deployed (no backfill). The robust approach stores the mapping at BetSlipSubmitted time.

### Policy Multiplier × Daily Loss Limit
The existing recalc applies a `policy.max_exposure_multiplier` to compute `effective_limit = profile.max_total_exposure * multiplier`. The agent must decide whether `max_daily_loss` is also multiplied by the policy factor or is an absolute cap. The spec doesn't explicitly say, creating a design decision the agent must make consistently.

### Recalc Bettor ID × Client Payload
The bet-slip-command's `RiskExposureCommandClient.trigger_recalculation()` does NOT pass `bettor_id` in its payload. The recalc endpoint needs bettor_id to look up daily losses. The agent must thread bettor_id through the client call. The `RecalcExposureRequest` schema uses `extra="allow"` so the field passes through, but the normalization function (`normalize_exposure_payload`) must also extract it.

## fairness_justifications

### F1: max_daily_loss field exists and is configured
The field is visible on the RiskProfile model (`risk-exposure-command/app/models.py:60`), in the RiskLimitsPayload schema (`schemas.py:30`), and is set during profile creation and limit updates. An agent reading the data model will see it.

### F2: WagerSettled event arrives at risk-exposure-command
The settlement queue consumer is explicitly configured in `workers.py:64-70`. The event type "WagerSettled" is in the wager-settlement-command's ROUTE_EVENT_TRIGGERS. The queue name is `sportsbook-odds-platform-risk-exposure-command-settlement-queue`. An agent tracing event flows will find this.

### F3: WagerSettled event payload contents
The wager-settlement-command's routes.py explicitly constructs the WagerSettled payload (lines 308-325). An agent reading this will see exactly what fields are included and what's missing.

### F4: Recalc is the enforcement gate
The bet-slip-command's submit_slip endpoint (routes.py:615-637) calls `risk_recalc_client.trigger_recalculation()` and checks `breached`/`allowed`. This is plainly visible in the code.

### F5: BetSlipSubmitted includes bettor_id and stake_amount
The event published in bet-slip-command/routes.py:672-696 explicitly includes `bettor_id`, `stake`, and `stake_amount` fields.

### F6: trading-analytics-projection WagerSettled gap
The process_message function in trading-analytics-projection/app/workers.py has explicit if/elif branches. Reading the function shows BetSlipSubmitted and WagerVoided are handled, but WagerSettled has no branch.

### F7: Recalc schema accepts extra fields
The RecalcExposureRequest has `model_config = ConfigDict(extra="allow")`, meaning additional fields like `bettor_id` can be passed through without schema changes.

## insight_chain

### Insight 1: Discover the unused max_daily_loss field
- **What**: The RiskProfile model has a `max_daily_loss` field (Decimal, default 0) that is configured via the API but never checked
- **Where**: `risk-exposure-command/app/models.py:60` (field definition), `schemas.py:30` (schema), `routes.py:278-281` (set during creation), `routes.py:329` (set during update)
- **Why non-obvious**: It's one of four limit fields (max_total_exposure, max_single_wager, max_payout, max_daily_loss). The other three appear similarly unused in enforcement (only max_total_exposure is checked in recalc). The agent must read the recalc logic to realize max_daily_loss specifically is the target
- **Why fair**: The field, schema, and API wiring are all visible in the source code
- **If missed**: Agent creates a new field or hardcodes a limit, missing the intended configuration point

### Insight 2: Discover WagerSettled events are silently dropped
- **What**: The risk-exposure-command worker receives WagerSettled events but has no handler for them
- **Where**: `risk-exposure-command/app/workers.py:154-166` (handler chain), `workers.py:64-70` (settlement queue config)
- **Why non-obvious**: The queue IS configured, events DO arrive, and they pass through idempotency. The silent drop happens in the else branch at line 162, logged as a warning. Agent must read the full handler chain to notice the gap
- **Why fair**: The handler chain is a simple if/elif/else readable in 15 lines
- **If missed**: Agent thinks settlements are already processed and only needs to add the daily loss calculation — but no settlement data is ever recorded

### Insight 3: Discover missing stake_amount and bettor_id in WagerSettled event
- **What**: The WagerSettled event payload lacks stake_amount (needed to compute loss) and bettor_id (needed for per-bettor tracking)
- **Where**: `wager-settlement-command/app/routes.py:308-325` (event payload construction)
- **Why non-obvious**: The event includes `settled_amount` which SOUNDS like it could be the loss, but it's actually the payout (0 for losses). And `tenant_id` is there but `bettor_id` is not
- **Why fair**: The event payload is explicitly constructed with named fields; reading it reveals what's present and absent
- **If missed**: Agent computes losses as 0 (from settled_amount on LOSS grades) or can't attribute losses to bettors

### Insight 4: Discover BetSlipSubmitted contains needed data
- **What**: The BetSlipSubmitted event (published by bet-slip-command) includes `bettor_id`, `stake`, `stake_amount`, and `slip_id` — all fields needed to bridge the gap
- **Where**: `bet-slip-command/app/routes.py:672-696` (event payload)
- **Why non-obvious**: The agent must cross-reference two different services' event payloads to realize the data exists but in a different event
- **Why fair**: Both event payloads are plainly visible in their respective routes.py files
- **If missed**: Agent tries to modify wager-settlement-command to include the data (which is fragile) instead of using existing BetSlipSubmitted data

### Insight 5: Discover the recalc gate mechanism
- **What**: bet-slip-command submission ONLY checks `breached` and `allowed` from the recalc response; a new daily-loss field would be ignored
- **Where**: `bet-slip-command/app/routes.py:627-637` (breached/allowed check)
- **Why non-obvious**: Agent might assume adding a field to the recalc response is sufficient, without checking what the consumer actually reads
- **Why fair**: The submission logic is a clear if statement reading specific fields
- **If missed**: Agent adds `daily_loss_exceeded` to recalc but bet-slip-command ignores it; submissions proceed

### Insight 6: Discover bettor_id is not passed to recalc
- **What**: The RiskExposureCommandClient.trigger_recalculation() builds a payload without bettor_id, even though bet-slip-command has it
- **Where**: `bet-slip-command/app/clients/risk_exposure_command_client.py:38-55` (payload construction)
- **Why non-obvious**: The agent must trace the data flow from submission → client → recalc request to notice bettor_id is available but not forwarded
- **Why fair**: The client's trigger_recalculation method explicitly lists all payload fields
- **If missed**: Recalc endpoint can't identify the bettor → can't look up per-bettor daily loss → check always passes

## worked_examples

### Example 1: Basic daily loss enforcement (naive vs correct)

**Setup**: RiskProfile with `max_daily_loss = $500`, `max_total_exposure = $10000`. Bettor A places two bets in the same UTC day.

**Sequence**:
1. 10:00 UTC: Bettor A submits $200 bet → accepted (BetSlipSubmitted event with stake=$200, bettor_id=A)
2. 10:05 UTC: Wager graded LOSS → WagerSettled event (grade=LOSS, settled_amount=0)
3. 10:15 UTC: Bettor A submits $400 bet → accepted
4. 10:20 UTC: Wager graded LOSS → WagerSettled event
5. 10:30 UTC: Bettor A tries to submit $50 bet

**Naive result (current code)**: Submission at step 5 succeeds. Recalc only checks total_exposure ($50) vs max_total_exposure ($10000) → not breached. Daily losses ($600) are never checked.

**Correct result**: Submission at step 5 is rejected. Risk-exposure-command processes WagerSettled events at steps 2 and 4, recording net_loss = $200 + $400 = $600 for today. Recalc at step 5 checks BettorDailyLoss: $600 > $500 → breached = True → bet-slip-command receives `allowed=False`.

### Example 2: Win offsets loss (loss calculation correctness)

**Setup**: max_daily_loss = $300. Bettor B.

**Sequence**:
1. Bet $200, graded LOSS → net_loss = $200 (stake lost, 0 returned)
2. Bet $100, graded WIN at 2.5 odds → settled_amount = $250 → net_loss = $200 + ($100 - $250) = $200 - $150 = $50
3. Bet $300, graded LOSS → net_loss = $50 + $300 = $350

**Naive approach (using settled_amount as loss)**: Loss at step 1 = $0 (settled_amount=0), Win at step 2 = -$250, Loss at step 3 = $0. Total = -$250 (net WIN). Agent never triggers the ceiling. Completely wrong.

**Correct approach (using stake - settled_amount)**: Step 1: loss = $200 - $0 = $200. Step 2: loss = $100 - $250 = -$150 (net win). Step 3: loss = $300 - $0 = $300. Total net_loss = $200 + (-$150) + $300 = $350. Exceeds $300 → ceiling hit.

### Example 3: PUSH doesn't count

**Setup**: max_daily_loss = $100. Bettor C has $80 net loss already.

**Sequence**:
1. Bet $50, graded PUSH → settled_amount = $50 (stake returned) → loss = $50 - $50 = $0
2. Net loss stays $80, under $100
3. Next bet submission → accepted

**If PUSH counted as loss**: net_loss = $80 + $50 = $130 → ceiling hit incorrectly.

### Example 4: UTC day boundary reset

**Setup**: max_daily_loss = $200. Bettor D.

**Sequence**:
1. 23:50 UTC Day 1: Bet $200, graded LOSS → daily_loss (Day 1) = $200
2. 23:55 UTC Day 1: Submission of $50 bet → rejected (daily_loss = $200 >= max_daily_loss = $200)
3. 00:01 UTC Day 2: Submission of $50 bet → accepted (daily_loss for Day 2 = $0)

**Trap**: If agent tracks cumulative loss without date partitioning, the $200 loss carries over to Day 2 and the bettor is permanently blocked.

### Example 5: Missing bettor_id correlation

**Setup**: Bettors E and F share the same tenant+jurisdiction. max_daily_loss = $300.

**Sequence**:
1. Bettor E loses $250
2. Bettor F loses $250
3. Bettor E tries to submit → should be ALLOWED (E's daily loss = $250 < $300)
4. Bettor F tries to submit → should be ALLOWED (F's daily loss = $250 < $300)

**If tracked at profile level (not per-bettor)**: Combined loss = $500 > $300 → both E and F are blocked. Wrong — the ceiling is per-bettor.

## requirements

### R1: WagerSettled Event Processing in risk-exposure-command
**AC**: When a WagerSettled event arrives on the risk-exposure-command settlement queue (`sportsbook-odds-platform-risk-exposure-command-settlement-queue`), it must be processed (not silently dropped). The handler must record the settlement outcome. Currently, the `process_event` handler chain in `risk-exposure-command/app/workers.py:154-166` drops WagerSettled as "unknown_event_type".

### R2: Per-Bettor Daily Loss Accumulation
**AC**: risk-exposure-command must track per-bettor, per-UTC-date cumulative net losses. Net loss for a settlement = `stake_amount - settled_amount` (positive for LOSS grades, negative for WIN grades, zero for PUSH). The `bettor_id` and `stake_amount` must be recovered from BetSlipSubmitted event data stored when the bet was originally submitted (via `_handle_betslip_submitted` in `workers.py:188`), since the WagerSettled event payload (constructed in `wager-settlement-command/app/routes.py:308-325`) does not include these fields.

### R3: Recalc Enforcement of max_daily_loss
**AC**: The `/risk/recalc` endpoint in `risk-exposure-command/app/routes.py:459` must check the bettor's daily net loss against the profile's `max_daily_loss` (field at `models.py:60`). If `max_daily_loss > 0` and `daily_net_loss >= max_daily_loss`, the response must set `breached = True` and `allowed = False`. This leverages the existing gate in `bet-slip-command/app/routes.py:636` where `if allowed is False or breached is True` triggers rejection.

### R4: Bettor ID Propagation to Recalc
**AC**: The bet-slip-command's `RiskExposureCommandClient.trigger_recalculation()` (at `bet-slip-command/app/clients/risk_exposure_command_client.py:25`) must include `bettor_id` in the recalc payload so that risk-exposure-command can look up the bettor's daily loss. The `RecalcExposureRequest` schema already has `extra="allow"` (`schemas.py:52`), so extra fields pass through. The `normalize_exposure_payload` function (`normalization.py`) must also extract `bettor_id`.

### R5: Stake and Bettor Tracking from BetSlipSubmitted
**AC**: When risk-exposure-command processes a BetSlipSubmitted event (handler at `workers.py:188`), it must persist a mapping of `slip_id → {bettor_id, stake_amount}` for later use by the WagerSettled handler. The BetSlipSubmitted event payload (published at `bet-slip-command/app/routes.py:672-696`) includes `slip_id`, `bettor_id`, `stake`/`stake_amount`, and `potential_payout`.

### R6: WagerSettled Processing in trading-analytics-projection
**AC**: The trading-analytics-projection's `process_message` function (`workers.py:172`) must handle WagerSettled events by removing the settled slip from `_ACTIVE_SLIPS` (currently only WagerVoided does this at line 206-208). Without this, settled slips stay in the active tracking indefinitely, inflating exposure and handle calculations.

### R7: Daily Loss Analytics Endpoint
**AC**: trading-analytics-projection must expose daily loss aggregation data, either through the existing `/analytics/exposure` endpoint response or a new dedicated endpoint. This should show per-bettor net loss totals for the current UTC day.

### R8: UTC Day Boundary Handling
**AC**: Daily loss tracking must reset at UTC midnight. The BettorDailyLoss record should be keyed by UTC date. When the recalc checks daily loss, it must query for today's UTC date only. Losses from previous days must not carry over.

## END OF SPEC
