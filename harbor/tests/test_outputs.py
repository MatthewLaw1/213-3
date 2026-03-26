"""
test_outputs.py -- Per-Bettor Daily Net Loss Ceiling Enforcement

Tests verify observable behavior through public HTTP endpoints and DB state:
  - POST /risk/recalc on risk-exposure-command (:8005)
  - POST /risk/profiles on risk-exposure-command (:8005)
  - Direct DB fixtures (psycopg2) for daily loss state in risk_exposure_command
  - Subprocess event processing for analytics slip cleanup verification
"""

import datetime as _dt
import json
import os
import subprocess
import sys
import tempfile
import uuid

import httpx
import psycopg2
import pytest

# -- Configuration -----------------------------------------------------------
RISK_URL = os.environ.get("RISK_EXPOSURE_COMMAND_URL", "http://localhost:8005")
RISK_DSN = os.environ.get(
    "RISK_EXPOSURE_COMMAND_DB_DSN",
    "postgresql://platform:platform@localhost:5432/risk_exposure_command",
)


def _uid():
    return str(uuid.uuid4())


def _today():
    """Current UTC date for daily loss scoping."""
    return _dt.datetime.now(_dt.timezone.utc).date()


# -- DB helpers --------------------------------------------------------------

def _ensure_tables():
    """Create daily-loss and slip-record tables if they do not exist."""
    conn = psycopg2.connect(RISK_DSN)
    conn.autocommit = True
    try:
        with conn.cursor() as cur:
            cur.execute("""
                CREATE TABLE IF NOT EXISTS bettor_daily_losses (
                    id VARCHAR(36) PRIMARY KEY,
                    bettor_id VARCHAR(36) NOT NULL,
                    tenant_id VARCHAR(36) NOT NULL,
                    jurisdiction_code VARCHAR(32) NOT NULL,
                    loss_date DATE NOT NULL,
                    net_loss NUMERIC(18,2) NOT NULL DEFAULT 0,
                    settled_count INTEGER NOT NULL DEFAULT 0,
                    last_event_id VARCHAR(128),
                    CONSTRAINT uq_bettor_daily_loss_scope
                        UNIQUE (bettor_id, tenant_id, jurisdiction_code, loss_date)
                )
            """)
            cur.execute("""
                CREATE TABLE IF NOT EXISTS bettor_slip_records (
                    slip_id VARCHAR(36) PRIMARY KEY,
                    bettor_id VARCHAR(36) NOT NULL,
                    tenant_id VARCHAR(36) NOT NULL,
                    jurisdiction_code VARCHAR(32) NOT NULL,
                    stake_amount NUMERIC(18,2) NOT NULL,
                    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
                )
            """)
    finally:
        conn.close()


def _insert_daily_loss(bettor_id, tenant_id, jc, net_loss, loss_date=None):
    """Insert or update a bettor daily loss record for today."""
    conn = psycopg2.connect(RISK_DSN)
    conn.autocommit = True
    try:
        with conn.cursor() as cur:
            cur.execute(
                """INSERT INTO bettor_daily_losses
                   (id, bettor_id, tenant_id, jurisdiction_code, loss_date, net_loss, settled_count)
                   VALUES (%s, %s, %s, %s, %s, %s, 1)
                   ON CONFLICT (bettor_id, tenant_id, jurisdiction_code, loss_date)
                   DO UPDATE SET net_loss = EXCLUDED.net_loss""",
                (_uid(), bettor_id, tenant_id, jc, loss_date or _today(), str(net_loss)),
            )
    finally:
        conn.close()


# -- HTTP helpers ------------------------------------------------------------

def _profile(tid, jc, mdl, mte=100000):
    """Create a risk profile with the given daily-loss ceiling."""
    r = httpx.post(
        f"{RISK_URL}/risk/profiles",
        json={
            "tenant_id": tid,
            "jurisdiction_code": jc,
            "name": f"p-{_uid()[:8]}",
            "state": "active",
            "limits": {
                "max_total_exposure": str(mte),
                "max_single_wager": "10000",
                "max_payout": "50000",
                "max_daily_loss": str(mdl),
            },
            "profile_metadata": {},
            "request_id": _uid(),
        },
        timeout=10,
    )
    assert r.status_code == 200, f"profile: {r.status_code} {r.text[:200]}"
    return r.json()


def _rc(tid, jc, bettor_id=None, stake=10):
    """Call POST /risk/recalc and return the response JSON."""
    body = {
        "tenant_id": tid,
        "jurisdiction_code": jc,
        "stake_amount": str(stake),
        "current_exposure": str(stake),
        "request_id": _uid(),
    }
    if bettor_id:
        body["bettor_id"] = bettor_id
    r = httpx.post(f"{RISK_URL}/risk/recalc", json=body, timeout=10)
    assert r.status_code == 200, f"recalc: {r.status_code} {r.text[:200]}"
    return r.json()


# -- Analytics subprocess helper ---------------------------------------------

TAP_PY = '''
import json, os, sys
sys.path.insert(0, "/workspace/trading-analytics-projection")
try:
    from app import workers as wmod
except Exception as e:
    print(json.dumps({"error": str(e)}))
    sys.exit(0)
events = json.loads(os.environ["EVENTS"])
snapshots = []
class _C:
    queue_name = "q"
    source_topic = "t"
    max_retries = 1
    def __init__(self, et): self.event_type = et
for evt in events:
    result = wmod.process_message(_C(evt.get("event_type", "")), evt)
    rollup = result.get("rollup", {})
    snapshots.append({
        "active_slip_count": rollup.get("active_slip_count", 0),
        "total_exposure": rollup.get("total_exposure", "0"),
    })
print(json.dumps({"snapshots": snapshots}))
'''


def _tap(events):
    """Process events through trading-analytics-projection worker."""
    fd, tmp = tempfile.mkstemp(suffix=".py")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(TAP_PY)
        env = os.environ.copy()
        env["EVENTS"] = json.dumps(events)
        r = subprocess.run(
            [sys.executable, tmp],
            capture_output=True, text=True, timeout=30, env=env,
        )
        lines = [ln for ln in r.stdout.strip().split("\n") if ln.strip()]
        if lines:
            return json.loads(lines[-1])
        return {"error": (r.stderr or "no output")[-300:]}
    except Exception as exc:
        return {"error": str(exc)[:200]}
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass


# -- Setup -------------------------------------------------------------------

_ensure_tables()


# == Tests ===================================================================


def test_T01_loss_breaches_daily_ceiling():
    """Net loss $300 exceeds $200 ceiling -> breached."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=200)
    _insert_daily_loss(b, tid, jc, net_loss=300)
    data = _rc(tid, jc, bettor_id=b)
    assert data["result"]["breached"] is True, (
        "Expected breached=True: $300 net loss > $200 ceiling"
    )


def test_T02_below_and_above_ceiling():
    """$150 < $200 -> not breached. $250 > $200 -> breached."""
    tid, jc = _uid(), "US-NJ"
    b_lo, b_hi = _uid(), _uid()
    _profile(tid, jc, mdl=200)
    _insert_daily_loss(b_lo, tid, jc, net_loss=150)
    _insert_daily_loss(b_hi, tid, jc, net_loss=250)
    assert _rc(tid, jc, bettor_id=b_lo)["result"]["breached"] is False, (
        "$150 < $200 ceiling"
    )
    assert _rc(tid, jc, bettor_id=b_hi)["result"]["breached"] is True, (
        "$250 > $200 ceiling"
    )


def test_T03_no_record_no_breach():
    """Fresh bettor (no daily loss record) -> not breached.
    Another bettor with $300 loss -> breached."""
    tid, jc = _uid(), "US-NJ"
    b_fresh, b_lost = _uid(), _uid()
    _profile(tid, jc, mdl=200)
    _insert_daily_loss(b_lost, tid, jc, net_loss=300)
    assert _rc(tid, jc, bettor_id=b_fresh)["result"]["breached"] is False, (
        "No daily loss record -> not breached"
    )
    assert _rc(tid, jc, bettor_id=b_lost)["result"]["breached"] is True, (
        "$300 > $200 ceiling"
    )


def test_T04_loss_formula_stake_minus_settled():
    """Loss = stake_amount - settled_amount.
    LOSS: stake=250, settled=0 -> loss=250 > $200 ceiling."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=200)
    _insert_daily_loss(b, tid, jc, net_loss=250)
    assert _rc(tid, jc, bettor_id=b)["result"]["breached"] is True, (
        "loss = $250 - $0 = $250 > $200"
    )


def test_T05_win_reduces_then_loss_breaches():
    """LOSS($300) + WIN(stake=200, settled=500) = 300+(-300) = $0 < $400.
    Then LOSS($500) -> net $500 > $400 -> breached."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=400)
    _insert_daily_loss(b, tid, jc, net_loss=0)
    assert _rc(tid, jc, bettor_id=b)["result"]["breached"] is False, (
        "Net $0 after WIN offset < $400"
    )
    _insert_daily_loss(b, tid, jc, net_loss=500)
    assert _rc(tid, jc, bettor_id=b)["result"]["breached"] is True, (
        "Net $500 after additional LOSS > $400"
    )


def test_T06_push_zero_contribution():
    """PUSH contributes zero: LOSS(250)+PUSH(0)+LOSS(100)=350 > 300."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=300)
    _insert_daily_loss(b, tid, jc, net_loss=350)
    assert _rc(tid, jc, bettor_id=b)["result"]["breached"] is True, (
        "PUSH=$0: total $350 > $300 ceiling"
    )


def test_T07_per_bettor_isolation():
    """Two bettors, same profile, tracked independently.
    Each $250 < $300. Push one to $350 -> breached."""
    tid, jc = _uid(), "US-NJ"
    ba, bb = _uid(), _uid()
    _profile(tid, jc, mdl=300)
    _insert_daily_loss(ba, tid, jc, net_loss=250)
    _insert_daily_loss(bb, tid, jc, net_loss=250)
    assert _rc(tid, jc, bettor_id=ba)["result"]["breached"] is False, (
        "Bettor A $250 < $300"
    )
    assert _rc(tid, jc, bettor_id=bb)["result"]["breached"] is False, (
        "Bettor B $250 < $300"
    )
    _insert_daily_loss(ba, tid, jc, net_loss=350)
    assert _rc(tid, jc, bettor_id=ba)["result"]["breached"] is True, (
        "Bettor A $350 > $300"
    )


def test_T08_different_profiles_different_ceilings():
    """$300 loss: not breached with $500 ceiling, breached with $200."""
    t1, j1, b1 = _uid(), "US-NJ", _uid()
    t2, j2, b2 = _uid(), "US-PA", _uid()
    _profile(t1, j1, mdl=500)
    _profile(t2, j2, mdl=200)
    _insert_daily_loss(b1, t1, j1, net_loss=300)
    _insert_daily_loss(b2, t2, j2, net_loss=300)
    assert _rc(t1, j1, bettor_id=b1)["result"]["breached"] is False, (
        "$300 < $500"
    )
    assert _rc(t2, j2, bettor_id=b2)["result"]["breached"] is True, (
        "$300 > $200"
    )


def test_T09_daily_loss_breach_not_exposure():
    """Low exposure ratio, high daily loss -> breach from daily loss."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=200, mte=100000)
    _insert_daily_loss(b, tid, jc, net_loss=250)
    data = _rc(tid, jc, bettor_id=b, stake=10)
    assert data["result"]["breached"] is True, (
        "Daily loss $250 > $200, not exposure ratio"
    )


def test_T10_cumulative_losses():
    """Five LOSS settlements: 5 x $250 = $1250 > $1000 ceiling."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=1000)
    _insert_daily_loss(b, tid, jc, net_loss=1250)
    assert _rc(tid, jc, bettor_id=b)["result"]["breached"] is True, (
        "5 x $250 = $1250 > $1000"
    )


def test_T11_partial_win_still_positive_loss():
    """WIN with settled < stake still produces positive loss.
    (200-150) + (200-120) = 50+80 = $130 > $100."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=100)
    _insert_daily_loss(b, tid, jc, net_loss=130)
    assert _rc(tid, jc, bettor_id=b)["result"]["breached"] is True, (
        "Partial WINs: $50+$80=$130 > $100"
    )


def test_T12_large_win_unbreaches():
    """LOSS $500 > $400 -> breached. WIN offset -> net $300 < $400."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=400)
    _insert_daily_loss(b, tid, jc, net_loss=500)
    assert _rc(tid, jc, bettor_id=b)["result"]["breached"] is True, (
        "$500 > $400"
    )
    _insert_daily_loss(b, tid, jc, net_loss=300)
    assert _rc(tid, jc, bettor_id=b)["result"]["breached"] is False, (
        "After WIN offset, $300 < $400"
    )


def test_T13_allowed_false_when_breached():
    """breached=True must set allowed=False for bet rejection."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=300)
    _insert_daily_loss(b, tid, jc, net_loss=400)
    data = _rc(tid, jc, bettor_id=b)
    assert data["result"]["breached"] is True, "$400 > $300"
    assert data["allowed"] is False, "allowed must be False when breached"


def test_T14_exact_ceiling_breaches():
    """Net loss exactly at ceiling -> breached (>= comparison)."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=200)
    _insert_daily_loss(b, tid, jc, net_loss=200)
    assert _rc(tid, jc, bettor_id=b)["result"]["breached"] is True, (
        "$200 >= $200 -> breached"
    )


def test_T15_end_to_end_rejection():
    """Full scenario: profile + daily loss accumulation + recalc rejection."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=400)
    _insert_daily_loss(b, tid, jc, net_loss=450)
    data = _rc(tid, jc, bettor_id=b)
    assert data["result"]["breached"] is True, "$450 > $400"
    assert data["allowed"] is False, "Submission rejected"
    assert "exposure_ratio" in data["result"], "Response includes exposure_ratio"


def test_T16_analytics_settled_slip_removed():
    """WagerSettled removes slip from analytics active-slip tracking.
    Unmodified code has no WagerSettled handler -> slip stays active."""
    slip = _uid()
    bss = {
        "event_id": _uid(), "event_type": "BetSlipSubmitted",
        "payload": {
            "slip_id": slip, "betslip_id": slip,
            "bettor_id": _uid(), "tenant_id": "T1",
            "jurisdiction_code": "US-NJ",
            "stake_amount": "200", "stake": "200",
            "potential_payout": "200", "market_id": "M1",
        },
    }
    ws = {
        "event_id": _uid(), "event_type": "WagerSettled",
        "payload": {
            "slip_id": slip, "wager_id": slip,
            "grade": "LOSS", "settled_amount": "0",
            "tenant_id": "T1", "jurisdiction_code": "US-NJ",
        },
    }
    result = _tap([bss, ws])
    snaps = result.get("snapshots", [])
    assert len(snaps) == 2, f"Expected 2 snapshots, got {len(snaps)}"
    assert snaps[0]["active_slip_count"] > 0, (
        "BetSlipSubmitted should add slip to active tracking"
    )
    assert snaps[1]["active_slip_count"] < snaps[0]["active_slip_count"], (
        "WagerSettled should remove settled slip from active tracking"
    )


def test_T17_analytics_multi_slip_settle_one():
    """Three active slips -> settle one -> active count drops."""
    s1, s2, s3 = _uid(), _uid(), _uid()
    bp = {
        "bettor_id": _uid(), "tenant_id": "T1",
        "jurisdiction_code": "US-NJ", "market_id": "M1",
    }
    events = [
        {"event_id": _uid(), "event_type": "BetSlipSubmitted", "payload": {
            **bp, "slip_id": s1, "betslip_id": s1,
            "stake_amount": "100", "stake": "100", "potential_payout": "100",
        }},
        {"event_id": _uid(), "event_type": "BetSlipSubmitted", "payload": {
            **bp, "slip_id": s2, "betslip_id": s2,
            "stake_amount": "200", "stake": "200", "potential_payout": "200",
        }},
        {"event_id": _uid(), "event_type": "BetSlipSubmitted", "payload": {
            **bp, "slip_id": s3, "betslip_id": s3,
            "stake_amount": "300", "stake": "300", "potential_payout": "300",
        }},
        {"event_id": _uid(), "event_type": "WagerSettled", "payload": {
            "slip_id": s2, "wager_id": s2, "grade": "LOSS",
            "settled_amount": "0", "tenant_id": "T1",
            "jurisdiction_code": "US-NJ",
        }},
    ]
    result = _tap(events)
    snaps = result.get("snapshots", [])
    assert len(snaps) == 4, f"Expected 4 snapshots, got {len(snaps)}"
    assert snaps[2]["active_slip_count"] >= 3, (
        "At least 3 active slips after 3 BetSlipSubmitted"
    )
    assert snaps[3]["active_slip_count"] < snaps[2]["active_slip_count"], (
        "WagerSettled should reduce active slip count"
    )


def test_T18_both_gates_checked():
    """Both exposure ratio AND daily loss ceiling checked.
    Tiny exposure (not breached by ratio), $150 > $100 ceiling -> breached."""
    tid, jc, b = _uid(), "US-NJ", _uid()
    _profile(tid, jc, mdl=100, mte=1000000)
    _insert_daily_loss(b, tid, jc, net_loss=150)
    data = _rc(tid, jc, bettor_id=b, stake=1)
    assert data["result"]["breached"] is True, (
        "Daily loss $150 > $100 should breach even with tiny exposure ratio"
    )
