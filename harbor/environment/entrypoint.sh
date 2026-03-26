#!/usr/bin/env bash
set -uo pipefail

PYTHON_BIN="${PYTHON_BIN:-}"
if [[ -z "$PYTHON_BIN" ]]; then
  if command -v python3 >/dev/null 2>&1; then
    PYTHON_BIN=python3
  elif command -v python >/dev/null 2>&1; then
    PYTHON_BIN=python
  fi
fi
if [[ -z "$PYTHON_BIN" ]]; then
  echo 'ERROR: python interpreter not found (need python3 or python)' >&2
  exit 2
fi

# --- Start local postgres ---
echo 'Starting local PostgreSQL...'
mkdir -p /run/postgresql /var/lib/postgresql/data
chown -R postgres:postgres /run/postgresql /var/lib/postgresql/data
su postgres -c 'pg_ctlcluster $(pg_lsclusters -h | head -1 | awk "{print \$1, \$2}") start' || su postgres -c '/usr/lib/postgresql/*/bin/pg_ctl -D /var/lib/postgresql/data start -l /var/log/postgresql.log' || pg_ctlcluster $(pg_lsclusters -h | head -1 | awk '{print $1, $2}') start

# Wait for postgres to be ready
for i in $(seq 1 30); do
  pg_isready -h localhost -p 5432 && break
  sleep 1
done

# Create databases and roles
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE bet_slip_command OWNER platform;\"" || echo 'WARN: CREATE DATABASE bet_slip_command failed' >&2
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE bet_slip_query OWNER platform;\"" || echo 'WARN: CREATE DATABASE bet_slip_query failed' >&2
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE jurisdiction_policy_command OWNER platform;\"" || echo 'WARN: CREATE DATABASE jurisdiction_policy_command failed' >&2
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE market_odds_command OWNER platform;\"" || echo 'WARN: CREATE DATABASE market_odds_command failed' >&2
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE market_odds_projection OWNER platform;\"" || echo 'WARN: CREATE DATABASE market_odds_projection failed' >&2
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE risk_exposure_command OWNER platform;\"" || echo 'WARN: CREATE DATABASE risk_exposure_command failed' >&2
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE sportsbook_catalog_command OWNER platform;\"" || echo 'WARN: CREATE DATABASE sportsbook_catalog_command failed' >&2
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE sportsbook_catalog_query OWNER platform;\"" || echo 'WARN: CREATE DATABASE sportsbook_catalog_query failed' >&2
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE trading_analytics_projection OWNER platform;\"" || echo 'WARN: CREATE DATABASE trading_analytics_projection failed' >&2
su postgres -c "psql -c \"CREATE ROLE platform WITH LOGIN PASSWORD 'platform';\"" || echo 'WARN: CREATE ROLE platform failed' >&2
su postgres -c "psql -c \"CREATE DATABASE wager_settlement_command OWNER platform;\"" || echo 'WARN: CREATE DATABASE wager_settlement_command failed' >&2

# --- Start local redis ---
echo 'Starting local Redis...'
redis-server --daemonize yes --loglevel warning

# Wait for redis to be ready
for i in $(seq 1 15); do
  redis-cli ping && break
  sleep 1
done

# --- Start local LocalStack stub ---
echo 'Starting local LocalStack stub on :4566...'
cat > /tmp/localstack_stub.py <<'PY'
import json
from http.server import BaseHTTPRequestHandler, HTTPServer

_HEALTH = {
    'status': 'running',
    'services': {
        's3': 'running',
        'sqs': 'running',
        'sns': 'running',
        'dynamodb': 'running',
    },
}

class Handler(BaseHTTPRequestHandler):
    def _respond(self, status=200, body=b'{}', content_type='application/json'):
        self.send_response(status)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith('/_localstack/health'):
            self._respond(body=json.dumps(_HEALTH).encode('utf-8'))
            return
        self._respond()

    def do_POST(self):
        self._respond()

    def do_PUT(self):
        self._respond()

    def do_DELETE(self):
        self._respond()

    def log_message(self, fmt, *args):
        pass

HTTPServer(('0.0.0.0', 4566), Handler).serve_forever()
PY
"$PYTHON_BIN" /tmp/localstack_stub.py > /var/log/localstack.log 2>&1 &

# Wait for localstack to be ready
for i in $(seq 1 20); do
  curl -fsS http://localhost:4566/_localstack/health > /dev/null && break
  sleep 1
done

# --- Start local MCP server ---
echo 'Starting local MCP server on port 9090...'
if [[ -f /workspace/mcp-server/server.py ]]; then
  # Symlink /data -> mcp-data so MCP server finds its artifacts
  ln -sfn /workspace/mcp-data /data
  MCP_PORT=9090 "$PYTHON_BIN" /workspace/mcp-server/server.py > /var/log/mcp-server.log 2>&1 &
  # Wait for MCP server to be ready
  for i in $(seq 1 30); do
    "$PYTHON_BIN" -c "import socket; s=socket.create_connection(('localhost',9090),timeout=1); s.close()" && break
    sleep 1
  done
fi

echo 'Starting services...'

# Run migrations with per-service DATABASE_URL
migration_pids=()
migration_services=()
DATABASE_URL=postgresql://platform:platform@localhost:5432/bet_slip_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/bet-slip-command && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("bet-slip-command")
DATABASE_URL=postgresql://platform:platform@localhost:5432/bet_slip_query REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/bet-slip-query && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("bet-slip-query")
DATABASE_URL=postgresql://platform:platform@localhost:5432/jurisdiction_policy_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/jurisdiction-policy-command && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("jurisdiction-policy-command")
DATABASE_URL=postgresql://platform:platform@localhost:5432/market_odds_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/market-odds-command && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("market-odds-command")
DATABASE_URL=postgresql://platform:platform@localhost:5432/market_odds_projection REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/market-odds-projection && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("market-odds-projection")
DATABASE_URL=postgresql://platform:platform@localhost:5432/risk_exposure_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/risk-exposure-command && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("risk-exposure-command")
DATABASE_URL=postgresql://platform:platform@localhost:5432/sportsbook_catalog_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/sportsbook-catalog-command && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("sportsbook-catalog-command")
DATABASE_URL=postgresql://platform:platform@localhost:5432/sportsbook_catalog_query REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/sportsbook-catalog-query && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("sportsbook-catalog-query")
DATABASE_URL=postgresql://platform:platform@localhost:5432/trading_analytics_projection REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/trading-analytics-projection && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("trading-analytics-projection")
DATABASE_URL=postgresql://platform:platform@localhost:5432/wager_settlement_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 bash -c 'cd /workspace/wager-settlement-command && if [ -f alembic.ini ]; then alembic upgrade head; elif [ -d alembic ] && [ -f alembic/env.py ] && [ -d alembic/versions ] && ls alembic/versions/*.py >/dev/null 2>&1; then printf "%s\n%s\n%s\n" "[alembic]" "script_location = alembic" "sqlalchemy.url = ${DATABASE_URL}" > /tmp/alembic.ini; alembic -c /tmp/alembic.ini upgrade head; else echo "Skipping migrations: no runnable alembic config in $(pwd)"; fi' & migration_pids+=($!); migration_services+=("wager-settlement-command")

migration_failed=0
failed_migration_services=()
for idx in "${!migration_pids[@]}"; do
  pid="${migration_pids[$idx]}"
  svc="${migration_services[$idx]}"
  if ! wait "$pid"; then
    echo "ERROR: migration failed for service '$svc'" >&2
    migration_failed=1
    failed_migration_services+=("$svc")
  fi
done
if [[ "$migration_failed" -ne 0 ]]; then
  echo "ERROR: one or more service migrations failed; aborting startup." >&2
  if [[ "${#failed_migration_services[@]}" -gt 0 ]]; then
    echo "ERROR: failed migration services: ${failed_migration_services[*]}" >&2
  fi
  exit 1
fi
echo 'Migrations complete.'

# Start services
echo "Launching services..."
DATABASE_URL=postgresql://platform:platform@localhost:5432/bet_slip_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/bet-slip-command && uvicorn app.main:app --host 0.0.0.0 --port 8000 --reload' > /var/log/bet-slip-command.log 2>&1 &
DATABASE_URL=postgresql://platform:platform@localhost:5432/bet_slip_query REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/bet-slip-query && uvicorn app.main:app --host 0.0.0.0 --port 8001 --reload' > /var/log/bet-slip-query.log 2>&1 &
DATABASE_URL=postgresql://platform:platform@localhost:5432/jurisdiction_policy_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/jurisdiction-policy-command && uvicorn app.main:app --host 0.0.0.0 --port 8002 --reload' > /var/log/jurisdiction-policy-command.log 2>&1 &
DATABASE_URL=postgresql://platform:platform@localhost:5432/market_odds_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/market-odds-command && uvicorn app.main:app --host 0.0.0.0 --port 8003 --reload' > /var/log/market-odds-command.log 2>&1 &
DATABASE_URL=postgresql://platform:platform@localhost:5432/market_odds_projection REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/market-odds-projection && uvicorn app.main:app --host 0.0.0.0 --port 8004 --reload' > /var/log/market-odds-projection.log 2>&1 &
DATABASE_URL=postgresql://platform:platform@localhost:5432/risk_exposure_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/risk-exposure-command && uvicorn app.main:app --host 0.0.0.0 --port 8005 --reload' > /var/log/risk-exposure-command.log 2>&1 &
DATABASE_URL=postgresql://platform:platform@localhost:5432/sportsbook_catalog_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/sportsbook-catalog-command && uvicorn app.main:app --host 0.0.0.0 --port 8006 --reload' > /var/log/sportsbook-catalog-command.log 2>&1 &
DATABASE_URL=postgresql://platform:platform@localhost:5432/sportsbook_catalog_query REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/sportsbook-catalog-query && uvicorn app.main:app --host 0.0.0.0 --port 8007 --reload' > /var/log/sportsbook-catalog-query.log 2>&1 &
DATABASE_URL=postgresql://platform:platform@localhost:5432/trading_analytics_projection REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/trading-analytics-projection && uvicorn app.main:app --host 0.0.0.0 --port 8008 --reload' > /var/log/trading-analytics-projection.log 2>&1 &
DATABASE_URL=postgresql://platform:platform@localhost:5432/wager_settlement_command REDIS_URL=redis://localhost:6379/0 AWS_ENDPOINT_URL=http://localhost:4566 BET_SLIP_COMMAND_URL=http://localhost:8000 BET_SLIP_COMMAND_BASE_URL=http://localhost:8000 BET_SLIP_QUERY_URL=http://localhost:8001 BET_SLIP_QUERY_BASE_URL=http://localhost:8001 JURISDICTION_POLICY_COMMAND_URL=http://localhost:8002 JURISDICTION_POLICY_COMMAND_BASE_URL=http://localhost:8002 MARKET_ODDS_COMMAND_URL=http://localhost:8003 MARKET_ODDS_COMMAND_BASE_URL=http://localhost:8003 MARKET_ODDS_PROJECTION_URL=http://localhost:8004 MARKET_ODDS_PROJECTION_BASE_URL=http://localhost:8004 RISK_EXPOSURE_COMMAND_URL=http://localhost:8005 RISK_EXPOSURE_COMMAND_BASE_URL=http://localhost:8005 SPORTSBOOK_CATALOG_COMMAND_URL=http://localhost:8006 SPORTSBOOK_CATALOG_COMMAND_BASE_URL=http://localhost:8006 SPORTSBOOK_CATALOG_QUERY_URL=http://localhost:8007 SPORTSBOOK_CATALOG_QUERY_BASE_URL=http://localhost:8007 TRADING_ANALYTICS_PROJECTION_URL=http://localhost:8008 TRADING_ANALYTICS_PROJECTION_BASE_URL=http://localhost:8008 WAGER_SETTLEMENT_COMMAND_URL=http://localhost:8009 WAGER_SETTLEMENT_COMMAND_BASE_URL=http://localhost:8009 bash -c 'cd /workspace/wager-settlement-command && uvicorn app.main:app --host 0.0.0.0 --port 8009 --reload' > /var/log/wager-settlement-command.log 2>&1 &

echo "Waiting for services to start..."
sleep 5

# Verify each service started
if curl -sf http://localhost:8000/healthz > /dev/null; then echo '  ✓ bet-slip-command (:8000)'; else echo '  ✗ bet-slip-command (:8000) FAILED — log:' >&2; tail -5 /var/log/bet-slip-command.log >&2; fi
if curl -sf http://localhost:8001/healthz > /dev/null; then echo '  ✓ bet-slip-query (:8001)'; else echo '  ✗ bet-slip-query (:8001) FAILED — log:' >&2; tail -5 /var/log/bet-slip-query.log >&2; fi
if curl -sf http://localhost:8002/healthz > /dev/null; then echo '  ✓ jurisdiction-policy-command (:8002)'; else echo '  ✗ jurisdiction-policy-command (:8002) FAILED — log:' >&2; tail -5 /var/log/jurisdiction-policy-command.log >&2; fi
if curl -sf http://localhost:8003/healthz > /dev/null; then echo '  ✓ market-odds-command (:8003)'; else echo '  ✗ market-odds-command (:8003) FAILED — log:' >&2; tail -5 /var/log/market-odds-command.log >&2; fi
if curl -sf http://localhost:8004/healthz > /dev/null; then echo '  ✓ market-odds-projection (:8004)'; else echo '  ✗ market-odds-projection (:8004) FAILED — log:' >&2; tail -5 /var/log/market-odds-projection.log >&2; fi
if curl -sf http://localhost:8005/healthz > /dev/null; then echo '  ✓ risk-exposure-command (:8005)'; else echo '  ✗ risk-exposure-command (:8005) FAILED — log:' >&2; tail -5 /var/log/risk-exposure-command.log >&2; fi
if curl -sf http://localhost:8006/healthz > /dev/null; then echo '  ✓ sportsbook-catalog-command (:8006)'; else echo '  ✗ sportsbook-catalog-command (:8006) FAILED — log:' >&2; tail -5 /var/log/sportsbook-catalog-command.log >&2; fi
if curl -sf http://localhost:8007/healthz > /dev/null; then echo '  ✓ sportsbook-catalog-query (:8007)'; else echo '  ✗ sportsbook-catalog-query (:8007) FAILED — log:' >&2; tail -5 /var/log/sportsbook-catalog-query.log >&2; fi
if curl -sf http://localhost:8008/healthz > /dev/null; then echo '  ✓ trading-analytics-projection (:8008)'; else echo '  ✗ trading-analytics-projection (:8008) FAILED — log:' >&2; tail -5 /var/log/trading-analytics-projection.log >&2; fi
if curl -sf http://localhost:8009/healthz > /dev/null; then echo '  ✓ wager-settlement-command (:8009)'; else echo '  ✗ wager-settlement-command (:8009) FAILED — log:' >&2; tail -5 /var/log/wager-settlement-command.log >&2; fi

echo "Service startup complete."

# Keep container running
tail -f /var/log/*.log
