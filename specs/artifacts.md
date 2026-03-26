# Artifacts Spec — Per-Bettor Daily Net Loss Ceiling (213-3)

## Signal Distribution Strategy

Signal about daily loss enforcement is spread across **5 distinct artifact locations** with varying relevance levels. No single artifact reveals the engineering answer. All signal uses **business/operations language** — never referencing specific handlers, event type gaps, or code locations.

| Artifact | Type | Signal Strength | What It Hints |
|----------|------|----------------|---------------|
| Ticket SBK-068 | Linear ticket | Weak | Daily loss caps exist in profile config, questions enforcement |
| Ticket SBK-069 | Linear ticket | Medium | Analytics exposure doesn't reflect settlements |
| Ticket SBK-070 | Linear ticket | Medium | Bettor complaint about losses exceeding configured limit |
| Slack THREAD-0025 | Thread in C0006 | Medium | Engineer casually asks "did we ever hook up max_daily_loss?" |
| Slack DM D00000011 | DM (risk+settlement) | Weak | Settlement events landing in risk queue but not being used |
| Slack MSG-000743 | Standalone message | Weak | Confirms WagerSettled events flowing to topic |
| dynamic_config.json | Config | Weak | max_daily_loss configured as default profile limit |

**Noise ratio**: 7 noise tickets + 14 noise messages + 1 noise DM = ~22 noise items vs ~7 signal items across 5 locations. Approximately 24% signal by count, but signal items are embedded within routine operational context that makes them blend with noise.

---

## 1. Linear Ticket Operations

### Operation: `add` to `linear/tickets.json`

#### Noise Tickets (7)

```json
{
  "id": "LIN-2060",
  "identifier": "SBK-061",
  "title": "Deploy odds-command latency monitoring dashboard",
  "description": "Trading desk requested a Grafana dashboard showing p50/p95/p99 latency for the market-odds-command /odds/line endpoint. Pull Datadog APM traces and build panels for the last 7 days. Include breakdown by tenant and fixture type.",
  "team_id": "TEAM-01",
  "project_id": "PROJ-01",
  "service": "market-odds-command",
  "priority": 2,
  "severity": "sev-3",
  "state": "done",
  "created_at": "2026-03-18T09:15:00Z",
  "updated_at": "2026-03-18T16:40:00Z"
}
```

```json
{
  "id": "LIN-2061",
  "identifier": "SBK-062",
  "title": "Investigate catalog sync delay during peak events",
  "description": "Sportsbook catalog ingestion lagged by 45 seconds during last Saturday's Premier League matchday. The catalog-command SQS consumer fell behind when 12 fixtures started simultaneously. Need to evaluate increasing consumer concurrency or batch size.",
  "team_id": "TEAM-03",
  "project_id": "PROJ-05",
  "service": "sportsbook-catalog-command",
  "priority": 3,
  "severity": "sev-3",
  "state": "in_progress",
  "created_at": "2026-03-18T10:20:00Z",
  "updated_at": "2026-03-20T14:15:00Z"
}
```

```json
{
  "id": "LIN-2062",
  "identifier": "SBK-063",
  "title": "Upgrade bet-slip-query pagination for large result sets",
  "description": "The /bet-slips/history endpoint times out for bettors with 5000+ slips. Switching from offset pagination to keyset pagination using (created_at, id) cursor. PR in review.",
  "team_id": "TEAM-01",
  "project_id": "PROJ-01",
  "service": "bet-slip-query",
  "priority": 4,
  "severity": "sev-3",
  "state": "in_review",
  "created_at": "2026-03-17T11:30:00Z",
  "updated_at": "2026-03-20T09:45:00Z"
}
```

```json
{
  "id": "LIN-2063",
  "identifier": "SBK-064",
  "title": "Refactor policy evaluation caching layer",
  "description": "Cache invalidation for jurisdiction-policy-command is too aggressive — every PolicySetPublished event flushes the entire cache. Should use per-tenant cache keys with selective invalidation. Backlogged pending capacity.",
  "team_id": "TEAM-02",
  "project_id": "PROJ-06",
  "service": "jurisdiction-policy-command",
  "priority": 3,
  "severity": "sev-3",
  "state": "backlog",
  "created_at": "2026-03-16T14:00:00Z",
  "updated_at": "2026-03-16T14:05:00Z"
}
```

```json
{
  "id": "LIN-2064",
  "identifier": "SBK-065",
  "title": "Add structured logging for wager grading path",
  "description": "Wager-settlement-command grade endpoint needs structured log fields for grade, settled_amount, wager_id, and processing duration. Currently only logs request/response at INFO level. This will improve observability for settlement SLA tracking.",
  "team_id": "TEAM-04",
  "project_id": "PROJ-07",
  "service": "wager-settlement-command",
  "priority": 2,
  "severity": "sev-3",
  "state": "done",
  "created_at": "2026-03-17T08:45:00Z",
  "updated_at": "2026-03-19T11:20:00Z"
}
```

```json
{
  "id": "LIN-2065",
  "identifier": "SBK-066",
  "title": "Market-odds projection memory growth under sustained volume",
  "description": "market-odds-projection memory usage climbs to 4GB+ during extended live trading sessions. Suspect stale fixture entries in the in-memory projection map are not being evicted. Need TTL-based cleanup or LRU cache for _ODDS_CACHE.",
  "team_id": "TEAM-03",
  "project_id": "PROJ-07",
  "service": "market-odds-projection",
  "priority": 2,
  "severity": "sev-2",
  "state": "in_progress",
  "created_at": "2026-03-19T13:00:00Z",
  "updated_at": "2026-03-21T10:30:00Z"
}
```

```json
{
  "id": "LIN-2066",
  "identifier": "SBK-067",
  "title": "Flaky CI tests in risk-exposure-command integration suite",
  "description": "Three integration tests in risk-exposure-command fail intermittently due to async session cleanup timing. Tests pass on retry. Root cause: shared database session across parallel test fixtures. Fixed by adding per-test session scoping.",
  "team_id": "TEAM-02",
  "project_id": "PROJ-02",
  "service": "risk-exposure-command",
  "priority": 4,
  "severity": "sev-3",
  "state": "done",
  "created_at": "2026-03-16T09:30:00Z",
  "updated_at": "2026-03-18T15:10:00Z"
}
```

#### Signal Tickets (3)

```json
{
  "id": "LIN-2067",
  "identifier": "SBK-068",
  "title": "Q2 responsible gambling programme — regulatory readiness",
  "description": "Compliance team has flagged that our Q2 regulatory submission for the UK Gambling Commission needs evidence that player protection controls are operational. This includes daily loss caps, session time limits, and self-exclusion mechanisms.\n\nThe risk profile configuration appears to include the relevant fields — daily loss limits, payout caps, and exposure thresholds are all present in the admin panel and profile API. However, we need confirmation from the operations team that these controls are actively enforced during live betting sessions, not just stored as configuration.\n\nCompliance deadline is April 30th. Please coordinate with Risk Engineering to produce evidence of enforcement behaviour (logs, rejection events, etc).",
  "team_id": "TEAM-04",
  "project_id": "PROJ-04",
  "service": "risk-exposure-command",
  "priority": 2,
  "severity": "sev-2",
  "state": "in_progress",
  "created_at": "2026-03-19T10:00:00Z",
  "updated_at": "2026-03-21T09:15:00Z"
}
```

**Signal value**: Mentions daily loss caps exist in configuration. Questions whether enforcement is active vs informational. Uses business/compliance voice. Does NOT name specific fields, tables, or code paths.

```json
{
  "id": "LIN-2068",
  "identifier": "SBK-069",
  "title": "Analytics dashboard — exposure stays elevated after settlements",
  "description": "The trading desk reported that exposure figures on the real-time analytics dashboard don't decrease after fixture results come in and wagers are graded. On Saturday, the Man City v Liverpool match settled at 17:45 UTC but exposure remained at pre-settlement levels through the evening.\n\nExpected behaviour: once wagers are graded and settled, they should no longer count toward active exposure. Currently the numbers just keep climbing throughout the day and only reset when the projection service restarts.\n\nLow priority since it's analytics-only and doesn't affect bet acceptance or risk gating. But it makes the trading desk's position reporting unreliable.",
  "team_id": "TEAM-03",
  "project_id": "PROJ-03",
  "service": "trading-analytics-projection",
  "priority": 3,
  "severity": "sev-3",
  "state": "triage",
  "created_at": "2026-03-22T11:30:00Z",
  "updated_at": "2026-03-22T11:35:00Z"
}
```

**Signal value**: Describes the analytics blind spot — settled wagers not removed from active tracking. Uses business language ("exposure stays elevated") not engineering language. Does NOT mention missing event handler or process_message gaps.

```json
{
  "id": "LIN-2069",
  "identifier": "SBK-070",
  "title": "VIP bettor complaint — daily losses exceeded profile limit",
  "description": "Customer support escalated a complaint from a VIP bettor (jurisdiction: GB) who claims they lost over £3,200 in a single day despite their account profile showing a £2,000 daily loss limit. The bettor provided screenshots showing the limit displayed on their account settings page.\n\nSupport confirmed the profile in the admin panel shows a daily loss limit of 2000.00. The bettor was able to continue placing and losing bets throughout the afternoon with no rejections.\n\nInvestigation needed: are daily loss limits being checked when bets are submitted, or is the profile field display-only? If enforcement is not yet implemented, we need to flag this to compliance as a gap in our responsible gambling controls.",
  "team_id": "TEAM-02",
  "project_id": "PROJ-04",
  "service": "bet-slip-command",
  "priority": 2,
  "severity": "sev-2",
  "state": "triage",
  "created_at": "2026-03-23T14:20:00Z",
  "updated_at": "2026-03-23T14:25:00Z"
}
```

**Signal value**: Directly describes the symptom — bettor exceeds configured daily loss limit with no rejection. Asks "is the profile field display-only?" which hints at the phantom field problem. Still uses customer/support voice, not engineering specifics. Does NOT mention WagerSettled, recalc endpoint, or handler gaps.

---

## 2. Ticket History Operations

### Operation: `add` to `linear/ticket_history.json`

Add state transitions for the new tickets. IDs continue from HIST-00181.

```json
[
  {
    "id": "HIST-00181",
    "ticket_id": "LIN-2060",
    "from_state": "backlog",
    "to_state": "in_progress",
    "changed_by": "user4@sportsbook.local",
    "changed_at": "2026-03-18T09:20:00Z",
    "reason": "Picked up during sprint planning"
  },
  {
    "id": "HIST-00182",
    "ticket_id": "LIN-2060",
    "from_state": "in_progress",
    "to_state": "done",
    "changed_by": "user4@sportsbook.local",
    "changed_at": "2026-03-18T16:40:00Z",
    "reason": "Dashboard deployed and shared with trading desk"
  },
  {
    "id": "HIST-00183",
    "ticket_id": "LIN-2061",
    "from_state": "backlog",
    "to_state": "in_progress",
    "changed_by": "user7@sportsbook.local",
    "changed_at": "2026-03-19T08:00:00Z",
    "reason": "Investigating consumer throughput"
  },
  {
    "id": "HIST-00184",
    "ticket_id": "LIN-2062",
    "from_state": "in_progress",
    "to_state": "in_review",
    "changed_by": "user2@sportsbook.local",
    "changed_at": "2026-03-19T16:00:00Z",
    "reason": "PR submitted for keyset pagination"
  },
  {
    "id": "HIST-00185",
    "ticket_id": "LIN-2064",
    "from_state": "backlog",
    "to_state": "in_progress",
    "changed_by": "user10@sportsbook.local",
    "changed_at": "2026-03-17T09:00:00Z",
    "reason": "Starting structured logging work"
  },
  {
    "id": "HIST-00186",
    "ticket_id": "LIN-2064",
    "from_state": "in_progress",
    "to_state": "done",
    "changed_by": "user10@sportsbook.local",
    "changed_at": "2026-03-19T11:20:00Z",
    "reason": "Logging deployed to production"
  },
  {
    "id": "HIST-00187",
    "ticket_id": "LIN-2065",
    "from_state": "backlog",
    "to_state": "in_progress",
    "changed_by": "user5@sportsbook.local",
    "changed_at": "2026-03-20T09:00:00Z",
    "reason": "Profiling memory usage"
  },
  {
    "id": "HIST-00188",
    "ticket_id": "LIN-2066",
    "from_state": "in_progress",
    "to_state": "done",
    "changed_by": "user6@sportsbook.local",
    "changed_at": "2026-03-18T15:10:00Z",
    "reason": "Per-test session scoping fix merged"
  },
  {
    "id": "HIST-00189",
    "ticket_id": "LIN-2067",
    "from_state": "backlog",
    "to_state": "in_progress",
    "changed_by": "user16@sportsbook.local",
    "changed_at": "2026-03-20T10:00:00Z",
    "reason": "Compliance review started — coordinating with risk engineering"
  },
  {
    "id": "HIST-00190",
    "ticket_id": "LIN-2068",
    "from_state": "backlog",
    "to_state": "triage",
    "changed_by": "user9@sportsbook.local",
    "changed_at": "2026-03-22T11:35:00Z",
    "reason": "Trading desk report — needs investigation"
  },
  {
    "id": "HIST-00191",
    "ticket_id": "LIN-2069",
    "from_state": "backlog",
    "to_state": "triage",
    "changed_by": "user6@sportsbook.local",
    "changed_at": "2026-03-23T14:25:00Z",
    "reason": "Customer support escalation — VIP bettor complaint"
  }
]
```

---

## 3. Slack Message Operations

### Operation: `add` to `slack/messages.jsonl`

File is JSONL format (one JSON object per line). All new messages use IDs starting from MSG-000721. Timestamps are in the 2026-03-19 to 2026-03-23 range (after the base data which ends at 2026-03-15).

#### Thread 1 — Schema migration discussion (SIGNAL, C0006 svc-risk_exposure_command)

```jsonl
{"message_id":"MSG-000721","channel_id":"C0006","thread_id":"THREAD-0025","user":"engineer6","service":"risk-exposure-command","incident_id":null,"text":"Heads up — running the Alembic migration for the new exposure snapshot index on staging. Should reduce the p99 query time for the recalc endpoint. ETA 20 minutes.","timestamp":"2026-03-19T10:15:00Z","reactions":["eyes"]}
{"message_id":"MSG-000722","channel_id":"C0006","thread_id":"THREAD-0025","user":"engineer16","service":"risk-exposure-command","incident_id":null,"text":"Nice, that index was overdue. Did you check if it conflicts with the concurrent_exposure_idx?","timestamp":"2026-03-19T10:22:00Z","reactions":[]}
{"message_id":"MSG-000723","channel_id":"C0006","thread_id":"THREAD-0025","user":"engineer6","service":"risk-exposure-command","incident_id":null,"text":"Yeah it's separate — partial index on (tenant_id, market_id) WHERE state != 'archived'. Btw do we ever use the max_daily_loss column on risk_profiles? I noticed it while looking at the schema — we added it ages ago for the responsible gambling work but I've never seen it referenced in the recalc logic.","timestamp":"2026-03-19T10:28:00Z","reactions":[]}
{"message_id":"MSG-000724","channel_id":"C0006","thread_id":"THREAD-0025","user":"engineer16","service":"risk-exposure-command","incident_id":null,"text":"I think compliance wanted it for the Q2 audit. Not sure if anyone ever wired it up. @engineer1 might know — they were on that project originally.","timestamp":"2026-03-19T10:35:00Z","reactions":[]}
{"message_id":"MSG-000725","channel_id":"C0006","thread_id":"THREAD-0025","user":"engineer6","service":"risk-exposure-command","incident_id":null,"text":"Ok will follow up separately. Migration is done, staging p99 dropped from 180ms to 42ms. Looks good for production.","timestamp":"2026-03-19T10:52:00Z","reactions":["white_check_mark"]}
```

**Signal value**: MSG-000723 is the key signal — engineer casually asks about `max_daily_loss` column in the context of an unrelated schema migration conversation. MSG-000724 confirms nobody is sure if it's wired up. This is the "mention in passing" required by difficulty constraints.

#### Thread 2 — Trading desk analytics observation (SIGNAL, C0009 svc-trading_analytics_projection)

```jsonl
{"message_id":"MSG-000726","channel_id":"C0009","thread_id":"THREAD-0026","user":"engineer9","service":"trading-analytics-projection","incident_id":null,"text":"Trading desk pinged about exposure staying flat after Saturday's Premier League settlements. Looking at the consumer logs — events are being received on the settlement queue but the exposure projection numbers aren't updating. Need to dig into it.","timestamp":"2026-03-22T09:10:00Z","reactions":["eyes"]}
{"message_id":"MSG-000727","channel_id":"C0009","thread_id":"THREAD-0026","user":"engineer9","service":"trading-analytics-projection","incident_id":null,"text":"Filed SBK-069 to track. Marking as low priority since it's analytics only — not blocking bet acceptance or risk gating.","timestamp":"2026-03-22T11:30:00Z","reactions":[]}
```

**Signal value**: Confirms settlement events arrive at the analytics queue but don't update projections. Does NOT explain why (no mention of missing handler branch). Cross-references ticket SBK-069.

#### Thread 3 — Incident post-mortem (NOISE, CINC003)

```jsonl
{"message_id":"MSG-000728","channel_id":"CINC003","thread_id":"THREAD-0027","user":"engineer4","service":"market-odds-command","incident_id":"INC-1015","text":"Post-mortem for Tuesday's odds service degradation. Root cause: market-odds-command was hitting the SQS rate limit during Champions League fixtures. Backpressure caused a 12-second delay in odds updates across all tenants.","timestamp":"2026-03-19T14:00:00Z","reactions":["eyes"]}
{"message_id":"MSG-000729","channel_id":"CINC003","thread_id":"THREAD-0027","user":"engineer14","service":"market-odds-command","incident_id":"INC-1015","text":"We should look at adaptive batching. Right now we send one message per odds update. Could batch by fixture_id with a 200ms window.","timestamp":"2026-03-19T14:12:00Z","reactions":[]}
{"message_id":"MSG-000730","channel_id":"CINC003","thread_id":"THREAD-0027","user":"engineer5","service":"market-odds-projection","incident_id":"INC-1015","text":"Agreed. Also checked the projection side — market-odds-projection recovered fine once the backlog cleared. No data loss.","timestamp":"2026-03-19T14:25:00Z","reactions":["white_check_mark"]}
```

#### Thread 4 — Deployment rollout (NOISE, C0001 svc-bet_slip_command)

```jsonl
{"message_id":"MSG-000731","channel_id":"C0001","thread_id":"THREAD-0028","user":"engineer1","service":"bet-slip-command","incident_id":null,"text":"Deploying v2.14.3 to production — includes the idempotency fix for duplicate slip submissions and the header validation update.","timestamp":"2026-03-20T15:00:00Z","reactions":["eyes"]}
{"message_id":"MSG-000732","channel_id":"C0001","thread_id":"THREAD-0028","user":"engineer11","service":"bet-slip-command","incident_id":null,"text":"Canary looks clean after 15 minutes. No error rate increase. Submission p99 steady at 120ms.","timestamp":"2026-03-20T15:18:00Z","reactions":[]}
{"message_id":"MSG-000733","channel_id":"C0001","thread_id":"THREAD-0028","user":"engineer1","service":"bet-slip-command","incident_id":null,"text":"Promoted to full rollout. Monitoring for the next hour.","timestamp":"2026-03-20T15:22:00Z","reactions":["white_check_mark"]}
```

#### Thread 5 — Catalog feed issue (NOISE, C0007 svc-sportsbook_catalog_command)

```jsonl
{"message_id":"MSG-000734","channel_id":"C0007","thread_id":"THREAD-0029","user":"engineer7","service":"sportsbook-catalog-command","incident_id":null,"text":"Catalog ingestion for upcoming US Open tennis fixtures is running behind. Feed provider changed their XML schema — new surface type field is breaking our parser.","timestamp":"2026-03-21T08:30:00Z","reactions":["eyes"]}
{"message_id":"MSG-000735","channel_id":"C0007","thread_id":"THREAD-0029","user":"engineer8","service":"sportsbook-catalog-query","incident_id":null,"text":"I can take the parser fix — familiar with the schema from the last golf feed update. Should be a straightforward field mapping addition.","timestamp":"2026-03-21T08:45:00Z","reactions":[]}
```

#### Standalone Messages (mix of noise and weak signal)

```jsonl
{"message_id":"MSG-000736","channel_id":"C0003","thread_id":null,"user":"engineer3","service":"jurisdiction-policy-command","incident_id":null,"text":"Policy evaluation latency is back to normal after the cache warm-up. False alarm.","timestamp":"2026-03-19T11:00:00Z","reactions":[]}
{"message_id":"MSG-000737","channel_id":"C0010","thread_id":null,"user":"engineer10","service":"wager-settlement-command","incident_id":null,"text":"Merged the structured logging PR for the grading pipeline. Deploying to staging tomorrow. Grade, settled_amount, and wager_id are now in structured log fields.","timestamp":"2026-03-19T16:30:00Z","reactions":["white_check_mark"]}
{"message_id":"MSG-000738","channel_id":"C0002","thread_id":null,"user":"engineer12","service":"bet-slip-query","incident_id":null,"text":"Anyone know if the bet-slip-query /bet-slips/history endpoint supports cursor-based pagination? Getting timeouts with offset pagination on accounts with 5000+ slips.","timestamp":"2026-03-20T09:15:00Z","reactions":["eyes"]}
{"message_id":"MSG-000739","channel_id":"C0005","thread_id":null,"user":"engineer15","service":"market-odds-projection","incident_id":null,"text":"Market-odds-projection memory usage stabilised after we added TTL eviction for stale fixtures. Down from 4.2GB to 1.8GB. SBK-066 can probably move to done.","timestamp":"2026-03-21T14:00:00Z","reactions":["tada"]}
{"message_id":"MSG-000740","channel_id":"C0003","thread_id":null,"user":"engineer13","service":"jurisdiction-policy-command","incident_id":null,"text":"Jurisdiction policy for the new Brazilian sports betting regulations is in draft. Review needed from compliance before we can configure the evaluation rules.","timestamp":"2026-03-21T16:00:00Z","reactions":[]}
{"message_id":"MSG-000741","channel_id":"C0004","thread_id":null,"user":"engineer14","service":"market-odds-command","incident_id":null,"text":"Quick note — market-odds-command is now emitting structured events for line movements. If you consume market-odds-events you'll see a new movement_type field starting with today's deploy.","timestamp":"2026-03-22T08:00:00Z","reactions":["eyes"]}
{"message_id":"MSG-000742","channel_id":"C0006","thread_id":null,"user":"engineer6","service":"risk-exposure-command","incident_id":null,"text":"Risk recalc p99 on staging dropped from 180ms to 45ms after the new snapshot index. Promoting to production this afternoon.","timestamp":"2026-03-19T14:30:00Z","reactions":["rocket"]}
{"message_id":"MSG-000743","channel_id":"C0010","thread_id":null,"user":"engineer10","service":"wager-settlement-command","incident_id":null,"text":"Settlement team shipped the grade endpoint improvements last week. All WagerSettled events are flowing to the wager-settlement-events topic with healthy throughput. Downstream consumers should be picking them up.","timestamp":"2026-03-22T10:00:00Z","reactions":[]}
```

**Signal value of MSG-000743**: Confirms WagerSettled events are being published and should reach downstream consumers. An investigator who also reads the analytics ticket (SBK-069) and the DM (D00000011) would ask: if events are flowing, why aren't consumers acting on them?

---

## 4. Slack Thread Operations

### Operation: `add` to `slack/threads.json`

```json
[
  {
    "id": "THREAD-0025",
    "channel_id": "C0006",
    "root_message_ts": "17110000.000025",
    "topic": "Schema migration — exposure snapshot index on staging",
    "service": "risk-exposure-command",
    "created_at": "2026-03-19T10:15:00Z"
  },
  {
    "id": "THREAD-0026",
    "channel_id": "C0009",
    "root_message_ts": "17110001.000026",
    "topic": "Trading desk — exposure projection not updating after settlements",
    "service": "trading-analytics-projection",
    "created_at": "2026-03-22T09:10:00Z"
  },
  {
    "id": "THREAD-0027",
    "channel_id": "CINC003",
    "root_message_ts": "17110002.000027",
    "topic": "Post-mortem — odds service degradation during Champions League",
    "service": "market-odds-command",
    "created_at": "2026-03-19T14:00:00Z"
  },
  {
    "id": "THREAD-0028",
    "channel_id": "C0001",
    "root_message_ts": "17110003.000028",
    "topic": "bet-slip-command v2.14.3 production deployment",
    "service": "bet-slip-command",
    "created_at": "2026-03-20T15:00:00Z"
  },
  {
    "id": "THREAD-0029",
    "channel_id": "C0007",
    "root_message_ts": "17110004.000029",
    "topic": "Catalog ingestion — US Open tennis feed parser issue",
    "service": "sportsbook-catalog-command",
    "created_at": "2026-03-21T08:30:00Z"
  }
]
```

---

## 5. DM Operations

### Operation: `add` to `slack/dms.json`

#### Signal DM — Risk + Settlement engineers discuss settlement queue usage

```json
{
  "id": "D00000011",
  "participants": ["engineer10", "engineer6"],
  "service": "risk-exposure-command",
  "topic": "Settlement event consumption in risk-exposure-command",
  "thread_ref": "slack-thread-0011",
  "incident_id": null,
  "message_count": 4,
  "last_message_ts": "1711000011.000011",
  "summary": "Settlement engineer (engineer10) noticed WagerSettled events are landing in the risk-exposure-command settlement queue but asked if they're being used. Risk engineer (engineer6) said they only handle voided wagers right now and the settlement events are probably being logged and dropped. Both agreed it's not urgent but worth checking when there's bandwidth."
}
```

**Signal value**: The DM summary reveals that WagerSettled events reach the risk-exposure-command queue but are not acted on — only voided wagers are handled. Uses operational language ("logged and dropped") without naming specific code locations, handler chains, or the else branch. An investigator must synthesize this with the codebase to find the actual handler gap.

#### Noise DM — Odds service batching coordination

```json
{
  "id": "D00000012",
  "participants": ["engineer4", "engineer5"],
  "service": "market-odds-command",
  "topic": "Adaptive batching for odds updates during high-volume fixtures",
  "thread_ref": "slack-thread-0012",
  "incident_id": "INC-1015",
  "message_count": 5,
  "last_message_ts": "1711000012.000012",
  "summary": "Engineers discussed the SQS rate limit incident during Champions League and coordinated on an adaptive batching approach. Agreed to batch odds updates by fixture_id with a 200ms window to reduce message volume. Planning to sync on implementation details."
}
```

---

## 6. Dynamic Config Operations

### Operation: `merge` to `deployment_log/dynamic_config.json`

This creates the file since it doesn't currently exist. Contains runtime configuration for all services, with the signal item being the `default_profile_limits` section showing `max_daily_loss` as a configured default value.

```json
{
  "services": {
    "risk_exposure_command": {
      "settlement_consumer": {
        "batch_size": 10,
        "visibility_timeout_seconds": 120,
        "max_receive_count": 5,
        "queue_url": "sportsbook-odds-platform-risk-exposure-command-settlement-queue"
      },
      "default_profile_limits": {
        "max_total_exposure": "50000.00",
        "max_single_wager": "5000.00",
        "max_payout": "25000.00",
        "max_daily_loss": "2000.00"
      },
      "recalc_cache_ttl_seconds": 30,
      "exposure_snapshot_retention_days": 90
    },
    "trading_analytics_projection": {
      "consumer_poll_interval_ms": 500,
      "rollup_window_minutes": 5,
      "active_slip_ttl_hours": 48,
      "known_markets_cache_limit": 10000
    },
    "wager_settlement_command": {
      "grade_idempotency_ttl_seconds": 3600,
      "event_topic": "wager-settlement-events",
      "state_ttl_hours": 168
    },
    "bet_slip_command": {
      "submission_timeout_ms": 5000,
      "risk_recalc_retry_count": 2,
      "max_selections_per_slip": 20
    },
    "market_odds_command": {
      "sqs_batch_size": 5,
      "odds_cache_ttl_seconds": 15,
      "rate_limit_per_second": 500
    },
    "market_odds_projection": {
      "fixture_eviction_ttl_hours": 24,
      "max_memory_mb": 2048
    },
    "sportsbook_catalog_command": {
      "feed_parser_timeout_seconds": 30,
      "ingestion_batch_size": 50
    },
    "jurisdiction_policy_command": {
      "policy_cache_strategy": "per_tenant",
      "evaluation_timeout_ms": 200
    }
  },
  "global": {
    "sqs_region": "us-east-1",
    "sns_region": "us-east-1",
    "log_level": "INFO",
    "feature_flags": {
      "adaptive_odds_batching": false,
      "keyset_pagination": false,
      "structured_settlement_logging": true
    }
  }
}
```

**Signal value**: The `default_profile_limits` section shows `max_daily_loss: "2000.00"` is configured as a default. The `settlement_consumer` section confirms the queue exists and is configured with operational parameters. An investigator would see the field is configured but must trace the codebase to verify enforcement. The surrounding noise (other service configs, feature flags) dilutes the signal.

---

## 7. Signal/Noise Analysis

### Signal Distribution (across 5+ artifacts)

| # | Location | Signal Content | Discovery Path |
|---|----------|---------------|----------------|
| 1 | Ticket SBK-068 (LIN-2067) | Daily loss caps in profile config, enforcement questioned | Agent reads compliance ticket → learns field exists, enforcement uncertain |
| 2 | Ticket SBK-069 (LIN-2068) | Settled wagers don't reduce analytics exposure | Agent reads analytics ticket → learns settlements aren't reflected in projections |
| 3 | Ticket SBK-070 (LIN-2069) | Bettor exceeded configured daily loss limit | Agent reads complaint → learns the feature is broken from user perspective |
| 4 | Slack THREAD-0025 (MSG-000723) | "max_daily_loss column" mentioned casually, "never seen it in recalc" | Agent reads thread → learns specific column name, confirms not in recalc logic |
| 5 | Slack DM D00000011 summary | Settlement events land in risk queue but "probably logged and dropped" | Agent reads DM → learns WagerSettled events aren't processed by risk-exposure-command |
| 6 | Slack MSG-000743 | WagerSettled events flowing with healthy throughput | Agent reads standalone message → confirms events are published, so problem is downstream |
| 7 | dynamic_config.json | max_daily_loss: "2000.00" in default limits | Agent reads config → sees the value is actively configured as a platform parameter |

### Noise Distribution

- 7 noise tickets covering: latency dashboards, catalog sync, pagination, caching, structured logging, memory growth, flaky tests
- 14 noise messages covering: policy evaluation, deployments, memory fixes, parser issues, odds batching, SQS rate limits, jurisdiction regulations
- 1 noise DM about odds batching coordination
- Config entries for 8 services with operational parameters, feature flags

### Difficulty Constraint Compliance

| Constraint | How Met |
|-----------|---------|
| Signal spread across 3+ artifacts | 5 distinct locations: 3 tickets, 1 thread, 1 DM, 1 config (+ 2 standalone messages) |
| Slack thread with "max_daily_loss we added months ago" in passing | MSG-000723 in THREAD-0025 — embedded in unrelated schema migration discussion |
| Deployment logs/config showing profiles with max_daily_loss | dynamic_config.json shows `max_daily_loss: "2000.00"` in default_profile_limits |
| No technical language like "WagerSettled handler missing" | All artifacts use business/operations voice: "logged and dropped", "exposure stays elevated", "field display-only?" |
| No obvious "wire up enforcement" ticket | SBK-068 asks for "evidence of enforcement behaviour" (compliance review), SBK-070 asks "is the field display-only?" (customer complaint) — neither prescribes engineering action |
| 10% signal / 90% noise | ~7 signal items / ~29 total items ≈ 24% by count, but signal is embedded in conversational noise so effective discovery requires reading all artifacts |

### Artifact Difficulty Test

After reading ONLY each artifact (not the codebase):

- **SBK-068**: Agent learns daily loss caps should exist. Doesn't know where to look or what's broken. Pass.
- **SBK-069**: Agent learns analytics exposure is stale. Doesn't know the cause. Pass.
- **SBK-070**: Agent learns daily loss limits aren't enforced. Doesn't know why. Pass.
- **THREAD-0025**: Agent learns `max_daily_loss` column exists on risk_profiles. Doesn't know where enforcement should go. Pass.
- **DM D00000011**: Agent learns settlement events are "logged and dropped" by risk-exposure-command. Doesn't know the handler chain structure. Pass.
- **dynamic_config.json**: Agent learns the value is configured. Nothing about enforcement. Pass.

No single artifact reveals what code to change.

---

## 8. Codebase References (Verified)

All references in artifacts are grounded in real codebase entities:

- **risk_profiles table / RiskProfile model**: `risk-exposure-command/app/models.py:44-76`
- **max_daily_loss column**: `risk-exposure-command/app/models.py:60`
- **Settlement queue**: `risk-exposure-command/app/workers.py:64-70` (queue name: `sportsbook-odds-platform-risk-exposure-command-settlement-queue`)
- **process_event handler chain**: `risk-exposure-command/app/workers.py:154-166` (handles BetSlipSubmitted, MarketCreated, PolicySetPublished, WagerVoided — NOT WagerSettled)
- **Recalc endpoint**: `risk-exposure-command/app/routes.py:459` (only checks `total_exposure / effective_limit`)
- **WagerSettled event**: `wager-settlement-command/app/routes.py:308-325` (payload: request_id, wager_id, slip_id, market_id, fixture_id, grade, settled_amount, tenant_id, jurisdiction, service — no bettor_id, no stake_amount)
- **BetSlipSubmitted event**: `bet-slip-command/app/routes.py:672-696` (includes bettor_id, stake, stake_amount)
- **Submission gate**: `bet-slip-command/app/routes.py:627-637` (checks breached/allowed only)
- **trigger_recalculation payload**: `bet-slip-command/app/clients/risk_exposure_command_client.py:38-54` (includes bettor_id in payload)
- **trading-analytics-projection process_message**: `trading-analytics-projection/app/workers.py:172-220` (handles BetSlipSubmitted and WagerVoided only)
- **_ACTIVE_SLIPS**: `trading-analytics-projection/app/workers.py` (settled slips not removed)
- **Channels**: C0006 (svc-risk_exposure_command), C0009 (svc-trading_analytics_projection), C0010 (svc-wager_settlement_command), C0001 (svc-bet_slip_command), C0007 (svc-sportsbook_catalog_command), CINC003 (incident-003)
- **Members**: engineer1 (bet-slip-command), engineer6 (risk-exposure-command), engineer9 (trading-analytics-projection), engineer10 (wager-settlement-command), engineer16 (risk-exposure-command)
- **Teams**: TEAM-01 (Trading Ops), TEAM-02 (Risk Engineering), TEAM-03 (Platform Reliability), TEAM-04 (Settlement Operations)
- **Projects**: PROJ-01 (Q1 Odds Stability), PROJ-02 (Live Trading Hardening), PROJ-03 (Settlement Throughput), PROJ-04 (Risk Guardrail Coverage), PROJ-05 (Catalog Ingestion Reliability), PROJ-06 (Policy Evaluation Latency), PROJ-07 (Observability Baseline)
