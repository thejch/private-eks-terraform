# Answers: observability and issue investigations

The Terraform part (with its two follow-up questions) is in the [README](README.md). The
Datadog monitors for the observability answer are in [`datadog/`](datadog/).

## Observability

What shapes it: a single Elixir monolith with a GraphQL API, PostgreSQL on RDS, on EKS, and
traffic that is low in volume but high in value per transaction. Low traffic means ratio-based
alerts are noisy (two failures out of ten requests is 20%) and an outage can go unnoticed for
minutes because nobody happens to be using the platform. So I'd lean on checks that run whether
or not customers are active, and on explicit failure signals, with traffic ratios as a second
layer guarded by a minimum request count.

### What I'd collect

- **Kubernetes and hosts:** the Datadog Agent as a DaemonSet with the Cluster Agent (installed by
  the Datadog Operator or Helm), for node, pod and container metrics, kube-state-metrics, and
  Kubernetes events. Container logs collected by the Agent.
- **Application traces:** Datadog has no native Elixir tracer, so OpenTelemetry: the Phoenix,
  Ecto and Absinthe instrumentation libraries, exporting OTLP to the local Agent. That gives
  request traces down to each SQL query, and per-GraphQL-operation latency and errors.
- **Application metrics:** `telemetry_metrics` to DogStatsD: Phoenix request durations, Ecto's
  per-query `queue_time` and `query_time` (how long a request waited for a pool connection, and how
  long the query ran), BEAM memory, process counts and run-queue length, and background job
  queues if there are any.
- **Logs:** JSON, with the trace ID and the release version in every line, so a log line links to
  its trace and to the deploy that produced it.
- **Database:** Datadog Database Monitoring on the RDS instance (query metrics from
  `pg_stat_statements`, sampled explain plans, wait events, blocking queries) plus the RDS
  integration for CPU, memory, storage, connections and replica lag.
- **Clients:** RUM on the React app, so errors and slowness the browser sees are visible, not
  only what the API sees.
- **Deploys:** every release tagged with a version (`DD_VERSION`), so APM can compare a new
  version's errors and latency with the previous one. Most incidents start with a change.
- **Synthetics:** an API test of the health endpoint from several locations every minute, and a
  browser test of the main customer journey (log in, open a company page, start a transaction up
  to the point before money moves) every few minutes.

On top of that, an availability SLO (synthetics plus successful requests) with burn-rate alerts,
so we know how much risk the last month used up, and every monitor in Terraform with a runbook
link and an owner.

### Alerts and severity

**Critical (P1, pages the on-call engineer at any hour)**: customers can't transact now.

1. Synthetic health check failing from two or more locations for two minutes.
2. API 5xx error rate above 5% over 10 minutes (warning at 1% to the team channel).
3. Database connection pool exhausted: `DBConnection.ConnectionError` in the logs. This names the
   cause directly, and it's the failure in the first investigation below.
4. RDS instance unavailable or failing over (the RDS event, and connections dropping to zero).
5. The critical-journey browser test failing.

**Crucial but not critical (P2, the team channel during working hours, some escalate)**:
something is degrading or headroom is gone, but customers can still transact.

1. Web replicas unavailable for 10 minutes (crash loop, stuck rollout).
2. RDS free storage below 20 GiB, paging at 10 GiB: a full disk stops every write.
3. p95 latency of the main GraphQL operations above their normal range.
4. Ecto `queue_time` p95 rising: the pool is close to exhaustion before it starts dropping
   requests.
5. RDS CPU high for 15 minutes, replica lag, or long-running transactions.
6. TLS certificate expiry within 14 days; nodes NotReady.

The first five of these (P1 1–3, P2 1–2) are in [`datadog/`](datadog/) as Terraform, with the
reasoning for each in its README.

## Issue investigation 1: elevated 500s with `DBConnection.ConnectionError`

### What the error says

`connection not available and request was dropped from queue after 219ms` means the database
connection pool had no free connection for that long, so DBConnection dropped the request rather
than let it queue. With the defaults (`queue_target` 50 ms, `queue_interval` 1 s), DBConnection
only starts dropping once checkouts have waited past the target for a whole interval, so this is
sustained saturation, not a blip. A full pool has two possible causes: connections are held too
long (slow queries, long transactions, lock waits), or there are more concurrent requests than
connections. The timing, right after a deploy that queries a new table, points at the first. The
error's own suggestions to raise `pool_size` or the queue timeouts treat the symptom: if a slow
query holds the connections, a bigger pool sends more of that query to the database at once.

### First, limit the damage

Each failed request may be a failed transaction, so service comes before diagnosis:

1. Confirm the timing in Datadog: does the error rate step up at the deploy marker, and only for
   the new version?
2. If it does, roll back or turn off the feature flag. The new table is additive, so the previous
   release runs fine against the migrated schema. Check the error rate and Ecto queue times return
   to normal; that also confirms the deploy was the cause.
3. Then investigate with the evidence from the incident window, without customers waiting.

### Then find the cause

1. **APM traces of the failing requests:** which GraphQL operations fail, and what the slowest
   successful requests are doing. In a trace, a long gap before the first query span is
   `queue_time` (waiting for a connection); long query spans are the queries holding connections.
2. **Ecto telemetry, `queue_time` against `query_time`:**
   - high `queue_time` with high `query_time` on one query: a slow query is hogging the pool;
   - high `queue_time` with normal `query_time` but many queries per request: an N+1 (a GraphQL
     resolver loading the new table once per item in a list);
   - high `queue_time` with fast queries and few of them: connections held by something else, such
     as a transaction wrapped around a slow external call, or simply not enough connections.
3. **The database side** (Database Monitoring, Performance Insights, or `psql` against the
   instance):
   - `pg_stat_statements`: is the new table's query at the top by total time, and what are its
     calls and mean time?
   - `pg_stat_activity`: connections by state, long-running queries, `idle in transaction`
     sessions, and `wait_event_type = 'Lock'` (a migration that took a lock on a busy table).
   - RDS CPU, read IOPS and `DatabaseConnections` against `max_connections`. Also check
     `pool_size × pods`: if the deploy or the autoscaler added pods, the total can exceed what
     RDS allows.
4. **`EXPLAIN (ANALYZE, BUFFERS)` of the new query** with realistic parameters, on a replica or a
   restored snapshot. The most likely finding is a sequential scan of the new table. Ecto's
   `references` creates the foreign key constraint but not an index on the column, and a new
   table that was small in testing can be large in production after a backfill.

### Likely fix, depending on what the evidence shows

- **Missing index:** add it with `create index(..., concurrently: true)` in a migration with
  `@disable_ddl_transaction true` and `@disable_migration_lock true`, so building it doesn't lock
  writes.
- **N+1:** batch the loads with Dataloader in the Absinthe resolvers.
- **Unbounded result:** paginate, or select only the columns the feature needs.
- **Long transaction:** move external calls outside `Repo.transaction`.
- **Isolate the blast radius:** a `statement_timeout` for the app's database role, and for a heavy
  read path, a separate Repo with its own small pool (or a read replica), so one feature can't
  take every connection.

Only once queries are fast would I revisit `pool_size`, checking the database has headroom for it.

### Stop it happening again

- A CI check on migrations (for example `excellent_migrations`) that flags missing indexes on
  foreign keys and non-concurrent index builds.
- Run new queries against a production-sized copy of the data before release.
- Canary releases with a version comparison in APM.
- Monitors: the pool-exhausted alert (P1) and Ecto `queue_time` p95 (P2) from the observability
  answer.

## Issue investigation 2: slow PostgreSQL query

### What the plan shows

The query takes 41.6 ms, and nearly all of it is in the top node. The `Hash Left Join` finishes at
41.5 ms, but its two inputs are ready after 1.1 ms (the nested loop that builds the date series and
joins the transactions) and 0.3 ms (the hash of 739 rows of `aggregate_price_graph`). So about
40 ms, roughly 97% of the time, goes on the join itself.

The reason is the line `Rows Removed by Join Filter: 361371`. The join produced 858 rows (one per
day since 2022-01-01) but tested and threw away 361,371 row pairs to get them. That happens
because the hash join's key is only the company:

```
Hash Cond: (c0.id = a3.company_id)
Join Filter: ((generate_series(...)) = a3.price_day)
```

Every outer row is for the same company, and so is every hashed row, so each day's row matches
the whole company's price history by hash, and the date comparison runs afterwards, as a filter,
pair by pair. The date should be part of the join key, and then each day finds its one matching
price row directly.

### Why the date isn't in the join key

The series is built in `timestamptz` (`generate_series(date::timestamptz, ..., '1 day')`), and
`price_day` is, going by its name, a `date`. Comparing a `date` with a `timestamptz` means
converting one to the other, and that conversion depends on the session's time zone, so
PostgreSQL can't hash on it; it can only check it as a filter. The catalog says so directly:

```sql
SELECT oprleft::regtype, oprright::regtype, oprcanhash, oprcanmerge
FROM pg_operator WHERE oprname = '=' AND oprleft = 'timestamptz'::regtype AND oprright = 'date'::regtype;
--  timestamp with time zone | date | f | t
```

The other join in the plan is consistent with this: the `Merge Left Join` against
`priced_transactions` does use the series as its key, because merge joins can work across these
types where hash joins can't.

I reproduced it on PostgreSQL 17 with made-up data (one company with 739 price days, 500 others),
with merge joins turned off to match the hash join in the plan above:

| Query | Date comparison | Rows removed by join filter | Execution time |
| --- | --- | --- | --- |
| Series in `timestamptz`, as now | `Join Filter` | 1,338,329 | 63 ms |
| Series in `date` (the fix below) | `Hash Cond` | none | 0.4 ms |

I'd still confirm the column types from the real table definitions (`\d aggregate_price_graph`)
before changing anything.

### What I'd change

1. **Generate the series as dates, and join on both columns.** Move `generate_series` into the
   `FROM` clause, produce `date`s, and put the day in the join condition:

   ```sql
   -- date + integer is a date, so the series never touches timestamptz
   -- (generate_series has no date version and would pick timestamptz again)
   WITH days AS (
     SELECT DATE '2022-01-01' + i AS day
     FROM generate_series(
       0, (now() AT TIME ZONE 'America/New_York')::date - DATE '2022-01-01'
     ) AS i
   )
   SELECT days.day, a3.* -- plus the priced_transactions columns, as now
   FROM days
   LEFT JOIN aggregate_price_graph a3
     ON a3.company_id = $1
    AND a3.price_day = days.day
   -- the priced_transactions join stays as it is, on the same days.day key
   ORDER BY days.day;
   ```

   The plan should then show both columns in the `Hash Cond` and no `Rows Removed by Join
   Filter`. Making the series `date`s also takes the session time zone out of the result: the day
   boundaries then mean the same thing whatever the connection's time zone is.

2. **A composite index on `aggregate_price_graph (company_id, price_day)`** if one isn't already
   there (the plan's index scan uses only `company_id`). With it, the rows come back already in
   date order, which lets PostgreSQL use a merge join with no sort.

3. **Check the `priced_transactions` join.** It matches the midnight timestamps of the series
   against `transaction_at` exactly. If `transaction_at` is a full timestamp, only transactions at
   exactly midnight would match, and the chart would be missing data. It's worth confirming that
   the column is a date or is truncated to one.

### Is 41 ms actually slow?

On its own, not very, but it's worth fixing for three reasons:
- **It grows with the square of the date range.** Every new day adds a row to the series and a
  row to the company's price history, so the pairs compared grow with the product of the two.
- **It may run many times per page.** If a page renders a chart per company, it multiplies.
- **It holds a pool connection** for the whole 41 ms, which matters when the pool is the
  bottleneck (see the first investigation).

I'd check its real cost in Database Monitoring or `pg_stat_statements`: calls per minute, total
time, and p95.

### Smaller things in the plan

- The row estimate for `priced_transactions` is 7 against 59 actual. The statistics are stale for
  a growing table, so I'd check autovacuum's analyze settings for it. It isn't the cause here.
- The series estimate is 1,000 rows against 858: PostgreSQL assumes 1,000 rows for a set-returning
  function. That's harmless here, but it's another reason to give the planner plain dates.
- Since the chart's data changes at most once a day, the result could also be cached per company
  until the next day's prices land.

### How I'd verify it

Run `EXPLAIN (ANALYZE, BUFFERS)` again with the same company:
- **Expect:** both columns in the join condition, no rows removed by the join filter, and an
  execution time close to the 1–2 ms of its inputs.
- **Watch after release:** the query's mean time and total time in `pg_stat_statements`.
