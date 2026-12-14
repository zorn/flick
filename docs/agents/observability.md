# Observability

Flick exposes Prometheus metrics at `/metrics` through PromEx (`FlickWeb.PromEx`), behind basic auth. In development, the credentials are `flick-metrics` / `unsafe-metrics-password`. Flick's own metrics come from `FlickWeb.PromEx.RankedVotingPlugin` and `FlickWeb.PromEx.BrowserMetricsPlugin`.

`instrumentation/` holds a Prometheus and Grafana stack that runs the same images locally and on Render. Use it to check how a change affects latency or query counts before you deploy. Start it from the project root while Flick runs on port 4000:

```sh
docker compose -f instrumentation/compose.yml up -d --build
```

The stack watches only the primary checkout. In a worktrunk worktree, Flick serves on the `PORT` in `.env.worktree`. Prometheus scrapes only port 4000. A worktree's metrics therefore never reach Prometheus or Grafana. There is no supported way yet to point the stack at a worktree, or to run a second stack for a branch's own Prometheus or Grafana changes. Do not run the compose command from a worktree. The compose project name is fixed, so running the command from a worktree replaces the shared containers with the worktree's builds. Instead, read the worktree's metrics straight from its `/metrics` endpoint:

```sh
source .env.worktree
curl -sf "http://flick-metrics:unsafe-metrics-password@localhost:$PORT/metrics" | grep flick_prom_ex_phoenix_http_requests_total
```

These metrics are cumulative, with no rates, so read them before and after the change you want to measure. A series appears only after its first event, so a fresh server shows no request count until it serves a request. The browser viewport counts are the exception: `FlickWeb.BrowserMetrics.seed_metrics/0` creates them at 0 at boot. Traces still work from a worktree while the primary checkout's stack runs, because every checkout sends spans to Tempo on port 4318. Tempo mixes the spans of every running checkout, so search a narrow time window around your own requests.

Query Prometheus at `http://localhost:9091` through its HTTP API. Prometheus scrapes every 15 seconds, so wait at least that long after a change, and use a rate window of at least `[1m]`:

```sh
# Is Prometheus scraping Flick? 1 means yes.
curl -s localhost:9091/api/v1/query --data-urlencode 'query=up{job="flick"}' | jq '.data.result'

# Requests per second by route over the last 5 minutes.
curl -s localhost:9091/api/v1/query --data-urlencode 'query=sum by (path) (rate(flick_prom_ex_phoenix_http_requests_total[5m]))' | jq '.data.result'

# p95 time to cast a vote, in milliseconds, by result.
curl -s localhost:9091/api/v1/query --data-urlencode 'query=histogram_quantile(0.95, sum by (le, result) (rate(flick_ranked_voting_create_vote_duration_milliseconds_bucket[5m])))' | jq '.data.result'

# Database queries per second by table.
curl -s localhost:9091/api/v1/query --data-urlencode 'query=sum by (source) (rate(flick_prom_ex_ecto_repo_query_total_time_milliseconds_count[5m]))' | jq '.data.result'
```

To list every metric name, run `curl -s localhost:9091/api/v1/label/__name__/values | jq`. An empty result means no event happened in the window, not that the value is zero. In development, every request also shows `schema_migrations` queries from Phoenix's pending-migration check, so subtract that noise when you count a page's queries. Render's health check runs `SELECT 1` through `/health` every few seconds, which shows up as a series with an empty `source`.

Grafana runs at `http://localhost:3001` with no login. Its data source and dashboards are provisioned from `instrumentation/grafana/`, and Grafana keeps no state between restarts. A dashboard created or edited only in the UI is lost when the container is recreated. To keep one, save its JSON model and rebuild:

```sh
curl -s localhost:3001/api/dashboards/uid/UID | jq '.dashboard | del(.id)' > instrumentation/grafana/dashboards/NAME.json
```

The uid is the part of the dashboard's URL after `/d/`. Keep `uid` so the dashboard's URL stays the same across rebuilds and machines. Remove `id`, because it belongs to one Grafana database. To add a panel without the UI, edit the JSON file and rebuild. Point metrics panels at the data source uid `prometheus`, and business panels at `postgres`. In metrics panels, use `[$__rate_interval]` as the rate window instead of a fixed one.

To count events over a dashboard's whole time range, don't use `increase(X[$__range])`. Flick's counters restart at every deploy, and a series appears only at its first event. `increase()` drops each new series' first value, and it misses a restart that leaves a counter no lower than before. On a quiet app, those are most of the samples. The "Flick browser" dashboard steps through the range in a subquery instead. Every 15 seconds, the scrape interval, it adds the change since the last step. Where a series is new or the app restarted, it adds the series' whole value. It tells a restart from a failed scrape by `flick_prom_ex_beam_stats_uptime_milliseconds_count`. Copy that shape from `instrumentation/grafana/dashboards/browser.json`, and change its `15s` if the scrape interval changes.

`mix prom_ex.dashboard.export` overwrites hand edits to the PromEx dashboards. After an export, delete the "Application Git Author" panel from `application.json` again. Render sets no author variable, so that panel only ever shows "Git author not available".

On Render, Prometheus and Tempo run as private services with no public URL, and Grafana (`flick-grafana`) requires a login. Only a person with that login can view production data, so verify changes against the local stack.

Grafana also has a `postgres` data source. It logs in as `flick_grafana_reader`, a role that may read only the `ballots` and `votes` columns the "Flick business" dashboard counts, and write nothing. A panel that needs another column needs a migration that grants it. Never grant ballot titles, answers, secrets, or voter names. Locally, the data source reads the primary checkout's `flick_dev` with the dev password `unsafe-grafana-reader-password`. A new database volume has no password for the role, so the data source's "Test" button in Grafana reports "password authentication failed". Set it again from the repo root with `docker compose exec db psql -U postgres -c "ALTER ROLE flick_grafana_reader PASSWORD 'unsafe-grafana-reader-password'"`.

The browser measures what the server can't: `assets/js/hooks/browser_metrics.js` reports each page load's viewport, how long each LiveView event takes until the page is painted again, and how long each page takes to load. `FlickWeb.BrowserMetrics` checks every label before recording it, and `FlickWeb.PromEx.BrowserMetricsPlugin` turns the reports into `flick_browser_*` metrics, shown on the "Flick browser" dashboard. Timing relies on LiveView's undocumented `phx:push` DOM event; `test/flick_web/browser_metrics_live_view_js_test.exs` fails if an upgrade removes it, so fix the timing before merging that upgrade. To check browser timings without a deploy, drive a page with Playwright and read `/metrics`, or compare `flick_browser_event_duration_milliseconds` with PromEx's `handle_event` histogram for the same view and event.

Alert rules live in `instrumentation/grafana/provisioning/alerting/alerting.yml` and are read-only in the Grafana UI. Locally, alerts go to the ntfy container: read them at `http://localhost:8081` on the `flick-alerts` topic. To test a rule, cause its condition locally and wait for the alert. For example, stop Flick to fire "Flick not scraped". "Browser timings stopped" looks back a day, so test it with a shorter window. In its queries, change the `[24h]` ranges to `[10m]`, the `offset 24h` values to `offset 10m`, and the uptime limit `86400000` to `600000`. Change its `relativeTimeRange` `from: 86400` values to `600`. Rebuild Grafana, and restore the file right after the rebuild, so the change never reaches a commit. Then use Flick from a browser that drops every `browser-metrics:report` WebSocket frame. The alert fires about 10 minutes after the last real timing leaves the window. Rebuild Grafana again afterward. In production, alerts go to the ntfy.sh topic URL in `NTFY_URL` on Render. Keep the topic in that variable alone, because anyone who knows it can read the alerts.

Flick sends OpenTelemetry traces to Tempo, which the same stack runs. Each HTTP request, LiveView callback, and Ecto query becomes a span. A LiveView event is its own trace, because it arrives over the WebSocket. Query Tempo at `http://localhost:3200`. Search leaves out the newest 30 seconds, so wait at least 40 seconds after causing the request you want. Always pass `start` and `end`:

```sh
# The last 20 vote saves in the past hour.
curl -sG localhost:3200/api/search \
  --data-urlencode 'q={ name = "FlickWeb.Vote.VoteCaptureLive.handle_event#save" }' \
  --data-urlencode "start=$(($(date +%s) - 3600))" --data-urlencode "end=$(date +%s)" | jq '.traces'

# One trace, with its spans in a compact form.
curl -s -H 'Accept: application/vnd.grafana.llm' localhost:3200/api/v2/traces/TRACE_ID | jq
```

Spans hold no SQL text, LiveView params, IP addresses, user agents, or ballot secrets, and a new span attribute must keep it that way. `FlickWeb.TraceScrubber` wraps the exporter and scrubs every span, exception events included. `FlickWeb.TraceSampler` drops `/metrics`, `/health`, the LiveView socket transports, and static files. Change export or sampling in those two modules. Leave `OTEL_TRACES_EXPORTER` and `OTEL_TRACES_SAMPLER` unset, because they replace those modules, and Flick refuses to boot when one is set.

Dependabot checks monthly and opens a PR for each Dockerfile under `instrumentation/` whose image has a newer tag, major versions included. It does not cover the ntfy image in `compose.yml`, which runs only locally. A merged image bump deploys at once, because each service auto-deploys through its Blueprint `buildFilter` path. Prometheus and Tempo have disks, so Render stops the old instance before it starts the new one. Each image bump to those two loses a minute or two of samples or spans. Before you merge an image bump:

- Check out the PR's branch in the primary checkout and run `docker compose -f instrumentation/compose.yml up -d --build`. Confirm that the provisioned dashboards load and the alert rules still evaluate.
- Grafana: recheck `GF_PLUGINS_DISABLE_PLUGINS` against `/usr/share/grafana/data/plugins-bundled` in the new image.
- Tempo: read the release notes for changes to the `tempo.yml` config.

To inspect a live node, open a remote IEx shell and start observer_cli. It shows memory, scheduler use, and the processes with the most memory or the longest mailboxes. Metrics and traces do not show these. `remote` starts a second VM on the same 512 MB instance, so when memory is already near the limit, prefer a single `:recon` call to leaving observer_cli open. In production, open the Shell tab of the `flick` service in the Render dashboard, then attach to the running release:

```sh
_build/prod/rel/flick/bin/flick remote
```

In that shell, run `:observer_cli.start()`. Press `q` and then Enter to quit observer_cli. Quitting leaves the node running. Leave the shell with Ctrl+C and then `a`, which closes only the remote shell. `System.stop/0` and `:init.stop/0` would stop production instead. The release also includes `:recon` for one-off queries such as `:recon.proc_count(:memory, 10)`.

Phoenix LiveDashboard runs at `/admin/dashboard`, behind the same basic auth as `/admin/ballots`. In development, the credentials are `flick-admin` / `unsafe-password`. In production, they come from `BASIC_AUTH_ADMIN_USERNAME` and `BASIC_AUTH_ADMIN_PASSWORD`. Its Processes page shows each process's dictionary and stack trace, but not its state. It still exposes the node's internals, so it stays in the `/admin` scope, where `test/flick_web/live_dashboard_test.exs` checks that it requires credentials. Its Ecto Stats page reads table sizes, index usage, and locks through `ecto_psql_extras` over the private network. It needs no remote shell and starts no second VM, so try it before observer_cli. Its "outliers" and "calls" tabs need `pg_stat_statements`, so they work only on a server that preloads the library. Local and CI Postgres do not, and their migration skips the extension with a notice. Use observer_cli when the web endpoint cannot serve a LiveView.

`rel/env.sh.eex` binds EPMD and Erlang distribution to loopback and names the node `flick@localhost`, so only a shell inside the container can reach it. Keep distribution on loopback, and keep the default release cookie, which never leaves the container. A custom cookie would sit in Render's environment variables, and its only use is connecting from outside, where a cookie grants full code execution on the node.
