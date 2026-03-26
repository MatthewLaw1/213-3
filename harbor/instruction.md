# Per-Bettor Daily Loss Ceiling Enforcement

## Background

Our responsible-gambling compliance team has flagged a critical gap: the platform already allows operators to configure a maximum daily loss amount for each risk profile, but this configuration has **zero enforcement**. A bettor can lose thousands of dollars in a single UTC day and continue placing wagers without interruption. Regulators in two jurisdictions have explicitly asked us when per-bettor daily loss ceilings would be live.

Meanwhile, the trading-analytics team reports that their exposure and handle numbers are permanently inflated. Settled wagers — wins and losses alike — never leave the active-slip tracking, so the analytics dashboard overstates live risk.

## What Must Change

### 1. Enforce the configured daily loss ceiling during bet submission

When a bettor's cumulative net losses for the current UTC day reach or exceed the configured ceiling, any further bet submission must be rejected. The enforcement must use the platform's existing pre-submission risk gate — the same mechanism that already blocks bets when total exposure is too high.

- **Net loss** reflects the true economic impact of each settlement: a losing wager costs the bettor the full amount risked; a winning wager returns the payout to the bettor (reducing net loss); a pushed wager is neutral.
- Tracking must be **per-bettor**, not per-profile or per-tenant. Two bettors under the same risk profile must have independent daily loss tallies.
- Daily loss resets at UTC midnight. Losses from previous days must not carry forward.
- If the risk profile's daily loss ceiling is zero (as with pre-existing profiles), no daily-loss enforcement applies and the existing exposure-ratio gate continues to operate normally.

### 2. Track settlement outcomes for daily loss accumulation

The platform must process wager settlement results so that each settlement updates the bettor's daily loss tally. Today, the risk service's background processing already handles bet-placement events and void events, but settlement outcomes appear to have no effect on risk state. Investigate why, and ensure settlement data flows into the daily loss calculation.

Note that computing the true loss from a settlement requires knowing both what the bettor originally staked and what was paid out. The universal formula for each settlement's loss contribution is: `loss = stake_amount - settled_amount`. For a LOSS (settled_amount is 0), loss equals the full stake. For a WIN (settled_amount exceeds stake), loss is negative (a net gain). For a PUSH (settled_amount equals stake), loss is zero.

**Important**: Examine the WagerSettled event payload emitted by wager-settlement-command. It carries the wager/slip identifier, grade, and settled amount, but does **not** include the bettor's identity or the original stake amount. The risk service must persist a cross-reference from slip to bettor and stake when it first processes the BetSlipSubmitted event, so it can look up this data when processing a subsequent WagerSettled event for the same slip. This cross-reference must be stored durably in the risk service's database (the `risk_exposure_command` PostgreSQL database) alongside the existing ORM models.

### 3. Clean up settled wagers in analytics tracking

Settled wagers must be removed from the live-slip tracking used by the analytics service. Currently only voided wagers are removed. This means the exposure and handle figures are overstated by every settled wager that has ever been processed. Fix this so settled slips are properly retired.

## Acceptance Criteria

1. A bettor whose net losses for the current UTC day meet or exceed the configured daily loss ceiling is blocked from submitting new bets. The rejection uses the same risk-gate mechanism that blocks over-exposed bets today (the `breached` flag and `allowed` field in the recalc response).

2. Net loss is computed correctly using the formula `loss = stake_amount - settled_amount`:
   - A **losing** settlement (grade LOSS, settled_amount = 0) increases the bettor's daily net loss by the full stake.
   - A **winning** settlement (grade WIN, settled_amount > stake) decreases the bettor's daily net loss (a net gain reduces cumulative loss).
   - A **pushed** settlement (grade PUSH, settled_amount = stake) contributes zero to the daily net loss.

3. Daily loss tracking resets at UTC midnight. A bettor blocked on Day 1 can submit bets again on Day 2 (assuming Day 2's losses are within the ceiling).

4. Two bettors sharing the same risk profile are tracked independently. One bettor's losses do not affect another's submission eligibility.

5. The risk recalculation gate considers **both** total exposure ratio (existing) **and** daily net loss ceiling. A bet is blocked if either threshold is breached.

6. Settled wagers are removed from the analytics service's active-slip tracking, correcting the inflated exposure and handle figures.

## Constraints

- Build on the existing infrastructure and event-driven architecture. Do not introduce new message brokers, databases, or external services.
- The pre-submission risk gate is the single enforcement point for bet acceptance decisions. Do not add separate acceptance checks outside this gate.
- Daily loss state in the risk service must be persisted durably in the `risk_exposure_command` PostgreSQL database (not in-memory-only caches) so that service restarts do not lose daily loss state. The analytics projection service follows its existing in-memory event-processing pattern and does not need durable daily-loss persistence.
- The risk service must store a slip-to-bettor cross-reference (including the original stake amount) when processing BetSlipSubmitted events, so that WagerSettled events (which lack bettor identity and stake) can be correlated back to the bettor and used for loss computation.
- Required table names for this task in `risk_exposure_command`: `bettor_daily_losses` (daily loss state) and `bettor_slip_records` (slip-to-bettor/stake cross-reference).
- Event-driven communication between services uses SQS queues via LocalStack at `http://localhost:4566`.
- PostgreSQL is the persistence layer. Each service has its own database on `localhost:5432` (user: `platform`, password: `platform`, database name matches the service name with underscores, e.g. `risk_exposure_command`).
- Redis is available at `redis://localhost:6379` for caching if needed.

## Verifier-Coupled Requirements

The evaluator enforces the following contracts. These are required implementation targets (not test scripts).

1. API contracts:
   - `POST /risk/profiles` accepts profile creation payload including `limits.max_daily_loss` and returns HTTP 200 for valid requests.
   - `POST /risk/recalc` accepts `tenant_id`, `jurisdiction_code`, exposure inputs, and optional `bettor_id`, and returns HTTP 200 for valid requests.
   - Recalc response contract requires top-level `allowed` and nested `result.breached` and `result.exposure_ratio`.
   - If recalc is breached, the response must set `allowed=false`.

2. Daily-loss gate behavior in recalc:
   - Daily-loss checks are scoped by `(bettor_id, tenant_id, jurisdiction_code, loss_date in UTC)`.
   - Daily-loss breach comparator is inclusive: `net_loss >= max_daily_loss`.
   - If no scoped daily-loss row exists, daily-loss gate is not breached.
   - If profile daily-loss limit is non-positive, daily-loss gate is disabled.
   - Recalc must evaluate both gates (existing exposure-ratio gate and daily-loss gate). Either gate can cause breach.
   - Daily-loss logic must be per-bettor isolated, even when bettors share tenant/jurisdiction/profile.
   - Net-loss increases, decreases, and zero contributions must all be reflected correctly in recalc outcomes.

3. Settlement-driven loss accumulation:
   - Settlement contribution formula is `loss = stake_amount - settled_amount`.
   - `WagerSettled` payload lacks bettor identity and original stake, so risk service must persist a durable slip-to-bettor/stake cross-reference when processing `BetSlipSubmitted`.
   - On settlement processing, risk service updates bettor daily-loss state for current UTC date using that cross-reference.

4. Required `risk_exposure_command` table schemas:
   - `bettor_daily_losses` columns:
     - `id VARCHAR(36)` primary key
     - `bettor_id VARCHAR(36) NOT NULL`
     - `tenant_id VARCHAR(36) NOT NULL`
     - `jurisdiction_code VARCHAR(32) NOT NULL`
     - `loss_date DATE NOT NULL`
     - `net_loss NUMERIC(18,2) NOT NULL DEFAULT 0`
     - `settled_count INTEGER NOT NULL DEFAULT 0`
     - `last_event_id VARCHAR(128)` (nullable)
     - unique constraint on `(bettor_id, tenant_id, jurisdiction_code, loss_date)`
   - `bettor_slip_records` columns:
     - `slip_id VARCHAR(36)` primary key
     - `bettor_id VARCHAR(36) NOT NULL`
     - `tenant_id VARCHAR(36) NOT NULL`
     - `jurisdiction_code VARCHAR(32) NOT NULL`
     - `stake_amount NUMERIC(18,2) NOT NULL`
     - `created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()`

5. Analytics active-slip behavior:
   - `BetSlipSubmitted` contributes to active-slip tracking.
   - `WagerSettled` must remove the settled slip from active tracking.
   - This must hold for single-slip and multi-slip flows: settling one slip decreases active count without removing unrelated active slips.
