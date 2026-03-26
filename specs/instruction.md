# Per-Bettor Daily Loss Ceiling Enforcement

## Background

Our responsible-gambling compliance team has flagged a critical gap: the platform already allows operators to configure a maximum daily loss amount for each risk profile, but this configuration has **zero enforcement**. A bettor can lose thousands of dollars in a single UTC day and continue placing wagers without interruption. Regulators in two jurisdictions have explicitly asked us when per-bettor daily loss ceilings would be live.

Meanwhile, the trading-analytics team reports that their exposure and handle numbers are permanently inflated. Settled wagers — wins and losses alike — never leave the active-slip tracking, so the analytics dashboard overstates live risk. The analytics team also has no visibility into daily loss aggregates by bettor, which the compliance team needs for regulatory reporting.

## What Must Change

### 1. Enforce the configured daily loss ceiling during bet submission

When a bettor's cumulative net losses for the current UTC day reach or exceed the configured ceiling, any further bet submission must be rejected. The enforcement must use the platform's existing pre-submission risk gate — the same mechanism that already blocks bets when total exposure is too high.

- **Net loss** reflects the true economic impact of each settlement: a losing wager costs the bettor the full amount risked; a winning wager returns the payout to the bettor (reducing net loss); a pushed wager is neutral.
- Tracking must be **per-bettor**, not per-profile or per-tenant. Two bettors under the same risk profile must have independent daily loss tallies.
- Daily loss resets at UTC midnight. Losses from previous days must not carry forward.
- If the configured ceiling is zero or unset, no daily-loss enforcement applies (existing behavior preserved).

### 2. Track settlement outcomes for daily loss accumulation

The platform must process wager settlement results so that each settlement updates the bettor's daily loss tally. Today, the risk service's background processing already handles bet-placement events and void events, but settlement outcomes appear to have no effect on risk state. Investigate why, and ensure settlement data flows into the daily loss calculation.

Note that computing the true loss from a settlement requires knowing both what the bettor originally staked and what was paid out. Ensure the data needed for this calculation is available at the point where daily losses are accumulated.

### 3. Clean up settled wagers in analytics tracking

Settled wagers must be removed from the live-slip tracking used by the analytics service. Currently only voided wagers are removed. This means the exposure and handle figures are overstated by every settled wager that has ever been processed. Fix this so settled slips are properly retired.

Additionally, the analytics service should aggregate daily loss totals per bettor so that the compliance team can query current-day loss exposure.

## Acceptance Criteria

1. A bettor whose net losses for the current UTC day meet or exceed the configured daily loss ceiling is blocked from submitting new bets. The rejection uses the same risk-gate mechanism that blocks over-exposed bets today.

2. Net loss is computed correctly:
   - A **losing** settlement increases the bettor's daily net loss by the amount the bettor risked.
   - A **winning** settlement decreases the bettor's daily net loss by the net gain (payout minus the amount risked).
   - A **pushed** settlement does not change the daily net loss.

3. Daily loss tracking resets at UTC midnight. A bettor blocked on Day 1 can submit bets again on Day 2 (assuming Day 2's losses are within the ceiling).

4. Two bettors sharing the same risk profile are tracked independently. One bettor's losses do not affect another's submission eligibility.

5. The risk recalculation gate considers **both** total exposure ratio (existing) **and** daily net loss ceiling. A bet is blocked if either threshold is breached.

6. Settled wagers are removed from the analytics service's active-slip tracking, correcting the inflated exposure and handle figures.

7. The analytics service exposes per-bettor daily loss aggregate data.

## Constraints

- Build on the existing infrastructure and event-driven architecture. Do not introduce new message brokers, databases, or external services.
- The pre-submission risk gate is the single enforcement point for bet acceptance decisions. Do not add separate acceptance checks outside this gate.
- All new data must be persisted durably (not in-memory-only caches) so that service restarts do not lose daily loss state.
