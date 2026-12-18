# Answers: observability and issue investigations

The Terraform part (with its two follow-up questions) is in the [README](README.md). The
Datadog monitors for the observability answer are in [`datadog/`](datadog/).

## Observability

What shapes it: a single Elixir monolith with a GraphQL API, PostgreSQL on RDS, on EKS, and
traffic that is low in volume but high in value per transaction. Low traffic means ratio-based
alerts are noisy (two failures out of ten requests is 20%) and an outage can go unnoticed for
minutes because nobody happens to be using the platform. So I'd lean on checks that run whether
or not customers are active, and on explicit failure signals, with traffic ratios as a second
layer. In production I'd give the ratio alerts a minimum request count, so two failures in a
quiet hour don't page anyone; the monitor in `datadog/` is the plain ratio, to keep it readable.

### What I'd collect

- **Kubernetes and hosts:** the Datadog Agent as a DaemonSet with the Cluster Agent (installed by
  the Datadog Operator or Helm), for node, pod and container metrics, kube-state-metrics, and
  Kubernetes events. Container logs collected by the Agent.
- **Application traces:** Datadog has no native Elixir tracer, so OpenTelemetry: the instrumentation
  libraries for Phoenix (with its web server, Bandit or Cowboy), Ecto and Absinthe, exporting OTLP
  to the local Agent. That gives
  request traces down to each SQL query, and per-GraphQL-operation latency and errors. That last
  part matters: Absinthe returns most errors as HTTP 200 with an `errors` array, so a 5xx rate
  alone misses them.
- **Application metrics:** from Elixir's `:telemetry` events: Phoenix request durations, Ecto's
  per-query `queue_time` and `query_time` (how long a request waited for a pool connection, and how
  long the query ran), BEAM memory, process counts and run-queue length, and background job
  queues if there are any. Sent to the Agent's DogStatsD with the `telemetry_metrics_statsd`
  reporter.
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
so we know how much risk the last month used up, and every monitor in Terraform with an owner
and a runbook link in its message (the examples in `datadog/` leave the links out).

### Alerts and severity

All eleven alerts below are crucial; the five P1s are the ones I'd mark critical.

**Critical (P1, pages the on-call engineer at any hour)**: customers can't transact now.

1. Synthetic health check failing from two or more locations for two minutes.
2. API error rate above 5% over 10 minutes (warning at 1% to the team channel): 5xx responses,
   plus GraphQL operations that return errors with a 200, counted from Absinthe's telemetry. The
   monitor in `datadog/` covers the 5xx part.
3. Database connections unavailable: `DBConnection.ConnectionError` in the logs. That error also
   covers refused and dropped connections, so it means "the app can't get a database connection"
   in general, including the pool exhaustion in the first investigation below. It catches the
   cause sooner than the error rate does.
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
reasoning for each in its README. P1-4 is largely covered by the health check and the
connection-error alert (a database outage trips both), and P1-5 needs the real customer journey
to script against, so the other two slots go to early warnings: replicas and storage.

## Issue investigation 1: elevated 500s with `DBConnection.ConnectionError`

### What the error says

`connection not available and request was dropped from queue after 219ms` means the request
waited 219 ms in the queue for a database connection, none came free, and DBConnection dropped
it. DBConnection only starts dropping once a whole `queue_interval` has gone by in which every
checkout waited longer than `queue_target`. With the defaults (50 ms and 2 s; the interval was
1 s before db_connection 2.8), the target then doubles to 100 ms and requests that wait longer
than that are dropped. So 219 ms means sustained saturation, not a blip
([DBConnection docs](https://hexdocs.pm/db_connection/DBConnection.html)). A full pool has two
possible causes: connections are held too
long (slow queries, long transactions, lock waits), or there are more concurrent requests than
connections. The timing, right after a deploy that queries a new table, points at the first. The
error's own suggestions to raise `pool_size` or the queue timeouts treat the symptom: if a slow
query holds the connections, a bigger pool sends more of that query to the database at once.

### First, limit the damage

Each failed request may be a failed transaction, so service comes before diagnosis:

1. Confirm the timing in Datadog: does the error rate step up at the deploy marker, and only for
   the new version?
2. If it does, roll back or turn off the feature flag. If the migration only added the new table
   (check that it didn't also change existing ones), the previous release runs fine against the
   migrated schema. Check the error rate and Ecto queue times return to normal; that also confirms
   the deploy was the cause.
3. Then investigate with the evidence from the incident window, without customers waiting.

### Then find the cause

1. **APM traces of the failing requests:** which GraphQL operations fail, and what the slowest
   successful requests are doing. Ecto records, for each query, how long it waited for a
   connection and how long it ran, so a trace shows whether a request was waiting for a
   connection or holding one.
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

- CI checks on migrations: `excellent_migrations` flags non-concurrent index builds and other
  locking operations, and a query against `pg_constraint` on the migrated test database lists
  foreign keys with no index on their column.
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

The count itself says something more. 858 days × 739 price rows is about 634,000 pairs, and
361,371 is a little over half of that. A hash join only stops scanning at the first match when
PostgreSQL knows the inner side has at most one match per outer row ("inner unique"), which
points to a unique index on `aggregate_price_graph (company_id, price_day)` already existing: each
day scans, on average, half of the company's rows before finding its own. Without such an index
it would test every pair (with a series the same length as Clarity's and no unique index, I got
633,323 removed, which is 858 × 739 minus the 739 matches).

### Why the date isn't in the join key

The series is built in `timestamptz` (`generate_series(date::timestamptz, ..., '1 day')`), and
`price_day` is, going by its name, a `date`. PostgreSQL has no hash support for comparing
different date and time types: `date = timestamptz`, `date = timestamp` and `timestamp =
timestamptz` can all be merge-join keys but none can be a hash key, so in a hash join the date
can only be checked as a filter. The catalog shows it:

```sql
SELECT oprleft::regtype, oprright::regtype, oprcanhash, oprcanmerge
FROM pg_operator WHERE oprname = '=' AND oprleft = 'timestamptz'::regtype AND oprright = 'date'::regtype;
--  timestamp with time zone | date | f | t
```

That's also why the `Merge Left Join` against `priced_transactions` can use the series as its
key: merge joins accept these cross-type comparisons, as long as `transaction_at` is a `date`,
`timestamp` or `timestamptz`.

I reproduced the effect on PostgreSQL 17 with made-up data (one company with 739 price days, 500
other companies, no unique index, and a series running to today, so the counts are bigger than
Clarity's), with merge joins turned off to match the hash join in the plan above:

| Query | Date comparison | Rows removed by join filter | Execution time |
| --- | --- | --- | --- |
| Series in `timestamptz`, as now | `Join Filter` | 1,338,329 | 63 ms |
| Series in `date` (the fix below) | `Hash Cond` | none | 0.4 ms |

I'd still confirm the column types and indexes from the real table definitions
(`\d aggregate_price_graph`) before changing anything.

### What I'd change

1. **Generate the series as dates, and join on the date.** Move `generate_series` into the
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

   The plan should then show the day in the `Hash Cond`, the company in the index scan on
   `aggregate_price_graph`, and no `Rows Removed by Join Filter`. (With the company a constant,
   PostgreSQL applies it in the index scan rather than in the join.) Making the series `date`s
   also takes the session time zone out of the result: the day boundaries then mean the same
   thing whatever the connection's time zone is.

2. **Indexes:** probably nothing to add. The early stop above suggests a unique index on
   `(company_id, price_day)` already exists; if `\d` shows it doesn't, add one, and with it the
   planner can also look each day up directly.

3. **Check the `priced_transactions` join.** It matches the midnight timestamps of the series
   against `transaction_at` exactly. If `transaction_at` were a full timestamp, only transactions
   at exactly midnight would match and the chart would be missing data. The plan suggests it's
   fine: 59 rows group into 55 distinct `transaction_at` values, and repeated values point to a
   date (or a value truncated to the day) rather than a full timestamp. Worth confirming from the
   table definition all the same.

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

- The row estimate for `priced_transactions` is 7 against 59 actual. The scan is parameterized
  (`company_id = c0.id`), so the planner estimates for an average company; this one is probably
  just busier than average. Stale statistics are possible too, but this doesn't show it, and it
  isn't the cause here.
- The series estimate is 1,000 rows against 858: 1,000 is PostgreSQL's default for a set-returning
  function it can't estimate (newer versions estimate this one). That's harmless here, but
  PostgreSQL 12 and later estimate an integer series like the one in the fix from its bounds,
  which is another reason to use it.
- If `aggregate_price_graph` is a daily rollup, the chart only changes when a new day's prices
  land, so the result could also be cached per company until then.

### How I'd verify it

Run `EXPLAIN (ANALYZE, BUFFERS)` again with the same company:
- **Expect:** the day in the join condition, no rows removed by the join filter, and an
  execution time close to the 1–2 ms of its inputs.
- **Watch after release:** the query's mean time and total time in `pg_stat_statements`.
