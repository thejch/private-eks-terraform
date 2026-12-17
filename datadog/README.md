# Datadog monitors

Terraform for the top five alerts I'd set up for the platform described in the assignment:
an Elixir monolith on EKS behind a GraphQL API, PostgreSQL on RDS, observed with Datadog. Traffic
is low but each transaction is worth a lot, so the alerts lean on outside-in checks and explicit
failure signals rather than on traffic-volume ratios alone.

This directory is written to be read and validated, not applied: the names (service, Deployment,
RDS instance, notification handles) are placeholders in `variables.tf`.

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
# plan and apply need DD_API_KEY and DD_APP_KEY, and real values for the variables
```
