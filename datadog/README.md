# Datadog monitors

Terraform for the top five alerts I'd set up for the platform described in the assignment:
an Elixir monolith on EKS behind a GraphQL API, PostgreSQL on RDS, observed with Datadog. Traffic
is low but each transaction is worth a lot, so the alerts lean on outside-in checks and explicit
failure signals rather than on traffic-volume ratios alone.

The names (service, Deployment, RDS instance, notification handles) are placeholders in
`variables.tf`, since there's no real platform to point them at.

> **Tested 2026-12-18** in a Datadog trial organization (US3): `terraform plan` passed, with
> Datadog's validate API accepting all four monitor queries, then `apply` created all five
> (synthetic test paused for the run, so it didn't probe the placeholder URL) and `destroy`
> removed them. With no data in the trial org the monitors had nothing to evaluate, so this
> checks the configuration, not the thresholds.

| # | Monitor | Severity | Why |
| --- | --- | --- | --- |
| 1 | Synthetic health check (`datadog_synthetics_test.health`) | P1, pages | The one alert that answers "can a customer use the platform right now", and it keeps working when there's no real traffic to measure. |
| 2 | 5xx error rate (`api_error_rate`) | P1, pages (warning to the channel at 1%) | Failed requests are failed transactions. A ratio over 10 minutes, from APM trace metrics. |
| 3 | DB connection pool exhausted (`db_pool_exhausted`) | P1, pages | `DBConnection.ConnectionError` means requests are being dropped for want of a database connection: the cause behind the error rate in the investigation, named directly. |
| 4 | Web replicas unavailable (`web_replicas_unavailable`) | P2, channel | Fewer pods than desired for 10 minutes: a crash loop or a stuck rollout. Still serving, with less headroom. |
| 5 | RDS free storage (`rds_free_storage`) | P2; channel at 20 GiB, pages at 10 GiB | A full volume stops every write. Slow-moving, so it warns days ahead. |

P1 pages the on-call engineer at any hour. P2 goes to the team channel, except that RDS storage
also pages once it's down to 10 GiB, since a full volume is an outage.

## Run it

```sh
cd datadog
terraform init
terraform validate
export DD_API_KEY=... DD_APP_KEY=...   # an API key and an application key
export TF_VAR_datadog_api_url=https://api.us3.datadoghq.com/   # only if your site isn't US1
terraform plan   # Datadog validates each monitor's query here
```

Log monitors need log management turned on in the organization (Logs, then Get started);
until then Datadog rejects the query with "Track logs is not yet enabled".
