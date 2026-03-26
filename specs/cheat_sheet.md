# Cheat Sheet: Per-Bettor Daily Net Loss Ceiling with Settlement-Driven Enforcement

## Overview

The `max_daily_loss` field exists on `RiskProfile` (`risk-exposure-command/app/models.py:60`) and is fully configured through APIs — profile creation (`routes.py:281`), limit updates (`routes.py:329`), and schemas (`schemas.py:30`). However, **zero enforcement code exists**. The `recalculate_exposure` endpoint (`routes.py:459`) never reads `max_daily_loss`. WagerSettled events arrive at the risk-exposure-command settlement queue but are silently dropped at `workers.py:162`. The entire daily loss tracking and enforcement pipeline must be built from scratch across 4 services.

---

## Insight Chain (6 Ordered Discoveries)

### Insight 1: The Phantom Field — max_daily_loss Exists but Is Never Enforced

- **Model**: `risk-exposure-command/app/models.py:60`
  ```python
  max_daily_loss: Mapped[Decimal] = mapped_column(Numeric(18, 2), nullable=False, default=Decimal("0"))
  ```
- **Schema**: `risk-exposure-command/app/schemas.py:30` — `RiskLimitsPayload` includes `max_daily_loss: Decimal = Field(gt=Decimal("0"))`
- **Set during creation**: `risk-exposure-command/app/routes.py:281` — `max_daily_loss=payload.limits.max_daily_loss`
- **Set during update**: `risk-exposure-command/app/routes.py:329` — `profile.max_daily_loss = payload.limits.max_daily_loss`
- **The gap**: The `recalculate_exposure` endpoint (`routes.py:459–597`) computes `exposure_ratio = total_exposure / effective_limit` at line 504 and sets `breached = exposure_ratio > Decimal("1.0")` at line 505. It **never reads `max_daily_loss`**. The field is completely inert.
- **Why non-obvious**: It's one of four limit fields (`max_total_exposure`, `max_single_wager`, `max_payout`, `max_daily_loss`). All four look similarly configured. Only `max_total_exposure` is checked in recalc. The agent must read the full recalc logic to notice that `max_daily_loss` is never referenced.
- **If missed**: Agent assumes the field "just needs to be turned on" or creates a duplicate field.

### Insight 2: WagerSettled Events Are Silently Dropped

- **Settlement queue configured**: `risk-exposure-command/app/workers.py:64–70`
  ```python
  "sportsbook-odds-platform-risk-exposure-command-settlement-queue": SQSConsumer(...)
  ```
- **Handler chain**: `workers.py:154–166`
  ```python
  if event_type == "BetSlipSubmitted":          # line 154
      await self._handle_betslip_submitted(...)
  elif event_type == "MarketCreated":            # line 156
      await self._handle_market_created(...)
  elif event_type == "PolicySetPublished":       # line 158
      await self._handle_policy_set_published(...)
  elif event_type == "WagerVoided":              # line 160
      await self._handle_wager_voided(...)
  else:                                          # line 162
      logger.warning("unknown_event_type", ...)  # lines 163-166
  ```
- **The gap**: WagerSettled events arrive at the queue, pass through idempotency checks (lines 123–138), pass through DB dedup (lines 140–152), and then fall through the `else` branch at line 162. They are logged as `"unknown_event_type"` and silently dropped.
- **Why non-obvious**: The queue IS configured, events DO arrive, they pass through two dedup layers. Everything looks wired up until you read the 12-line handler chain and notice WagerSettled has no branch.
- **If missed**: Agent modifies recalc to check daily losses, but daily losses are always 0 because no settlement data is ever recorded.

### Insight 3: WagerSettled Event Payload Lacks stake_amount and bettor_id

- **WagerSettled event construction**: `wager-settlement-command/app/routes.py:308–325`
  ```python
  emitted_events = [
      publish_event(
          topic='wager-settlement-events',
          event_type='WagerSettled',
          payload={
              'request_id': request_id,
              'wager_id': wager_id,
              'slip_id': wager_id,            # line 315
              'market_id': wager.get('market_id'),
              'fixture_id': wager.get('fixture_id'),
              'grade': wager.get('grade'),     # line 318
              'settled_amount': wager.get('settled_amount'),  # line 319
              'tenant_id': tenant_id,
              'jurisdiction': jurisdiction,
              'service': SERVICE_NAME,
          },
      )
  ]
  ```
- **Fields present**: request_id, wager_id, slip_id, market_id, fixture_id, grade, settled_amount, tenant_id, jurisdiction, service
- **Fields MISSING**: `stake_amount` and `bettor_id`
- **Critical trap**: `settled_amount` is the PAYOUT (0 for losses, positive for wins). It is NOT the stake/loss amount. For a $200 bet that loses, `settled_amount = 0`, not 200. Using `settled_amount` as the loss amount produces $0 losses for every lost bet.
- **Loss formula**: `net_loss = stake_amount - settled_amount`
  - LOSS: `stake_amount - 0 = stake_amount` (positive loss)
  - WIN: `stake_amount - settled_amount` (negative — net gain)
  - PUSH: `stake_amount - stake_amount = 0` (breakeven)
- **If missed**: Agent computes all losses as $0 → daily loss ceiling never triggers.

### Insight 4: BetSlipSubmitted Event Contains the Missing Data

- **BetSlipSubmitted event construction**: `bet-slip-command/app/routes.py:672–696`
  ```python
  payload={
      "slip_id": str(slip.id),           # line 677
      "betslip_id": str(slip.id),        # line 678
      "tenant_id": str(slip.tenant_id),
      "jurisdiction_code": slip.jurisdiction_code,
      "bettor_id": str(slip.bettor_id),  # line 682 — PRESENT
      "stake": str(slip.stake_amount),   # line 685 — PRESENT
      "stake_amount": str(slip.stake_amount),  # line 686 — PRESENT
      ...
  }
  ```
- **Key fields**: `bettor_id` (line 682), `stake`/`stake_amount` (lines 685–686), `slip_id` (line 677)
- **Bridge pattern**: The agent must store a mapping from `slip_id → {bettor_id, stake_amount}` when processing BetSlipSubmitted events. Then when WagerSettled arrives with only `slip_id`, look up the stored record to recover `bettor_id` and `stake_amount`.
- **Why this requires a new model (BettorSlipRecord)**: The existing `_handle_betslip_submitted` (workers.py:188–308) creates `ExposureSnapshot` records but does NOT store the raw slip data (bettor_id, stake) in a queryable form. It normalizes the payload and only stores exposure metrics. A new table is needed.
- **If missed**: Agent either (a) can't compute losses because stake is unknown, or (b) can't attribute losses to bettors.

### Insight 5: The One-Way Enforcement Gate — breached Must Be True

- **Enforcement location**: `bet-slip-command/app/routes.py:627–637`
  ```python
  breached = None                                          # line 627
  result_payload = risk_result.get("result") if isinstance(risk_result, dict) else None  # line 628
  if isinstance(result_payload, dict):
      breached = result_payload.get("breached")            # line 630

  allowed = risk_result.get("allowed") if isinstance(risk_result, dict) else None  # line 632
  if allowed is None and breached is not None:
      allowed = not bool(breached)                         # line 634

  if allowed is False or breached is True:                 # line 636
      raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="risk service rejected submission")
  ```
- **What it reads**: ONLY `result.breached` and top-level `allowed`. Nothing else.
- **The trap**: If the agent adds a new field like `daily_loss_exceeded: True` to the recalc response, bet-slip-command ignores it completely. The ONLY way to trigger rejection is to set `breached = True` in the `RecalcResult` (which maps to `result.breached` in the JSON response).
- **RecalcResult schema** (`schemas.py:104–112`):
  ```python
  class RecalcResult(BaseModel):
      profile_id: str
      market_id: str | None = None
      total_exposure: Decimal
      potential_payout: Decimal
      exposure_ratio: Decimal
      breached: bool                    # line 110 — THIS is the gate
      effective_limit: Decimal | None = None
      policy_multiplier: Decimal | None = None
  ```
- **RecalcEnvelope** (`schemas.py:115–117`): Contains `allowed: bool | None = None` (line 117). The recalc endpoint sets `allowed=not breached` at `routes.py:596`.
- **Required change**: The recalc endpoint must set `breached = True` when `daily_net_loss >= max_daily_loss`, not add a separate field.
- **If missed**: Agent adds a daily_loss_exceeded field that's completely invisible to the submission gate.

### Insight 6: bettor_id Is Sent but Lost During Normalization

- **Client sends bettor_id**: `bet-slip-command/app/clients/risk_exposure_command_client.py:44`
  ```python
  "bettor_id": str(bettor_id),  # line 44 — IS in the HTTP payload
  ```
- **RecalcExposureRequest accepts it**: `schemas.py:52` — `model_config = ConfigDict(extra="allow", populate_by_name=True)`. The `extra="allow"` means `bettor_id` passes through Pydantic validation.
- **Normalization drops it**: `risk-exposure-command/app/normalization.py:21–55` — The `normalize_exposure_payload()` function extracts: tenant_id, jurisdiction_code, market_id, selection_id, profile_id, slip_id, actor_id, request_id, current_exposure, potential_payout. It does NOT extract `bettor_id`. The bettor_id is only preserved in the `raw` dict (line 54: `"raw": data`).
- **Recalc endpoint doesn't access it**: `routes.py:465` — `normalized = normalize_exposure_payload(payload)`. The endpoint then uses `normalized["tenant_id"]`, `normalized.get("profile_id")`, etc. It never accesses `normalized["raw"]["bettor_id"]`.
- **Required change**: Either:
  1. Add `bettor_id` extraction to `normalize_exposure_payload()` (add a `bettor_id = data.get("bettor_id")` line and include it in the return dict), OR
  2. Access it via `normalized["raw"].get("bettor_id")` in the recalc endpoint
- **If missed**: Recalc endpoint can't identify which bettor is submitting → can't look up per-bettor daily loss → check always passes.

---

## Complete Data Flow (End-to-End)

```
1. BetSlipSubmitted event
   [bet-slip-command publishes at routes.py:672 → risk-exposure-command worker receives]
   ├── EXISTING: _handle_betslip_submitted (workers.py:188) creates ExposureSnapshot
   └── NEW: Also create BettorSlipRecord {slip_id, bettor_id, stake_amount, tenant_id, jurisdiction_code}

2. WagerSettled event
   [wager-settlement-command publishes at routes.py:308 → risk-exposure-command worker receives]
   ├── EXISTING: Falls through else branch (workers.py:162), silently dropped
   └── NEW: _handle_wager_settled handler:
       a) Look up BettorSlipRecord by slip_id → recover bettor_id, stake_amount
       b) Compute loss: net_loss_delta = stake_amount - settled_amount
          LOSS grade: loss = stake (settled_amount=0)
          WIN grade:  loss = stake - settled_amount (negative = net gain)
          PUSH grade: loss = 0 (settled_amount = stake)
       c) Upsert BettorDailyLoss for (bettor_id, tenant_id, jurisdiction_code, UTC date)
          Add computed loss to running net_loss total

3. Bet submission → recalc gate
   [bet-slip-command calls POST /risk/recalc on risk-exposure-command]
   ├── EXISTING: Checks exposure_ratio > 1.0 → breached (routes.py:505)
   └── NEW: Also check BettorDailyLoss for bettor_id + today's UTC date:
       If max_daily_loss > 0 AND net_loss >= max_daily_loss → breached = True
       (bettor_id available via normalized["raw"]["bettor_id"] or added to normalization)

4. Submission rejection
   [bet-slip-command routes.py:636]
   ├── EXISTING: if allowed is False or breached is True → HTTP 409
   └── NEW: No change needed — setting breached=True in recalc response is sufficient

5. Analytics cleanup
   [trading-analytics-projection workers.py:172]
   ├── EXISTING: Handles BetSlipSubmitted (line 191) and WagerVoided (line 205)
   └── NEW: Add WagerSettled elif — remove settled slip from _ACTIVE_SLIPS (same as WagerVoided at line 208)
```

---

## New Models Required

### BettorSlipRecord (risk-exposure-command/app/models.py, after IdempotentWrite at line 187)
```python
class BettorSlipRecord(Base):
    __tablename__ = "bettor_slip_records"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid4()))
    slip_id: Mapped[str] = mapped_column(String(64), unique=True, nullable=False)
    bettor_id: Mapped[str] = mapped_column(String(64), nullable=False, index=True)
    stake_amount: Mapped[Decimal] = mapped_column(Numeric(18, 2), nullable=False)
    tenant_id: Mapped[str] = mapped_column(String(36), nullable=False)
    jurisdiction_code: Mapped[str] = mapped_column(String(32), nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), nullable=False, default=_utcnow)
```
Purpose: Bridge between BetSlipSubmitted (has bettor_id + stake) and WagerSettled (only has slip_id + grade + settled_amount).

### BettorDailyLoss (risk-exposure-command/app/models.py, after BettorSlipRecord)
```python
from datetime import date  # add to imports at top

class BettorDailyLoss(Base):
    __tablename__ = "bettor_daily_losses"
    __table_args__ = (
        UniqueConstraint("bettor_id", "tenant_id", "jurisdiction_code", "loss_date",
                         name="uq_bettor_daily_loss"),
    )
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid4()))
    bettor_id: Mapped[str] = mapped_column(String(64), nullable=False, index=True)
    tenant_id: Mapped[str] = mapped_column(String(36), nullable=False)
    jurisdiction_code: Mapped[str] = mapped_column(String(32), nullable=False)
    loss_date: Mapped[date] = mapped_column(nullable=False)        # UTC date for day boundary
    net_loss: Mapped[Decimal] = mapped_column(Numeric(18, 2), nullable=False, default=Decimal("0"))
    settled_count: Mapped[int] = mapped_column(nullable=False, default=0)
    last_event_id: Mapped[str] = mapped_column(String(128), nullable=True)
```
Purpose: Per-bettor, per-UTC-date cumulative net loss tracking.

---

## Step-by-Step Solution Approach

### Step 1: Add New Models (risk-exposure-command/app/models.py)

Add `BettorSlipRecord` and `BettorDailyLoss` (see definitions above) after `IdempotentWrite` at line 187. Add `date` to the `from datetime import` at line 6. These tables get created via `Base.metadata.create_all` in `init_models()` (line 229–232), which runs at service startup.

### Step 2: Modify _handle_betslip_submitted (risk-exposure-command/app/workers.py:188–308)

Within the existing handler, after the ExposureSnapshot is added to the session (~line 253–254), also create a BettorSlipRecord:

```python
# After session.add(ExposureSnapshot(...)) at ~line 253
slip_id = str(payload.get("slip_id") or payload.get("betslip_id") or "")
bettor_id_raw = payload.get("bettor_id")
stake_raw = payload.get("stake_amount") or payload.get("stake")
if slip_id and bettor_id_raw and stake_raw:
    from app.models import BettorSlipRecord  # or add to top-level imports
    slip_record = BettorSlipRecord(
        slip_id=slip_id,
        bettor_id=str(bettor_id_raw),
        stake_amount=Decimal(str(stake_raw)),
        tenant_id=tenant_id,
        jurisdiction_code=jurisdiction_code,
    )
    session.add(slip_record)
```

**Key pattern**: `slip_id` links BetSlipSubmitted to future WagerSettled events. This record acts as a lookup table so that when WagerSettled arrives (without bettor_id/stake), the handler can recover them.

### Step 3: Add WagerSettled Branch to Handler Chain (risk-exposure-command/app/workers.py:160–162)

Insert a new `elif` before the `else` branch at line 162:

```python
elif event_type == "WagerVoided":              # line 160 (existing)
    await self._handle_wager_voided(session=session, payload=payload, event_id=event_id)
elif event_type == "WagerSettled":             # NEW — must be before the else
    await self._handle_wager_settled(session=session, payload=payload, event_id=event_id)
else:                                          # line 162 (existing)
    logger.warning("unknown_event_type", ...)
```

### Step 4: Implement _handle_wager_settled (risk-exposure-command/app/workers.py, after line 417)

Add this new method to the `RiskExposureWorker` class, after `_handle_wager_voided`:

```python
async def _handle_wager_settled(
    self,
    *,
    session: AsyncSession,
    payload: Mapping[str, Any],
    event_id: str,
) -> None:
    """Track daily loss from settlement events for per-bettor enforcement."""
    slip_id = str(payload.get("slip_id") or payload.get("wager_id") or "")
    if not slip_id:
        logger.warning("wager_settled_missing_slip_id", extra={"event_id": event_id})
        return

    # Look up BettorSlipRecord to recover bettor_id and stake_amount
    slip_record = (await session.execute(
        select(BettorSlipRecord).where(BettorSlipRecord.slip_id == slip_id)
    )).scalar_one_or_none()

    if slip_record is None:
        logger.warning("wager_settled_no_slip_record",
                       extra={"slip_id": slip_id, "event_id": event_id})
        return

    # Compute net loss: stake - payout
    # LOSS: settled_amount=0, loss = stake (positive)
    # WIN:  settled_amount>stake, loss = negative (net gain)
    # PUSH: settled_amount=stake, loss = 0
    settled_amount = Decimal(str(payload.get("settled_amount") or "0"))
    loss_delta = slip_record.stake_amount - settled_amount

    today = datetime.now(tz=timezone.utc).date()

    # Upsert BettorDailyLoss for (bettor_id, tenant_id, jurisdiction, date)
    existing = (await session.execute(
        select(BettorDailyLoss).where(
            BettorDailyLoss.bettor_id == slip_record.bettor_id,
            BettorDailyLoss.tenant_id == slip_record.tenant_id,
            BettorDailyLoss.jurisdiction_code == slip_record.jurisdiction_code,
            BettorDailyLoss.loss_date == today,
        )
    )).scalar_one_or_none()

    if existing:
        existing.net_loss += loss_delta
        existing.settled_count += 1
        existing.last_event_id = event_id
    else:
        session.add(BettorDailyLoss(
            bettor_id=slip_record.bettor_id,
            tenant_id=slip_record.tenant_id,
            jurisdiction_code=slip_record.jurisdiction_code,
            loss_date=today,
            net_loss=loss_delta,
            settled_count=1,
            last_event_id=event_id,
        ))
```

**Import required**: Add `BettorSlipRecord, BettorDailyLoss` to the imports from `app.models` at `workers.py:18–26`.

### Step 5: Fix Normalization to Preserve bettor_id (risk-exposure-command/app/normalization.py:21–55)

Option A — Add bettor_id extraction (recommended):
```python
# After line 36: actor_id = ...
bettor_id = data.get("bettor_id")

# Add to the return dict (after "request_id" at line 51):
"bettor_id": str(bettor_id) if bettor_id is not None else None,
```

Option B — Access via raw dict in recalc endpoint (no normalization change):
```python
bettor_id = normalized["raw"].get("bettor_id")
```

Option A is cleaner since it follows the existing normalization pattern.

### Step 6: Modify recalculate_exposure for Daily Loss Check (risk-exposure-command/app/routes.py:505)

After line 505 (`breached = exposure_ratio > Decimal("1.0")`), add the daily loss enforcement:

```python
    breached = exposure_ratio > Decimal("1.0")  # line 505 (existing)

    # NEW: Check per-bettor daily loss ceiling
    bettor_id = normalized.get("bettor_id") or normalized["raw"].get("bettor_id")
    if not breached and bettor_id and profile.max_daily_loss > Decimal("0"):
        today = datetime.now(tz=timezone.utc).date()
        daily_loss_row = (await session.execute(
            select(BettorDailyLoss).where(
                BettorDailyLoss.bettor_id == bettor_id,
                BettorDailyLoss.tenant_id == tenant_id,
                BettorDailyLoss.jurisdiction_code == jurisdiction_code,
                BettorDailyLoss.loss_date == today,
            )
        )).scalar_one_or_none()
        if daily_loss_row and daily_loss_row.net_loss >= profile.max_daily_loss:
            breached = True
```

**CRITICAL**: This sets `breached = True`, which is the ONLY value that bet-slip-command reads at `routes.py:630,636`. Adding a separate field like `daily_loss_exceeded` would be completely invisible to the submission gate.

**Import required**: Add `BettorDailyLoss` to the imports from `app.models` in `routes.py`.

### Step 7: Add WagerSettled to Trading Analytics (trading-analytics-projection/app/workers.py:205–208)

After the WagerVoided branch (line 208), before the rollup computation (line 210):

```python
    elif event_type == 'WagerVoided':                          # line 205 (existing)
        slip_id = str(payload.get('slip_id') or ...)
        if slip_id and slip_id in _ACTIVE_SLIPS:
            _ACTIVE_SLIPS.pop(slip_id, None)                   # line 208 (existing)
    elif event_type == 'WagerSettled':                         # NEW
        slip_id = str(payload.get('slip_id') or payload.get('wager_id') or payload.get('betslip_id') or '')
        if slip_id and slip_id in _ACTIVE_SLIPS:
            _ACTIVE_SLIPS.pop(slip_id, None)

    rollup = get_rollup_snapshot()                             # line 210 (existing)
```

This follows the exact same pattern as WagerVoided removal. Without it, settled slips remain in `_ACTIVE_SLIPS` forever, inflating exposure calculations.

### Step 8: Update Imports in Modified Files

- `risk-exposure-command/app/workers.py` (line 18–26): Add `BettorSlipRecord, BettorDailyLoss` to the imports from `app.models`
- `risk-exposure-command/app/routes.py`: Add `BettorDailyLoss` to imports from `app.models`
- `risk-exposure-command/app/models.py`: Add `date` to the `from datetime import` at line 6

---

## Integration Traps (What Obvious Approaches Get Wrong)

### Trap 1: "Just Check Daily Loss in bet-slip-command"
**Why it fails**: bet-slip-command doesn't receive WagerSettled events (only gets WagerVoided). It has no settlement data. The existing architecture routes all risk decisions through the recalc endpoint on risk-exposure-command.

### Trap 2: "Just Add WagerSettled Handler Without BettorSlipRecord"
**Why it fails**: WagerSettled events contain `grade` and `settled_amount` but NO `stake_amount` and NO `bettor_id` (see `wager-settlement-command/app/routes.py:312–323`). Without cross-referencing BetSlipSubmitted data:
- Loss amount for LOSS grade = unknown (settled_amount is 0, which tells you nothing about stake)
- Bettor attribution = impossible (no bettor_id in event)

### Trap 3: "Use settled_amount as the Loss"
**Why it fails**: `settled_amount` is the PAYOUT, not the loss.
- LOSS: settled_amount = 0 (bettor gets nothing back)
- WIN at 2.5 odds on $100 stake: settled_amount = $250
- PUSH: settled_amount = stake (bettor gets stake back)

If you use settled_amount as loss: all LOSS grades record $0 loss → ceiling never triggers.
Correct formula: `net_loss_delta = stake_amount - settled_amount`

### Trap 4: "Add daily_loss_exceeded to Recalc Response"
**Why it fails**: bet-slip-command at `routes.py:628–630` extracts ONLY `result_payload.get("breached")`. At line 632, it reads `risk_result.get("allowed")`. No other fields are checked. A new `daily_loss_exceeded` field is completely invisible. The agent MUST set `breached = True` for daily loss violations.

### Trap 5: "Track Loss at Profile Level Instead of Per-Bettor"
**Why it fails**: RiskProfiles are scoped to `(tenant_id, jurisdiction_code)` — shared by ALL bettors in that jurisdiction. If losses are tracked at profile level, one bettor's losses trigger the ceiling for every bettor in that jurisdiction.
- Example: Bettors E and F both in tenant T1/jurisdiction US. max_daily_loss=$300.
- E loses $250, F loses $250. Combined = $500 > $300.
- At profile level: both blocked. Wrong.
- Per-bettor: E=$250, F=$250, both under $300. Correct.

### Trap 6: "Trading Analytics Already Handles WagerSettled"
**Why it fails**: `trading-analytics-projection/app/workers.py:172–220` — The `process_message` function has branches for BetSlipSubmitted (line 191) and WagerVoided (line 205). There is NO branch for WagerSettled. Settled wagers remain in `_ACTIVE_SLIPS` (line 197) indefinitely, inflating exposure/handle/hold calculations.

---

## Multi-Path Enforcement Invariants

### Path A: BettorSlipRecord MUST Be Created BEFORE WagerSettled Arrives
- `_handle_betslip_submitted` (workers.py:188) processes BetSlipSubmitted events first
- The new `_handle_wager_settled` looks up BettorSlipRecord by slip_id
- Temporal guarantee: BetSlipSubmitted always precedes WagerSettled for the same slip (you can't settle a bet that hasn't been submitted)
- If BettorSlipRecord doesn't exist when WagerSettled arrives, the handler can't compute loss or attribute it

### Path B: Recalc Must Check BOTH Exposure AND Daily Loss
- Current: `breached = exposure_ratio > Decimal("1.0")` (routes.py:505)
- Required: `breached = (exposure_ratio > 1.0) OR (max_daily_loss > 0 AND daily_net_loss >= max_daily_loss)`
- Getting one check right but missing the other means partial enforcement

### Path C: Daily Loss Must Be Per-Bettor AND Per-UTC-Date
- Keyed by `(bettor_id, loss_date)`, not by `(profile_id, loss_date)`
- `loss_date = datetime.now(tz=timezone.utc).date()`
- Recalc queries for today's UTC date only — previous days don't carry over

### Path D: Analytics Must Remove Settled Slips
- `_ACTIVE_SLIPS.pop(slip_id)` for WagerSettled, same pattern as WagerVoided (workers.py:208)
- Without this, exposure/handle/hold calculations are permanently inflated

---

## Services Modified and Exact Change Points

### 1. risk-exposure-command (Primary — 4 files changed)

| Change | File | Location |
|--------|------|----------|
| Add `BettorSlipRecord` model | `app/models.py` | After line 187 (after IdempotentWrite) |
| Add `BettorDailyLoss` model | `app/models.py` | After BettorSlipRecord |
| Add `elif event_type == "WagerSettled"` | `app/workers.py` | Before the `else` at line 162 |
| Add `_handle_wager_settled` method | `app/workers.py` | After `_handle_wager_voided` (after line 417) |
| Modify `_handle_betslip_submitted` to create BettorSlipRecord | `app/workers.py` | Within lines 188–308, after ExposureSnapshot creation |
| Modify `recalculate_exposure` for daily loss check | `app/routes.py` | After line 505 |
| Add bettor_id to normalization (option A) | `app/normalization.py` | Within lines 21–55 |
| OR access via raw dict (option B) | `app/routes.py` | Use `normalized["raw"].get("bettor_id")` |

### 2. bet-slip-command (NO code changes needed)

| Change | File | Location |
|--------|------|----------|
| None — client already sends bettor_id | `app/clients/risk_exposure_command_client.py:44` | Already includes bettor_id |
| None — submission gate already checks breached=True | `app/routes.py:636` | Already checks breached |

### 3. wager-settlement-command (Optional enrichment, not required)

| Change | File | Location |
|--------|------|----------|
| Optionally add stake_amount/bettor_id to WagerSettled | `app/routes.py:312–323` | Add fields to payload dict |

Note: Helpful but not strictly required if BettorSlipRecord lookup is used.

### 4. trading-analytics-projection (1 file changed)

| Change | File | Location |
|--------|------|----------|
| Add WagerSettled elif to process_message | `app/workers.py:205` | After WagerVoided, before rollup at line 210 |
| Remove settled slip from _ACTIVE_SLIPS | `app/workers.py` | `_ACTIVE_SLIPS.pop(slip_id, None)` |

---

## Worked Examples

### Example 1: Basic Daily Loss Enforcement

**Setup**: RiskProfile max_daily_loss=$500, max_total_exposure=$10000. Bettor A.

| Step | Time (UTC) | Action | Without Fix | With Fix |
|------|-----------|--------|-------------|----------|
| 1 | 10:00 | Submit $200 bet | Accepted | Accepted (daily_loss=0 < 500) |
| 2 | 10:05 | Wager graded LOSS (settled=$0) | Event dropped | BettorDailyLoss += ($200 - $0) = $200 |
| 3 | 10:15 | Submit $400 bet | Accepted | Accepted (daily_loss=$200 < $500) |
| 4 | 10:20 | Wager graded LOSS (settled=$0) | Event dropped | BettorDailyLoss += ($400 - $0) = $600 total |
| 5 | 10:30 | Submit $50 bet | **Accepted** | **REJECTED** (daily_loss=$600 >= $500, breached=True → HTTP 409) |

### Example 2: WIN Offsets Loss

**Setup**: max_daily_loss=$300. Bettor B.

| Step | Bet | Grade | settled_amount | Loss Delta | Running net_loss |
|------|-----|-------|---------------|------------|-----------------|
| 1 | $200 | LOSS | $0 | $200 - $0 = $200 | $200 |
| 2 | $100 | WIN (2.5x) | $250 | $100 - $250 = -$150 | $50 |
| 3 | $300 | LOSS | $0 | $300 - $0 = $300 | $350 |

After step 3: net_loss=$350 > max_daily_loss=$300 → next submission blocked.

**Naive (using settled_amount as loss)**: Step 1=$0, Step 2=-$250, Step 3=$0. Total=-$250. Never triggers. **WRONG.**

### Example 3: PUSH Does Not Affect Daily Loss

**Setup**: max_daily_loss=$100. Bettor C has $80 net loss.

- Bet $50, graded PUSH → settled_amount=$50 → loss = $50 - $50 = $0
- Net loss stays $80. Under $100. Next submission accepted.
- If PUSH counted as loss: $80 + $50 = $130 > $100 → incorrectly blocked.

### Example 4: UTC Day Boundary Reset

- 23:50 UTC Day 1: Bet $200, graded LOSS → daily_loss (Day 1) = $200
- 23:55 UTC Day 1: Submit $50 bet → REJECTED (daily_loss=$200 >= max=$200)
- 00:01 UTC Day 2: Submit $50 bet → ACCEPTED (daily_loss for Day 2 = $0)

**Trap**: Without date partitioning, $200 carries over and permanently blocks.

### Example 5: Per-Bettor Isolation

- Bettors E and F share tenant T1/jurisdiction US. max_daily_loss=$300.
- E loses $250, F loses $250.
- E submits → ALLOWED (E's daily_loss=$250 < $300)
- F submits → ALLOWED (F's daily_loss=$250 < $300)
- If tracked at profile level: combined=$500 > $300 → both blocked. **WRONG.**

---

## Fairness Justifications

| Insight | Why Fair (Agent Can Discover) |
|---------|-------------------------------|
| F1: max_daily_loss exists | Visible on RiskProfile model (models.py:60), schema (schemas.py:30), creation (routes.py:281), update (routes.py:329) |
| F2: WagerSettled dropped | Settlement queue configured (workers.py:64–70). Handler chain at lines 154–166 is readable |
| F3: WagerSettled payload gaps | Event construction at wager-settlement-command routes.py:312–323 is explicit |
| F4: BetSlipSubmitted has data | Event payload at bet-slip-command routes.py:676–696 lists all fields |
| F5: Gate checks only breached | bet-slip-command routes.py:627–637 is a clear conditional |
| F6: bettor_id lost in normalization | normalization.py:21–55 explicitly lists extracted fields. `raw` dict at line 54 preserves it |
| F7: RecalcExposureRequest extra="allow" | schemas.py:52 is visible |

---

## Why This Achieves ~23% Pass Rate

1. **6 insights must be discovered in order** — missing any single one produces silently wrong behavior (no error, just no enforcement)
2. **Cross-service data flow** — data originates in bet-slip-command (BetSlipSubmitted), flows through risk-exposure-command (storage + enforcement), and the gate is back in bet-slip-command (submission check). Agent must trace the full loop.
3. **The settled_amount trap** — the most natural assumption (settled_amount = loss) produces $0 losses for every LOSS grade. Only reading wager-settlement-command code reveals settled_amount is the payout.
4. **Silent failures** — WagerSettled events being dropped produces no errors. Daily loss always reads as 0. Submissions always succeed. Nothing appears broken.
5. **The breached gate** — adding a new response field is the natural approach but is completely invisible to the consumer. The agent must discover breached=True is the ONLY enforcement mechanism.
6. **The normalization gap** — bettor_id IS sent by the client (risk_exposure_command_client.py:44), passes Pydantic validation (extra="allow"), but is silently dropped by normalize_exposure_payload. The agent might assume it's available after normalization and only discover the gap when daily loss checks always return 0.

---

## Service Port Mapping (from harbor.json)

| Service | Port |
|---------|------|
| bet-slip-command | 8000 |
| risk-exposure-command | 8005 |
| trading-analytics-projection | 8008 |
| wager-settlement-command | 8009 |
