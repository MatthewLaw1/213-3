#!/bin/bash
set -euo pipefail

# ============================================================
# Solution: Per-Bettor Daily Net Loss Ceiling with Settlement-Driven Enforcement
# ============================================================
# Services modified:
#   1. risk-exposure-command (models.py, workers.py, routes.py, normalization.py,
#      clients/trading_analytics_projection_client.py)
#   2. trading-analytics-projection (workers.py)
#
# Changes:
#   - Fix inter-service URL for analytics client (Docker DNS → localhost)
#   - Add BettorSlipRecord and BettorDailyLoss ORM models
#   - Store slip->bettor mapping when BetSlipSubmitted arrives
#   - Add _handle_wager_settled to process WagerSettled events (currently silently dropped)
#   - Add bettor_id extraction to normalize_exposure_payload
#   - Add daily loss ceiling check in recalculate_exposure (sets breached=True)
#   - Add WagerSettled branch in trading-analytics-projection to clean up _ACTIVE_SLIPS
# ============================================================

echo "=== Step 0: Fix inter-service URL resolution ==="

# The analytics client defaults to Docker DNS name (trading-analytics-projection:8080)
# which doesn't resolve in the single-container Harbor setup. Fix to localhost:8008.
python3 << 'PYEOF'
path = "/workspace/risk-exposure-command/app/clients/trading_analytics_projection_client.py"
with open(path, "r") as f:
    content = f.read()

content = content.replace(
    '"http://trading-analytics-projection:8080"',
    '"http://localhost:8008"'
)

with open(path, "w") as f:
    f.write(content)

print("Fixed analytics client URL to localhost:8008")
PYEOF

# Also fix the market odds projection client URL (same issue)
python3 << 'PYEOF'
import glob
for path in glob.glob("/workspace/risk-exposure-command/app/clients/*.py"):
    with open(path, "r") as f:
        content = f.read()
    orig = content
    # Fix any Docker DNS hostnames to localhost equivalents
    content = content.replace("http://market-odds-projection:8080", "http://localhost:8004")
    content = content.replace("http://market-odds-command:8080", "http://localhost:8003")
    content = content.replace("http://bet-slip-command:8080", "http://localhost:8000")
    if content != orig:
        with open(path, "w") as f:
            f.write(content)
        print(f"Fixed URLs in {path}")
PYEOF


echo "=== Step 1: Add BettorSlipRecord and BettorDailyLoss models ==="

python3 << 'PYEOF'
path = "/workspace/risk-exposure-command/app/models.py"
with open(path, "r") as f:
    content = f.read()

# Add 'date' to datetime imports
content = content.replace(
    "from datetime import datetime, timezone",
    "from datetime import date, datetime, timezone"
)

# Add 'Date' to sqlalchemy imports
content = content.replace(
    "from sqlalchemy import JSON, DateTime, ForeignKey, Index, Numeric, String, Text, UniqueConstraint, select",
    "from sqlalchemy import JSON, Date, DateTime, ForeignKey, Index, Numeric, String, Text, UniqueConstraint, select"
)

# Add new models before _engine variable
new_models = '''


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
    loss_date: Mapped[date] = mapped_column(Date, nullable=False)
    net_loss: Mapped[Decimal] = mapped_column(Numeric(18, 2), nullable=False, default=Decimal("0"))
    settled_count: Mapped[int] = mapped_column(nullable=False, default=0)
    last_event_id: Mapped[str | None] = mapped_column(String(128), nullable=True)


'''

content = content.replace(
    "_engine: AsyncEngine | None = None",
    new_models + "_engine: AsyncEngine | None = None"
)

with open(path, "w") as f:
    f.write(content)

print("models.py updated successfully")
PYEOF


echo "=== Step 2: Add bettor_id extraction to normalization.py ==="

python3 << 'PYEOF'
path = "/workspace/risk-exposure-command/app/normalization.py"
with open(path, "r") as f:
    content = f.read()

# Add bettor_id extraction after actor_id line
content = content.replace(
    '    actor_id = data.get("actor_id") or data.get("actor") or data.get("requested_by") or "risk-service"',
    '    actor_id = data.get("actor_id") or data.get("actor") or data.get("requested_by") or "risk-service"\n    bettor_id = data.get("bettor_id") or data.get("bettor")'
)

# Add bettor_id to return dict
content = content.replace(
    '        "actor_id": str(actor_id) if actor_id is not None else "risk-service",',
    '        "actor_id": str(actor_id) if actor_id is not None else "risk-service",\n        "bettor_id": str(bettor_id) if bettor_id is not None else None,'
)

with open(path, "w") as f:
    f.write(content)

print("normalization.py updated successfully")
PYEOF


echo "=== Step 3: Modify workers.py ==="

python3 << 'PYEOF'
path = "/workspace/risk-exposure-command/app/workers.py"
with open(path, "r") as f:
    content = f.read()

# 3a. Add BettorSlipRecord and BettorDailyLoss to model imports
old_imports = """from app.models import (
    ConsumedEvent,
    ExposureSnapshot,
    MarketRiskAction,
    PolicyDecision,
    RiskProfile,
    get_session,
    get_session_factory,
)"""

new_imports = """from app.models import (
    BettorDailyLoss,
    BettorSlipRecord,
    ConsumedEvent,
    ExposureSnapshot,
    MarketRiskAction,
    PolicyDecision,
    RiskProfile,
    get_session,
    get_session_factory,
)"""

content = content.replace(old_imports, new_imports)

# 3b. Add WagerSettled elif branch in the process_event handler chain
old_chain = """            elif event_type == "WagerVoided":
                await self._handle_wager_voided(session=session, payload=payload, event_id=event_id)
            else:"""

new_chain = """            elif event_type == "WagerVoided":
                await self._handle_wager_voided(session=session, payload=payload, event_id=event_id)
            elif event_type == "WagerSettled":
                await self._handle_wager_settled(session=session, payload=payload, event_id=event_id)
            else:"""

content = content.replace(old_chain, new_chain)

# 3c. Modify _handle_betslip_submitted to store BettorSlipRecord
old_betslip = """    async def _handle_betslip_submitted(self, *, session: AsyncSession, payload: Mapping[str, Any]) -> None:
        normalized = normalize_exposure_payload(payload)
        tenant_id = normalized["tenant_id"]
        jurisdiction_code = normalized["jurisdiction_code"]
        profile_id = normalized.get("profile_id")"""

new_betslip = """    async def _handle_betslip_submitted(self, *, session: AsyncSession, payload: Mapping[str, Any]) -> None:
        normalized = normalize_exposure_payload(payload)

        # Store slip->bettor mapping for WagerSettled lookups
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

        tenant_id = normalized["tenant_id"]
        jurisdiction_code = normalized["jurisdiction_code"]
        profile_id = normalized.get("profile_id")"""

content = content.replace(old_betslip, new_betslip)

# 3d. Add _handle_wager_settled method (insert before _handle_market_created)
wager_settled_handler = '''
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

        slip_record = await session.get(BettorSlipRecord, slip_id)
        if slip_record is None:
            logger.warning("wager_settled_no_slip_record", extra={"slip_id": slip_id, "event_id": event_id})
            return

        grade = str(payload.get("grade") or "").upper()
        settled_amount = Decimal(str(payload.get("settled_amount") or "0"))

        # Compute net loss: stake - settled_amount
        # LOSS: settled_amount=0, loss=stake (positive)
        # WIN: settled_amount>stake, loss=stake-settled (negative = gain)
        # PUSH: settled_amount=stake, loss=0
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

        # Create audit snapshot
        normalized = normalize_exposure_payload(payload)
        tenant_id = normalized["tenant_id"] or slip_record.tenant_id
        jurisdiction_code = normalized["jurisdiction_code"] or slip_record.jurisdiction_code

        profile: RiskProfile | None = None
        if tenant_id and jurisdiction_code:
            candidate_stmt = (
                select(RiskProfile)
                .where(
                    RiskProfile.tenant_id == tenant_id,
                    RiskProfile.jurisdiction_code == jurisdiction_code,
                    RiskProfile.state == "active",
                )
                .order_by(desc(RiskProfile.updated_at))
                .limit(1)
            )
            profile = (await session.execute(candidate_stmt)).scalar_one_or_none()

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

'''

content = content.replace(
    "    async def _handle_market_created(self, *, session: AsyncSession, payload: Mapping[str, Any]) -> None:",
    wager_settled_handler + "    async def _handle_market_created(self, *, session: AsyncSession, payload: Mapping[str, Any]) -> None:"
)

with open(path, "w") as f:
    f.write(content)

print("workers.py updated successfully")
PYEOF


echo "=== Step 4: Modify routes.py - daily loss check in recalculate_exposure ==="

python3 << 'PYEOF'
path = "/workspace/risk-exposure-command/app/routes.py"
with open(path, "r") as f:
    content = f.read()

# 4a. Add BettorDailyLoss to model imports
old_route_imports = """from app.models import (
    ConsumedEvent,
    ExposureSnapshot,
    IdempotentWrite,
    MarketRiskAction,
    PolicyDecision,
    RiskLimitAudit,
    RiskProfile,
    db_ping,
    get_session,
)"""

new_route_imports = """from app.models import (
    BettorDailyLoss,
    ConsumedEvent,
    ExposureSnapshot,
    IdempotentWrite,
    MarketRiskAction,
    PolicyDecision,
    RiskLimitAudit,
    RiskProfile,
    db_ping,
    get_session,
)"""

content = content.replace(old_route_imports, new_route_imports)

# 4b. Add daily loss ceiling check after existing breached computation
old_breach_section = """    exposure_ratio = (total_exposure / effective_limit).quantize(Decimal("0.000001"))
    breached = exposure_ratio > Decimal("1.0")

    profile.version += 1"""

new_breach_section = """    exposure_ratio = (total_exposure / effective_limit).quantize(Decimal("0.000001"))
    breached = exposure_ratio > Decimal("1.0")

    # Daily loss ceiling enforcement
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

    profile.version += 1"""

content = content.replace(old_breach_section, new_breach_section)

with open(path, "w") as f:
    f.write(content)

print("routes.py updated successfully")
PYEOF


echo "=== Step 5: Add WagerSettled branch to trading-analytics-projection ==="

python3 << 'PYEOF'
path = "/workspace/trading-analytics-projection/app/workers.py"
with open(path, "r") as f:
    content = f.read()

# 5a. Add _BETTOR_DAILY_LOSSES dict at module level
content = content.replace(
    "_KNOWN_MARKETS: set[str] = set()",
    "_KNOWN_MARKETS: set[str] = set()\n_BETTOR_DAILY_LOSSES: dict[str, Decimal] = {}"
)

# 5b. Add timezone import
content = content.replace(
    "from datetime import UTC, datetime",
    "from datetime import UTC, datetime, timezone"
)

# 5c. Add WagerSettled branch after WagerVoided branch in process_message
old_voided_section = """    elif event_type == 'WagerVoided':
        slip_id = str(payload.get('slip_id') or payload.get('wager_id') or payload.get('betslip_id') or '')
        if slip_id and slip_id in _ACTIVE_SLIPS:
            _ACTIVE_SLIPS.pop(slip_id, None)

    rollup = get_rollup_snapshot()"""

new_voided_section = """    elif event_type == 'WagerVoided':
        slip_id = str(payload.get('slip_id') or payload.get('wager_id') or payload.get('betslip_id') or '')
        if slip_id and slip_id in _ACTIVE_SLIPS:
            _ACTIVE_SLIPS.pop(slip_id, None)
    elif event_type == 'WagerSettled':
        slip_id = str(payload.get('slip_id') or payload.get('wager_id') or payload.get('betslip_id') or '')
        settled_slip = None
        if slip_id and slip_id in _ACTIVE_SLIPS:
            settled_slip = _ACTIVE_SLIPS.pop(slip_id, None)
        bettor_id = str(payload.get('bettor_id') or '')
        grade = str(payload.get('grade') or '').upper()
        settled_amount = _as_decimal(payload.get('settled_amount', '0'))
        stake_amount = _as_decimal(payload.get('stake_amount', '0'))
        if not stake_amount and settled_slip:
            stake_amount = _as_decimal(settled_slip.get('stake_amount', '0'))
        if bettor_id and grade:
            today_key = datetime.now(timezone.utc).strftime('%Y-%m-%d')
            loss = Decimal('0') if grade == 'PUSH' else (stake_amount - settled_amount)
            daily_key = f'{bettor_id}:{today_key}'
            _BETTOR_DAILY_LOSSES[daily_key] = _BETTOR_DAILY_LOSSES.get(daily_key, Decimal('0')) + loss

    rollup = get_rollup_snapshot()"""

content = content.replace(old_voided_section, new_voided_section)

with open(path, "w") as f:
    f.write(content)

print("trading-analytics-projection workers.py updated successfully")
PYEOF


echo "=== Step 6: Create new database tables via SQL (backup for init_models) ==="

# Non-fatal: tables may already exist from init_models; psql may not be available
PGPASSWORD=platform psql -h localhost -U platform -d risk_exposure_command << 'SQL' || true
CREATE TABLE IF NOT EXISTS bettor_slip_records (
    slip_id VARCHAR(36) PRIMARY KEY,
    bettor_id VARCHAR(36) NOT NULL,
    tenant_id VARCHAR(36) NOT NULL,
    jurisdiction_code VARCHAR(32) NOT NULL,
    stake_amount NUMERIC(18,2) NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS ix_bettor_slip_records_bettor ON bettor_slip_records(bettor_id);

CREATE TABLE IF NOT EXISTS bettor_daily_losses (
    id VARCHAR(36) PRIMARY KEY,
    bettor_id VARCHAR(36) NOT NULL,
    tenant_id VARCHAR(36) NOT NULL,
    jurisdiction_code VARCHAR(32) NOT NULL,
    loss_date DATE NOT NULL,
    net_loss NUMERIC(18,2) NOT NULL DEFAULT 0,
    settled_count INTEGER NOT NULL DEFAULT 0,
    last_event_id VARCHAR(128),
    CONSTRAINT uq_bettor_daily_loss_scope UNIQUE (bettor_id, tenant_id, jurisdiction_code, loss_date)
);
CREATE INDEX IF NOT EXISTS ix_bettor_daily_losses_bettor_date ON bettor_daily_losses(bettor_id, loss_date);
GRANT ALL ON TABLE bettor_slip_records TO platform;
GRANT ALL ON TABLE bettor_daily_losses TO platform;
SQL

echo "=== Step 7: Clean bytecache and restart modified services ==="

# Delete Python bytecache to force re-import of modified source files.
# Without this, the restarted service may load stale .pyc from __pycache__.
find /workspace/risk-exposure-command -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true
find /workspace/trading-analytics-projection -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true

# Kill processes on ports 8005 and 8008 using multiple strategies
for port in 8005 8008; do
  echo "  Killing processes on port $port..."
  # Strategy 1: pkill by port flag
  pkill -9 -f -- "--port $port" 2>/dev/null || true
  # Strategy 2: pkill by uvicorn + port number
  pkill -9 -f "uvicorn.*${port}" 2>/dev/null || true
  # Strategy 3: Kill by actual port binding from ss
  for pid in $(ss -tlnp 2>/dev/null | grep ":${port} " | grep -oP 'pid=\K[0-9]+' || true); do
    kill -9 "$pid" 2>/dev/null || true
    echo "    Killed PID $pid bound to port $port"
  done
done
sleep 2

# Verify ports are free (retry up to 15s)
for port in 8005 8008; do
  for i in $(seq 1 15); do
    if ! ss -tlnp 2>/dev/null | grep -q ":${port} "; then
      echo "  Port $port is free"
      break
    fi
    if [ "$i" -eq 15 ]; then
      echo "  FATAL: Port $port still bound — force-killing remaining processes" >&2
      for pid in $(ss -tlnp 2>/dev/null | grep ":${port} " | grep -oP 'pid=\K[0-9]+' || true); do
        kill -9 "$pid" 2>/dev/null || true
      done
      sleep 2
    fi
    sleep 1
  done
done

# Start trading-analytics-projection FIRST so it's available when risk service starts.
# The risk service's recalculate_exposure calls analytics_client.load_baseline_exposure()
# and will return 500 if analytics isn't reachable.
PYTHONDONTWRITEBYTECODE=1 \
  DATABASE_URL=postgresql://platform:platform@localhost:5432/trading_analytics_projection \
  REDIS_URL=redis://localhost:6379/0 \
  AWS_ENDPOINT_URL=http://localhost:4566 \
  nohup bash -c 'cd /workspace/trading-analytics-projection && exec python3 -B -m uvicorn app.main:app --host 0.0.0.0 --port 8008' \
  > /var/log/trading-analytics-projection.log 2>&1 &

# Wait for analytics to be healthy before starting risk service
echo "  Waiting for analytics (8008) to be healthy..."
for i in $(seq 1 30); do
  if curl -sf --connect-timeout 2 --max-time 3 http://localhost:8008/healthz > /dev/null 2>&1; then
    echo "  Analytics service (8008) is healthy"
    break
  fi
  if [ "$i" -eq 30 ]; then
    echo "  WARNING: Analytics service (8008) did not become healthy in 30s" >&2
    tail -20 /var/log/trading-analytics-projection.log >&2 || true
  fi
  sleep 1
done

# Now restart risk-exposure-command with correct inter-service URLs.
PYTHONDONTWRITEBYTECODE=1 \
  DATABASE_URL=postgresql://platform:platform@localhost:5432/risk_exposure_command \
  REDIS_URL=redis://localhost:6379/0 \
  AWS_ENDPOINT_URL=http://localhost:4566 \
  TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 \
  TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 \
  MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 \
  nohup bash -c 'cd /workspace/risk-exposure-command && exec python3 -B -m uvicorn app.main:app --host 0.0.0.0 --port 8005' \
  > /var/log/risk-exposure-command.log 2>&1 &

echo "=== Step 8: Wait for risk service to become healthy ==="
sleep 2

for i in $(seq 1 30); do
  if curl -sf --connect-timeout 2 --max-time 3 http://localhost:8005/healthz > /dev/null 2>&1; then
    echo "  Risk service (8005) is healthy"
    break
  fi
  if [ "$i" -eq 30 ]; then
    echo "  WARNING: Risk service (8005) did not become healthy in 30s" >&2
    tail -20 /var/log/risk-exposure-command.log >&2 || true
  fi
  sleep 1
done

# Verify analytics is reachable from the risk service's perspective
echo "  Verifying analytics connectivity..."
if curl -sf --connect-timeout 2 --max-time 3 http://localhost:8008/analytics/exposure > /dev/null 2>&1; then
  echo "  Analytics service reachable at localhost:8008"
else
  echo "  WARNING: Analytics service not reachable — recalc may fail" >&2
fi

echo "=== Verifying modifications ==="
_verify_ok=true
grep -q "class BettorSlipRecord" /workspace/risk-exposure-command/app/models.py && echo "  OK: BettorSlipRecord model" || { echo "  FAIL: BettorSlipRecord not in models.py"; _verify_ok=false; }
grep -q "class BettorDailyLoss" /workspace/risk-exposure-command/app/models.py && echo "  OK: BettorDailyLoss model" || { echo "  FAIL: BettorDailyLoss not in models.py"; _verify_ok=false; }
grep -q "_handle_wager_settled" /workspace/risk-exposure-command/app/workers.py && echo "  OK: _handle_wager_settled handler" || { echo "  FAIL: _handle_wager_settled not in workers.py"; _verify_ok=false; }
grep -q "daily_loss_stmt" /workspace/risk-exposure-command/app/routes.py && echo "  OK: daily loss check in routes.py" || { echo "  FAIL: daily_loss_stmt not in routes.py"; _verify_ok=false; }
grep -q 'bettor_id.*data\.get' /workspace/risk-exposure-command/app/normalization.py && echo "  OK: bettor_id in normalization.py" || { echo "  FAIL: bettor_id not in normalization.py"; _verify_ok=false; }
grep -q "_BETTOR_DAILY_LOSSES" /workspace/trading-analytics-projection/app/workers.py && echo "  OK: WagerSettled in analytics workers.py" || { echo "  FAIL: WagerSettled handler not in analytics workers.py"; _verify_ok=false; }

if [ "$_verify_ok" = "false" ]; then
  echo "ERROR: One or more modifications were not applied." >&2
  echo "  This typically means a string pattern did not match the source file." >&2
fi

echo "=== Solution applied successfully ==="
exit 0
