FROM swe-bench/sportsbook-odds-platform-base:latest

# Ensure both python and python3 commands exist (runtime compatibility)
RUN if command -v python3 >/dev/null 2>&1 && ! command -v python >/dev/null 2>&1; then \
      ln -sf "$(command -v python3)" /usr/local/bin/python; \
    fi && \
    if command -v python >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then \
      ln -sf "$(command -v python)" /usr/local/bin/python3; \
    fi

# Entrypoint starts database + cache + all services on localhost
COPY entrypoint.sh /workspace/entrypoint.sh

# MCP server runs inside container on port 9090
COPY mcp-server/ /workspace/mcp-server/

# Initialize local postgres data directory
RUN mkdir -p /var/lib/postgresql/data /run/postgresql && \
    chown -R postgres:postgres /var/lib/postgresql/data /run/postgresql && \
    su postgres -c '/usr/lib/postgresql/*/bin/initdb -D /var/lib/postgresql/data'
