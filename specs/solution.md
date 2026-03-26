# Solution Spec: Per-Bettor Daily Net Loss Ceiling with Settlement-Driven Enforcement

## Overview

The `max_daily_loss` field already exists on `RiskProfile` (`risk-exposure-command/app/models.py:60`) and is fully wired through schemas, profile creation, and limit-update endpoints — but it is **never enforced anywhere**. The `/risk/recalc` endpoint (`routes.py:459`) only checks `total_exposure / effective_limit` for its `breached` flag. WagerSettled events arrive at the risk-exposure-command settlement queue but are silently dropped at the `else` branch (`workers.py:162-166`). The entire daily-loss enforcement pipeline is missing.

---

## Solution Sketch (Step-by-Step)

### Step 1: Create BettorDailyLoss and BettorSlipRecord models in risk-exposure-command

**File:** `risk-exposure-command/app/models.py` (after line 188, before engine configuration)

Add two new ORM models:

**BettorSlipRecord** — stores the mapping of `slip_id → {bettor_id, stake_amount, tenant_id, jurisdiction_code}` populated when BetSlipSubmitted events arrive. This is necessary because the WagerSettled event payload (constructed at `wager-settlement-command/app/routes.py:312-323`) does NOT contain `stake_amount` or `bettor_id`. It only has: `request_id`, `wager_id`, `slip_id`, `market_id`, `fixture_id`, `grade`, `settled_amount`, `tenant_id`, `jurisdiction`, `service`.

```python
class BettorSlipRecord(Base):
    __tablename__ = "bettor_slip_records"
    __table_args__ = (
        Index("ix_bettor_slip_records_bettor", "bettor_id"),
    )

    slip_id: Mapped[str] = mapped_column(String(36), primary_key=True)
    bettor_id: Mapped[str] = mapped_column(String(36), nullable=False)
    tenant_id: Mapped[str] = mapped_column(String(36), nullable=False)
    jurisdiction_code: Mapped[str] = mapped_column(String(32), nullable=False)
    stake_amount: Mapped[Decimal] = mapped_column(Numeric(18, 2), nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), nullable=False, default=_utcnow)
```

**BettorDailyLoss** — tracks per-bettor, per-UTC-date cumulative net losses. Net loss = `stake_amount - settled_amount` (positive for LOSS, negative for WIN, zero for PUSH).

```python
class BettorDailyLoss(Base):
    __tablename__ = "bettor_daily_losses"
    __table_args__ = (
        UniqueConstraint("bettor_id", "tenant_id", "jurisdiction_code", "loss_date", name="uq_bettor_daily_loss_scope"),
        Index("ix_bettor_daily_losses_bettor_date", "bettor_id", "loss_date"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid4()))
    bettor_id: Mapped[str] = mapped_column(String(36), nullable=False)
    tenant_id: Mapped[str] = mapped_column(String(36), nullable=False)
    jurisdiction_code: Mapped[str] = mapped_column(String(32), nullable=False)
    loss_date: Mapped[date] = mapped_column(Date, nullable=False)      # UTC date
    net_loss: Mapped[Decimal] = mapped_column(Numeric(18, 2), nullable=False, default=Decimal("0"))
    settled_count: Mapped[int] = mapped_column(nullable=False, default=0)
    last_event_id: Mapped[str] = mapped_column(String(128), nullable=True)
```

**Why both models are required:** The WagerSettled event is missing `stake_amount` and `bettor_id`. Without BettorSlipRecord, the WagerSettled handler cannot compute the loss (`stake - settled_amount`) or attribute it to a bettor. Without BettorDailyLoss, there is no storage for per-bettor, per-day cumulative losses for the recalc endpoint to query.

### Step 2: Modify `_handle_betslip_submitted` to store BettorSlipRecord

**File:** `risk-exposure-command/app/workers.py`, method `_handle_betslip_submitted` (line 188)

After the normalization at line 189, extract `bettor_id` and `stake_amount` from the raw payload (since `normalize_exposure_payload` does not extract `bettor_id`) and create a `BettorSlipRecord`:

```python
async def _handle_betslip_submitted(self, *, session: AsyncSession, payload: Mapping[str, Any]) -> None:
    normalized = normalize_exposure_payload(payload)
    # --- NEW: Store slip→bettor mapping for WagerSettled lookups ---
    slip_id = normalized.get("slip_id") or str(payload.get("slip_id") or payload.get("betslip_id") or "")
    bettor_id = str(payload.get("bettor_id") or "")
    raw_stake = payload.get("stake_amount") or payload.get("stake") or "0"
    if slip_id and bettor_id:
        existing_slip = await session.get(BettorSlipRecord, slip_id)
        if existing_slip is None:
            session.add(BettorSlipRecord(
                slip_id=slip_id,
                bettor_id=bettor_id,
                tenant_id=normalized["tenant_id"],
                jurisdiction_code=normalized["jurisdiction_code"],
                stake_amount=Decimal(str(raw_stake)),
            ))
    # --- END NEW ---
    # ... rest of existing handler continues unchanged from line 190 ...
```

**Data source:** The BetSlipSubmitted event payload (published at `bet-slip-command/app/routes.py:676-696`) includes `slip_id` (line 677), `bettor_id` (line 682), `stake_amount` (line 686), and `stake` (line 685). These arrive at risk-exposure-command's settlement queue as the raw payload.

### Step 3: Add `_handle_wager_settled` handler in workers.py process_event chain

**File:** `risk-exposure-command/app/workers.py`

**Where to insert:** In the process_event handler chain at lines 154-166, add a new `elif` branch before the `else` clause:

```python
# Line 160 (existing):
elif event_type == "WagerVoided":
    await self._handle_wager_voided(session=session, payload=payload, event_id=event_id)
# NEW BRANCH (insert after line 161):
elif event_type == "WagerSettled":
    await self._handle_wager_settled(session=session, payload=payload, event_id=event_id)
else:
    logger.warning(...)
```

**The new handler method** (add after `_handle_wager_voided`, e.g., after line ~417):

```python
async def _handle_wager_settled(
    self,
    *,
    session: AsyncSession,
    payload: Mapping[str, Any],
    event_id: str,
) -> None:
    slip_id = str(payload.get("slip_id") or payload.get("wager_id") or "")
    if not slip_id:
        logger.warning("wager_settled_no_slip_id", extra={"event_id": event_id})
        return

    # Look up BettorSlipRecord to recover bettor_id and stake_amount
    slip_record = await session.get(BettorSlipRecord, slip_id)
    if slip_record is None:
        logger.warning("wager_settled_no_slip_record", extra={"slip_id": slip_id, "event_id": event_id})
        return

    grade = str(payload.get("grade") or "").upper()
    settled_amount = Decimal(str(payload.get("settled_amount") or "0"))

    # Compute net loss for this settlement:
    # LOSS: bettor loses entire stake (settled_amount = 0) → loss = stake
    # WIN: bettor gets payout > stake → loss = stake - settled_amount (negative = net gain)
    # PUSH: bettor gets stake back → loss = stake - stake = 0
    if grade == "PUSH":
        loss = Decimal("0")
    else:
        loss = slip_record.stake_amount - settled_amount

    today_utc = datetime.now(tz=timezone.utc).date()

    # Upsert BettorDailyLoss for this bettor on today's UTC date
    daily_loss_stmt = select(BettorDailyLoss).where(
        BettorDailyLoss.bettor_id == slip_record.bettor_id,
        BettorDailyLoss.tenant_id == slip_record.tenant_id,
        BettorDailyLoss.jurisdiction_code == slip_record.jurisdiction_code,
        BettorDailyLoss.loss_date == today_utc,
    )
    daily_loss = (await session.execute(daily_loss_stmt)).scalar_one_or_none()

    if daily_loss is None:
        daily_loss = BettorDailyLoss(
            bettor_id=slip_record.bettor_id,
            tenant_id=slip_record.tenant_id,
            jurisdiction_code=slip_record.jurisdiction_code,
            loss_date=today_utc,
            net_loss=loss,
            settled_count=1,
            last_event_id=event_id,
        )
        session.add(daily_loss)
    else:
        daily_loss.net_loss += loss
        daily_loss.settled_count += 1
        daily_loss.last_event_id = event_id

    # Also create ExposureSnapshot for auditing
    normalized = normalize_exposure_payload(payload)
    profile = await self._resolve_profile_for_tenant(
        session, slip_record.tenant_id, slip_record.jurisdiction_code
    )
    if profile:
        session.add(ExposureSnapshot(
            profile_id=profile.id,
            market_id=normalized.get("market_id"),
            selection_id=normalized.get("selection_id"),
            total_exposure=loss,
            potential_payout=settled_amount,
            exposure_ratio=Decimal("0"),
            source="event_wager_settled",
            baseline_payload=dict(payload),
        ))
```

**Why this handler is needed:** Currently WagerSettled events arrive at the settlement queue (configured at `workers.py:64-70` with queue name `sportsbook-odds-platform-risk-exposure-command-settlement-queue`), pass through idempotency, and hit the `else` branch at line 162 where they are silently dropped with a warning log. Without this handler, daily losses are never recorded and enforcement never triggers.

**Loss computation formula:**
- `grade == "LOSS"`: `settled_amount` = 0 (payout is zero), loss = `stake_amount - 0` = `stake_amount` (full loss)
- `grade == "WIN"`: `settled_amount` = payout (positive), loss = `stake_amount - settled_amount` (negative = net gain)
- `grade == "PUSH"`: `settled_amount` = `stake_amount` (stake returned), loss = 0

### Step 4: Add `bettor_id` extraction to `normalize_exposure_payload`

**File:** `risk-exposure-command/app/normalization.py`, function `normalize_exposure_payload` (line 21)

Currently this function extracts 10 fields from the payload but does NOT extract `bettor_id`. The bet-slip-command client already sends `bettor_id` in the recalc payload (see `bet-slip-command/app/clients/risk_exposure_command_client.py:44`), but it gets dropped by normalization and is only accessible via `normalized["raw"]["bettor_id"]`.

**Add bettor_id extraction** (after line 35, the `actor_id` line):

```python
bettor_id = data.get("bettor_id") or data.get("bettor")
```

And add to the return dict (after line 50):

```python
"bettor_id": str(bettor_id) if bettor_id is not None else None,
```

**Why this matters:** Without this, `recalculate_exposure` cannot directly access `bettor_id` from the normalized dict. While `bettor_id` IS already sent by the client (`risk_exposure_command_client.py:44`), it is stripped during normalization. The recalc endpoint would have to dig into `normalized["raw"]` instead, which is fragile and inconsistent with the normalization pattern used for all other fields.

### Step 5: Modify `recalculate_exposure` to check daily loss against max_daily_loss

**File:** `risk-exposure-command/app/routes.py`, function `recalculate_exposure` (line 459)

Currently at line 505, `breached` is computed solely from exposure ratio:
```python
breached = exposure_ratio > Decimal("1.0")
```

**Add daily loss check** after line 505 (after existing exposure ratio check, before profile.version increment at line 507):

```python
# --- NEW: Daily loss ceiling enforcement ---
bettor_id = normalized.get("bettor_id") or normalized["raw"].get("bettor_id")
if not breached and bettor_id and profile.max_daily_loss > Decimal("0"):
    today_utc = datetime.now(tz=timezone.utc).date()
    daily_loss_stmt = select(BettorDailyLoss).where(
        BettorDailyLoss.bettor_id == str(bettor_id),
        BettorDailyLoss.tenant_id == tenant_id,
        BettorDailyLoss.jurisdiction_code == jurisdiction_code,
        BettorDailyLoss.loss_date == today_utc,
    )
    daily_loss_record = (await session.execute(daily_loss_stmt)).scalar_one_or_none()
    if daily_loss_record and daily_loss_record.net_loss >= profile.max_daily_loss:
        breached = True
# --- END NEW ---
```

**Why `breached = True` and not a separate field:** The bet-slip-command submission flow at `bet-slip-command/app/routes.py:627-637` ONLY checks `breached` (from `result.get("breached")` at line 630) and `allowed` (from the envelope at line 632). If `allowed is False or breached is True` (line 636), the submission is rejected with 409. Adding a separate field like `daily_loss_exceeded` would be silently ignored. The solution MUST set `breached = True` to trigger the existing gate.

The `allowed` field is automatically set to `not breached` at line 596 of the return statement:
```python
allowed=not breached,
```
So setting `breached = True` automatically makes `allowed = False`.

### Step 6: Verify bettor_id propagation (already wired — normalization is the gap)

**Verification of existing wiring:**

1. `bet-slip-command/app/routes.py:619` — `submit_slip` passes `bettor_id=slip.bettor_id` to `trigger_recalculation`
2. `bet-slip-command/app/clients/risk_exposure_command_client.py:44` — `trigger_recalculation` includes `"bettor_id": str(bettor_id)` in the POST payload to `/risk/recalc`
3. `risk-exposure-command/app/schemas.py:52` — `RecalcExposureRequest` has `extra="allow"`, so `bettor_id` passes through schema validation
4. **GAP:** `risk-exposure-command/app/normalization.py:21-55` — `normalize_exposure_payload` does NOT extract `bettor_id` from the payload. It only exists in `normalized["raw"]`.

**The fix in Step 4 above** closes this gap by adding `bettor_id` extraction to `normalize_exposure_payload`. No changes to the bet-slip-command client are needed since it already sends `bettor_id`.

### Step 7: Add WagerSettled branch to trading-analytics-projection `process_message`

**File:** `trading-analytics-projection/app/workers.py`, function `process_message` (line 172)

Currently the handler chain (lines 191-208) handles:
- `BetSlipSubmitted` (line 191): adds slip to `_ACTIVE_SLIPS` dict
- `WagerVoided` (line 205): removes slip from `_ACTIVE_SLIPS`
- No handler for `WagerSettled` — settled slips remain in `_ACTIVE_SLIPS` indefinitely, inflating exposure/handle/hold calculations

**Add WagerSettled branch** after the WagerVoided branch (after line 208):

```python
elif event_type == 'WagerSettled':
    slip_id = str(payload.get('slip_id') or payload.get('wager_id') or payload.get('betslip_id') or '')
    if slip_id and slip_id in _ACTIVE_SLIPS:
        _ACTIVE_SLIPS.pop(slip_id, None)

    # Track per-bettor daily losses for analytics
    bettor_id = str(payload.get('bettor_id') or '')
    grade = str(payload.get('grade') or '').upper()
    settled_amount = _as_decimal(payload.get('settled_amount', '0'))
    stake_amount = _as_decimal(payload.get('stake_amount', '0'))
    if bettor_id and grade:
        today_key = datetime.now(timezone.utc).strftime('%Y-%m-%d')
        loss = Decimal('0') if grade == 'PUSH' else (stake_amount - settled_amount)
        daily_key = f'{bettor_id}:{today_key}'
        _BETTOR_DAILY_LOSSES[daily_key] = _BETTOR_DAILY_LOSSES.get(daily_key, Decimal('0')) + loss
```

Also add at module level (near `_ACTIVE_SLIPS` and `_KNOWN_MARKETS` dicts):
```python
_BETTOR_DAILY_LOSSES: dict[str, Decimal] = {}
```

**Note on stake_amount availability:** The trading-analytics-projection consumes from `wager-settlement-events` topic. If the wager-settlement-command is modified to include `stake_amount` and `bettor_id` in the WagerSettled event (Step 8 below), these fields will be available. Alternatively, if only the risk-exposure-command gets the BettorSlipRecord lookup, the analytics projection can fall back to the slip data stored in `_ACTIVE_SLIPS` (which includes `stake_amount` from the BetSlipSubmitted event).

### Step 8: Optionally enrich WagerSettled event payload in wager-settlement-command

**File:** `wager-settlement-command/app/routes.py`, grade endpoint (line 281)

The current WagerSettled event payload (lines 312-323) is missing `stake_amount` and `bettor_id`. While risk-exposure-command can recover these from BettorSlipRecord (which is the primary mechanism), it's beneficial to also include them in the event for downstream consumers like trading-analytics-projection.

**Add to the event payload dict** (inside the payload at lines 312-323):

```python
'stake_amount': wager.get('stake_amount'),
'bettor_id': wager.get('bettor_id') or payload.get('bettor_id'),
```

**But note:** The `_upsert_wager` function (line 287-299) only merges the fields passed in the `payload` parameter: `grade`, `settled_amount`, `fixture_id`, `market_id`, `graded_at`. The `stake_amount` and `bettor_id` are NOT passed to `_upsert_wager`, so `wager.get('stake_amount')` will return None unless those fields were in a previous upsert. The agent must either:
1. Add `stake_amount` and `bettor_id` to the upsert payload, OR
2. Accept them from the grade request payload directly, OR
3. Rely on the BettorSlipRecord approach in risk-exposure-command (primary mechanism)

This enrichment is a nice-to-have but NOT strictly required — the BettorSlipRecord in risk-exposure-command is the authoritative lookup mechanism.

---

## Why Simpler Approaches Fail

### Approach 1: "Just add a daily loss check in bet-slip-command"
**Fails because:** bet-slip-command doesn't receive WagerSettled events (only WagerVoided), doesn't have settlement data, and doesn't track daily losses. The existing architecture routes risk decisions through `/risk/recalc`.

### Approach 2: "Just add WagerSettled handler without BettorSlipRecord"
**Fails because:** The WagerSettled event payload (see `wager-settlement-command/app/routes.py:312-323`) does NOT contain `stake_amount` or `bettor_id`. Without BettorSlipRecord to cross-reference BetSlipSubmitted data, the handler cannot:
- Compute losses (needs `stake_amount`; `settled_amount` alone gives wrong results — it's 0 for losses)
- Attribute losses to bettors (needs `bettor_id`; only `tenant_id` is available)

### Approach 3: "Add a separate `daily_loss_exceeded` field to recalc response"
**Fails because:** bet-slip-command's submission flow (`routes.py:627-637`) ONLY checks `breached` (line 630) and `allowed` (line 632). Any new field is completely ignored. The enforcement gate at line 636 reads: `if allowed is False or breached is True`. A new field not in this condition is invisible.

### Approach 4: "Use settled_amount as the loss for LOSS grades"
**Fails because:** `settled_amount` is the PAYOUT (0 for losses, positive for wins). For a $200 bet graded LOSS, `settled_amount = 0`, so using it as loss gives `$0` — daily ceiling never triggers. The correct formula is `loss = stake_amount - settled_amount`.

### Approach 5: "Track losses at the profile level (tenant+jurisdiction)"
**Fails because:** Multiple bettors can share the same tenant+jurisdiction risk profile. Profile-level tracking would aggregate all bettors' losses together, causing one bettor's losses to block all other bettors on the same profile. Daily loss ceiling is per-bettor, not per-profile.

### Approach 6: "Only modify risk-exposure-command without touching normalization"
**Fails because:** Even though `bettor_id` arrives in the POST body (sent by `risk_exposure_command_client.py:44`), `normalize_exposure_payload` (`normalization.py:21-55`) does not extract it. The recalc endpoint at `routes.py:465` calls normalization first, then uses the normalized dict. Without adding `bettor_id` to the normalization output, the recalc endpoint must access `normalized["raw"]["bettor_id"]` — which works but is fragile and inconsistent with the codebase pattern.

---

## Correct Architecture

```
bet-slip-command                      risk-exposure-command                    wager-settlement-command
┌──────────────────┐                 ┌──────────────────────────┐            ┌──────────────────────┐
│ POST /bet-slips/ │                 │                          │            │ POST /wagers/{id}/   │
│   {slip_id}/     │                 │ _handle_betslip_submitted│            │        grade         │
│    submit        │ ─────────┐      │  → creates              │            │  → publishes         │
│                  │          │      │    BettorSlipRecord      │            │    WagerSettled event│
│ Calls            │          │      │    {slip_id,bettor_id,   │            │    {grade,           │
│ /risk/recalc     │ ─────┐   │      │     stake_amount}        │            │     settled_amount,  │
│ with bettor_id   │      │   │      │                          │            │     slip_id, ...}    │
│                  │      │   │      │ _handle_wager_settled    │ ◄──────────│                      │
│ Checks           │      │   │      │  → looks up              │            └──────────────────────┘
│ breached/allowed │ ◄────┤   │      │    BettorSlipRecord      │
│ from recalc      │      │   │      │  → computes loss =       │
│ response         │      │   │      │    stake - settled_amount │
│                  │      │   │      │  → upserts               │
│ 409 if breached  │      │   │      │    BettorDailyLoss       │
└──────────────────┘      │   │      │                          │
                          │   │      │ recalculate_exposure     │
                          └───┼─────►│  → existing exposure     │
                              │      │    ratio check           │
                              │      │  → NEW: daily loss check │
                              │      │    if net_loss >=        │
                              │      │    max_daily_loss →      │
                              │      │    breached = True       │
                              │      └──────────────────────────┘
                              │
                      BetSlipSubmitted event
                              │
                              ▼
                    ┌──────────────────────────┐
                    │ trading-analytics-        │
                    │ projection                │
                    │                          │
                    │ BetSlipSubmitted →        │
                    │   _ACTIVE_SLIPS[add]      │
                    │                          │
                    │ WagerVoided →             │
                    │   _ACTIVE_SLIPS[remove]   │
                    │                          │
                    │ WagerSettled → (NEW)      │
                    │   _ACTIVE_SLIPS[remove]   │
                    │   _BETTOR_DAILY_LOSSES    │
                    │   [accumulate]            │
                    └──────────────────────────┘
```

---

## Key File Paths and Line Numbers (Verified Against Codebase)

| Component | File | Line | Description |
|-----------|------|------|-------------|
| max_daily_loss field | risk-exposure-command/app/models.py | 60 | `Numeric(18,2)`, default `Decimal("0")`, never enforced |
| RiskLimitsPayload.max_daily_loss | risk-exposure-command/app/schemas.py | 30 | `Decimal = Field(gt=Decimal("0"))` |
| Settlement queue config | risk-exposure-command/app/workers.py | 64-70 | Queue: `sportsbook-odds-platform-risk-exposure-command-settlement-queue` |
| Handler chain | risk-exposure-command/app/workers.py | 154-166 | BetSlipSubmitted, MarketCreated, PolicySetPublished, WagerVoided; else drops |
| Silent event drop | risk-exposure-command/app/workers.py | 162-166 | `else: logger.warning("unknown_event_type", ...)` |
| _handle_betslip_submitted | risk-exposure-command/app/workers.py | 188-309 | Normalizes, resolves profile, creates snapshot |
| _handle_wager_voided | risk-exposure-command/app/workers.py | 310-417 | Pattern to follow for _handle_wager_settled |
| normalize_exposure_payload | risk-exposure-command/app/normalization.py | 21-55 | Extracts 10 fields, MISSING bettor_id |
| RecalcExposureRequest | risk-exposure-command/app/schemas.py | 51-63 | `extra="allow"` — bettor_id passes through |
| recalculate_exposure | risk-exposure-command/app/routes.py | 459-597 | POST /risk/recalc |
| Exposure breach check | risk-exposure-command/app/routes.py | 505 | `breached = exposure_ratio > Decimal("1.0")` |
| RecalcResult.breached | risk-exposure-command/app/schemas.py | 110 | `breached: bool` — the enforcement field |
| RecalcEnvelope.allowed | risk-exposure-command/app/schemas.py | 117 | `allowed: bool \| None` — derived from breached |
| Client sends bettor_id | bet-slip-command/app/clients/risk_exposure_command_client.py | 44 | `"bettor_id": str(bettor_id)` |
| Client trigger_recalculation | bet-slip-command/app/clients/risk_exposure_command_client.py | 25-61 | Full method with all payload fields |
| submit_slip calls recalc | bet-slip-command/app/routes.py | 615-625 | Passes bettor_id at line 619 |
| Breach/allowed check | bet-slip-command/app/routes.py | 627-637 | Only reads `breached` and `allowed` |
| 409 rejection gate | bet-slip-command/app/routes.py | 636 | `if allowed is False or breached is True` |
| BetSlipSubmitted event | bet-slip-command/app/routes.py | 672-696 | Includes slip_id, bettor_id, stake_amount |
| WagerSettled event construction | wager-settlement-command/app/routes.py | 308-325 | Missing stake_amount and bettor_id |
| Grade endpoint | wager-settlement-command/app/routes.py | 281-336 | `POST /wagers/{wager_id}/grade` |
| process_message | trading-analytics-projection/app/workers.py | 172-220 | BetSlipSubmitted + WagerVoided only |
| _ACTIVE_SLIPS add | trading-analytics-projection/app/workers.py | 197-204 | BetSlipSubmitted handler |
| _ACTIVE_SLIPS remove | trading-analytics-projection/app/workers.py | 205-208 | WagerVoided handler only — no WagerSettled |

---

## Cross-Service Data Flow Summary

1. **Bet placement:** bet-slip-command `submit_slip` → publishes BetSlipSubmitted event with `bettor_id`, `stake_amount`, `slip_id`
2. **Slip record:** risk-exposure-command `_handle_betslip_submitted` → creates BettorSlipRecord from BetSlipSubmitted event
3. **Wager grading:** wager-settlement-command `grade` → publishes WagerSettled event with `grade`, `settled_amount`, `slip_id` (NO `bettor_id`/`stake_amount`)
4. **Settlement processing:** risk-exposure-command `_handle_wager_settled` → looks up BettorSlipRecord by `slip_id` → computes `loss = stake - settled_amount` → upserts BettorDailyLoss
5. **Next bet submission:** bet-slip-command `submit_slip` → calls `/risk/recalc` with `bettor_id` → risk-exposure-command queries BettorDailyLoss for today → if `net_loss >= max_daily_loss` → `breached = True` → bet-slip-command gets `breached=True, allowed=False` → returns 409

---

## Services Modified (4 total)

1. **risk-exposure-command** (primary): models.py (2 new models), workers.py (new handler + modify existing), routes.py (daily loss check), normalization.py (bettor_id extraction)
2. **bet-slip-command**: No code changes needed — client already sends bettor_id (line 44 of risk_exposure_command_client.py), submission flow already checks breached/allowed (lines 627-637)
3. **wager-settlement-command** (optional enrichment): routes.py — add stake_amount/bettor_id to WagerSettled event for downstream consumers
4. **trading-analytics-projection**: workers.py — add WagerSettled branch to remove settled slips from _ACTIVE_SLIPS and track daily losses
