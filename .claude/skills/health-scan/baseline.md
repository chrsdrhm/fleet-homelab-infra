# Health scan baseline

What `scripts/health-scan.sh` normally shows for this stack, from plan Task 21's first run (2026-10-05, three days of use) and the Task 30 runs (2026-10-29 and 2026-10-30, just after an `up`). Anything outside this is worth a look. When something new turns out to be normal, add it here in a pull request, with the date.

**Right after an `up`, an upgrade or any apply that restarts Fleet (a changed Fleet setting),** several things are expected that wouldn't be later: the migrations add-on scales Fleet to 0 and back, Aurora is newly restored, and the window holds only the build. **A scan after an apply on merge** looks back two hours, so within about two hours of an `up` its window can start partway through the `up`: then it shows only the later restore events. Redis is created a few minutes before Aurora is restored, so Aurora's restore events with no Redis events, or the other way round, is the window's start, not a missing check. The run list shows when the `up` ran.

**At low volume, counts that should match only roughly agree.** With under about 100 requests in the window (most of the time in a homelab), the load balancer's and the WAF's request counts, and RequestCount against Target 2XX, can differ by a few dozen: the services count on different schedules and cut off differently at the window's edges. That's not a finding unless errors (4xx, 5xx, blocked spikes) come with it.

## 1. ECS service
- Running 1 of 1, rollout `COMPLETED`, one deployment.
- Events: "has reached a steady state", "registered 1 targets", "has started 1 tasks", and draining during a deployment.
- Stopped tasks, within about an hour of an `up`, an upgrade or an apply that restarts Fleet (a changed Fleet setting): "Essential container in task exited" (exit 0) and "Scaling activity initiated by deployment". Both are the migrations add-on restarting Fleet. A non-zero exit code, `OutOfMemory` or a task that keeps restarting is not normal.
- Also during an `up` only: one task stopped with "Task failed ELB health checks", and the events' "is unhealthy in target-group" for it. ECS starts a first task as soon as the service exists, before the migrations add-on runs, while Aurora is still recovering from the restore, so it can fail its health checks and be replaced before the add-on restarts Fleet. Normal when it's before the `up` finished and the service is steady after; a health-check stop after that, or more than one, is a finding. *Added 2026-12-02.*

## 2. Fleet app logs
- Levels: almost all `info`. A handful of lines with a blank level (startup output that isn't JSON). When an apply restarts Fleet (an upgrade, or a changed Fleet setting: any new task definition), more in the minute the migrations add-on runs `fleet prepare db`: a banner and, for an upgrade, one plain line per migration, so dozens. A release with no new migrations (most patch releases) prints only "Migrations already completed. Nothing to do.", so a line or two: also normal.
- `error`: only `unlock failed`, a few dozen at a time, all within minutes of Fleet stopping (a restart, the migrations add-on during `up`, or an upgrade): a cron job loses its database lock as the old task shuts down.
- `error` `invalid role: unassigned`: only if someone signed in through Okta without a role group (the intended refusal).
- `warn`: none, or deprecation notices for API paths that `fleetctl` calls.
- Keyword hits: all 0.

## 3. Load balancer
- 1 healthy target. When an apply restarts Fleet (an upgrade, or a changed Fleet setting), also 1 draining target for up to 5 minutes after the old task stops (the target group's deregistration delay), so a scan that starts right after the apply can see it. A draining target that stays longer, or a second healthy target that stays, is a finding. *Added 2026-12-29.*
- Target 5xx: 0. Load balancer 5xx: 0, or a few in the minute a rebuild's target wasn't up yet. When an apply restarts Fleet (an upgrade, or a changed Fleet setting), any number while the migrations add-on has Fleet stopped: the planned downtime, a few minutes before the new target registers. Only 5xx after that, or a stop much longer than about 10 minutes, is a finding.
- 4xx: a few are normal (sign-in redirects, scanners that got past the WAF).
- Response time (the scan reports milliseconds): average under 100 ms, typically a few ms; maximum about 1,000 ms (cold paths after boot). Just after an `up`, the window holds only a handful of requests, mostly cold, so an average up to about 200 ms is normal. An average of 0 with requests in the window is a reading problem, not a fast server.
- RequestCount and Target 2XX: about the same. With only a handful of requests (just after an `up`), they can differ by a few; only a large gap, or 5xx alongside it, is a finding.

## 4. Aurora
- Status `available`, engine the one `fleet.tf` pins (`engine_version`).
- Events after an `up`: cluster created from snapshot, instance created, restarted and shut down (crash recovery during the restore), topology updated. A window reaching back into a teardown also shows the instance and cluster deleted. Otherwise: none.
- Pending maintenance: 0, or an operating system patch ("New Operating System patch is available") with "no date", listed once for the cluster (`os-upgrade`) and once for the instance (`system-update`). AWS can post it a few hours after a rebuild; it's optional, and the teardown deletes the database anyway. Any other action, such as an engine version upgrade, or any action with a date, is a finding. *Added 2026-12-31.*
- CPU: average 10–15%, maximum about 60% (the restore and migrations). Just after an `up`, when the window is mostly the restore and migrations, an average up to about 25% is normal.
- CPU credit balance: 0 right after creation, then climbing (past 100 within a day of use). Surplus credits charged: 0. Charged surplus credits mean the instance ran out of credits.
- Freeable memory: minimum about 1.2 GB. Connections: up to about 20. When an apply restarts Fleet (an upgrade, or a changed Fleet setting), up to about 35 for one 5-minute period while the old and new tasks overlap, then back to normal: also fine. A higher count that stays after the restart is a finding. *Added 2026-12-09.*

## 5. Fargate task
- CPU: average a few percent; a spike up to 100% at boot is normal, and so is one for a minute or two about once an hour: Fleet's hourly jobs (`vulnerabilities`, `cleanups_then_aggregation`, `maintained_apps` and others) run together, timed from Fleet's start, and briefly use the whole half vCPU. Only a peak that lasts, or one with errors or slow responses alongside it, is a finding.
- Memory: maximum under 50%.

## 6. Redis
- Events after an `up`: cluster created, node added, and a note that this node type doesn't support persistence (expected: Redis holds nothing that must survive). A window reaching back into a teardown also shows the cluster deleted and its nodes removed.
- Engine CPU under 1%. Evictions: 0.

## 7. WAF
- Allowed is about the load balancer's request count (at low volume, within a few dozen; see the note at the top).
- Blocked: anything from a handful to several hundred, growing with how long the stack was up in the window (foreign scanners find a new load balancer within hours, and the US-only rule blocks them). Not a finding on its own; only if allowed requests, 4xx or 5xx rise with it. Just after an `up`, the load balancer has only been taking traffic for minutes, so allowed and blocked can both read `none`.

## 8. SES
- Sending enabled, enforcement `HEALTHY`, production access `false` (still in the sandbox, by design).
- Sends: a few a day at most, with no bounces or complaints.

## 9. Certificate and DNS
- Certificate `ISSUED`, renewal `ELIGIBLE` (ACM renews it on its own, well before it expires). Flag it if expiry is under 30 days away, or if renewal isn't `ELIGIBLE`.
- The Fleet host resolves to at least one address (the load balancer has three), and the zone has its name servers (2 on Cloudflare).

## 10. Budget
- Under the $100 limit. A month with a few sessions comes to about $15–40, and a busy month with many sessions to about $40–60. Flag a forecast over $80: something may have been left up.

## 11. Fleet and GitHub
- `/healthz` 200. Status endpoints, when checked: `{}` (healthy).
- Latest GitOps run: success. Open Dependabot and secret-scanning alerts: 0 in both repos.
- **In CI (any run, whether after an `up`, after an apply on merge or started by hand; the report's first line says "in CI"):** the status endpoints are skipped (no Fleet API token), and the Dependabot and secret-scanning counts read `n/a` (the job's token can't read alerts). Just after an `up`, the GitOps run that `up` started may still be running (a blank result instead of success).
