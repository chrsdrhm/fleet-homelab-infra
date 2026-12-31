# Fleet Premium on AWS — homelab deployment design

Started: 2026-09-17
Status: living design document, kept up to date as the build changes

## Goal

Deploy a "real" Fleet Premium instance into my own
AWS account: publicly accessible over HTTPS, federated to Okta for SSO,
managed via Fleet GitOps, and reasonably secure — while minimizing recurring
AWS cost, since this is for personal homelab learning, not production scale.

## Non-goals (explicitly deferred)

- **Apple Business Manager / zero-touch enrollment** — needs a registered
  business entity; manual/QR Apple MDM enrollment is used instead.
- **Multi-AZ / HA (read replicas, Redis failover, min 2+ Fargate tasks)** —
  deliberately skipped regardless of cost, since my priority
  is "if it breaks, I rebuild it," not uptime during an incident. This is
  independent of the cost decisions below: Aurora/Redis/Fargate are sized
  for headroom and data durability, not for seamless failover. A documented
  future upgrade if that priority ever changes.
- **Automated scheduled resume** — `up` is always started deliberately. The
  only automatic action is the nightly teardown of a stack left up
  (EventBridge Scheduler → a Lambda function → `terraform.yml` with
  `action=nightly`; see Remote execution).

## Identity & access

- **SSO is optional.** Fleet works without it: users sign in with a password,
  starting with the break-glass admin. Leaving it out means not applying
  `okta/`, setting `enable_sso: false` in the GitOps repo's `default.yml`, and
  optionally deleting the IdP logo bucket (`idp_logo.tf`), which exists only
  for the SSO login button. Fleet's SSO is generic SAML, so another IdP can
  replace Okta. Nothing in the AWS stack depends on Okta.
- **Primary IdP: Okta** (changed from Entra ID on 2026-10-03). Entra was built
  and worked, but could not meet the requirement that nobody holds a Fleet
  role unless explicitly assigned: Fleet creates a new SSO user with no role
  claim as a global observer, and Entra lets Global Administrators sign in
  to any app regardless of "assignment required" (only a Conditional Access
  policy holds them). Okta refuses unassigned users, super
  admins included (verified in the build, plan Task 10 Step 5). Fleet's SSO is
  generic SAML, so nothing in the AWS infrastructure changed.
- **The Okta org: an Integrator Free Plan org.** Signed up at
  developer.okta.com/signup; the org gets a generated
  `integrator-<number>.okta.com` address. Up to 10 users, custom SAML apps and
  the management API, no support and no end date; Okta deactivates an org
  after 180 days without use, so an admin signs in at least every few months.
  Its terms describe it as for developing and testing integrations, not
  production use. A homelab for learning Fleet is closer to the former, but
  that's a judgment call: Okta can end the org without recourse, and the
  break-glass account still signs in to Fleet if it does. Cost: $0. Rejected: a Workforce Identity
  free trial, which ends after 30 days and closes the admin console rather
  than becoming a free plan (the first org was one; plan Task 43), and paid
  Starter ($1,500 annual minimum). If Okta ends the org, the SSO setup is
  Terraform and rebuilds in a new org quickly.
- **Terraform's access to Okta** is an OAuth 2.0 **API Services** app (in this
  org's console it is under Create App Integration → **Classic experience**),
  using client credentials with a key pair: the provider signs a short-lived
  assertion with the private key and gets a one-hour access token on each run.
  The app is granted the `okta.apps.manage` and `okta.groups.manage` scopes and
  the **Super Administrator** role (Organization Administrator was not enough to
  create the SAML app). The private key, shown once, lives in a file outside
  the repo; the client ID, key ID and the key's path are in the gitignored
  `okta/terraform.tfvars`. Better than an API token, which Okta revokes after
  30 days unused, but still a static credential, which is one reason `okta/`
  is applied locally and never from CI.
- **JIT provisioning + group-based role mapping** (Premium): SAML SSO
  configured via Fleet GitOps `org_settings.sso_settings` (`entity_id`,
  `idp_name`, `metadata_url`, `enable_sso_idp_login`, `enable_jit_provisioning`).
  With JIT provisioning on, Fleet accounts are created automatically on first
  SSO login rather than needing to be pre-created. The role a JIT-provisioned
  account gets comes from a custom SAML attribute, `FLEET_JIT_USER_ROLE_GLOBAL`
  (accepted values: `admin`, `maintainer`, `observer`, `observer_plus`,
  `technician`, `null`) — this is entirely an IdP-side mechanism, not a
  Fleet-side mapping table: two Okta groups ("Fleet Admins", "Fleet Observers")
  are assigned to the Okta SAML app, and an attribute statement emits `admin`
  or `observer` from group membership (admin wins if a user is in both,
  which avoids Fleet silently taking the last role value it is sent), and
  `unassigned` otherwise: Fleet rejects that invalid value, so a user who
  reaches the app without either group (for example by a direct assignment)
  cannot sign in instead of keeping or getting a role. The Okta
  side is Terraform (`okta/`, separate state, applied locally, never from CI),
  except **group membership, which is never managed by Terraform** and is set
  by hand in the Okta console. Per-team role mapping
  (`FLEET_JIT_USER_ROLE_FLEET_<team_id>`) is possible later but needs the
  numeric team ID Fleet assigns once the "Workstations" team exists — a
  deliberate follow-up, not part of this pass, to avoid a chicken-and-egg
  with team creation.
- **End user SSO (Task 20)**: separate from admin SSO. Device owners
  authenticate with a second Okta app (`okta/enduser.tf`: the
  `/mdm/sso/callback` URL, NameID mapped to email, the display name as `name`,
  Entity ID `fleet-end-users` as in Fleet's own setup) during enrollment, so
  each host carries a verified IdP identity. Only members of the
  "Fleet Device Users" group (set by hand) can sign in to it. Fleet requires
  two IdP apps if both are used; roles and JIT apply only to the admin side.
  Fleet gets it through GitOps (`org_settings.mdm.end_user_authentication`),
  and the Workstations fleet requires it
  (`controls.setup_experience.enable_end_user_authentication`). The server
  enforces it for every fleetd enrollment
  (`FLEET_MDM_ALLOW_ORBIT_END_USER_AUTH_BYPASS=false` in `fleet.tf`), so an enroll
  secret alone can't enroll a host without the sign-in, and installers built with
  `--bypass-end-user-auth` are refused.
- **Break-glass account**: one Fleet global admin created via
  `fleetctl setup` — Fleet's first-run bootstrap, immediately after the first
  deploy (a fresh Fleet has no users, and `fleetctl user create` needs an
  existing session) — password auth, not SSO-linked, *before* SSO is
  enabled. Fleet allows password-auth and SSO-auth users to coexist, so this
  account stays reachable at `/login` after SSO is turned on. Credentials go
  in my personal password manager — deliberately *not* AWS Secrets
  Manager, so an IAM/AWS-side problem can't also lock out the break-glass
  path. JIT provisioning has no effect on this account since it isn't
  SSO-authenticated. **MFA (enabled 2026-10-04, after SSO was proven)**: it's the one account
  protected by a password alone (SSO users get the IdP's own MFA), so it can get
  Fleet's email-based MFA (Premium, needs SMTP — provided by the SES addon).
  Enabled only *after* SSO is verified as a second way in, because MFA users
  can't use `fleetctl login` and a mail failure would otherwise lock out the
  only account. The AWS account's SES is in the sandbox, so the recipient
  address must be a verified SES identity, created outside Terraform so it
  survives the SES module's teardown (or request SES production access). If
  MFA is skipped, the residual risk is a single-factor admin behind a long
  random password and the WAF.
- **GitOps API user**: separate API-only Fleet user (`--api-only`, created
  by the break-glass admin; its non-expiring token is printed once) with the
  `gitops` role, scoped to CI use only — distinct from the break-glass admin. Also
  unaffected by JIT provisioning for the same reason.

## Device enrollment

- **Windows**: `enable_windows_mdm = true` plus
  `controls.windows_mdm_enabled: true` in GitOps. Requires a
  WSTEP identity certificate/key pair (self-signed RSA-4096, generated once
  with `openssl`) stored in the `addons/mdm` `fleet-scep` secret in AWS
  Secrets Manager. The pair must be backed up: replacing it permanently
  loses escrowed BitLocker keys.
- **macOS**: free Apple APNs cert (via Apple ID, annual renewal). Fleet
  generates the SCEP CA and APNs key itself and stores them encrypted in its
  database (surviving teardown via the Aurora snapshot + the externalized
  Fleet private key); the admin generates the CSR with
  `fleetctl generate mdm-apple`, gets the cert from Apple's Push Certificates
  Portal and uploads it in the Fleet UI — no AWS secret involved. The CSR is
  signed by fleetdm.com using the logged-in admin's email, which may need to
  be a non-personal domain. ABM/DEP is not configured (manual/QR enrollment
  only).
- **Linux**: `fleetd` agent enrollment via the team's enroll secret. No MDM
  cert needed.

## AWS infrastructure

Built from `github.com/fleetdm/fleet-terraform`, region `us-east-1`. Uses the
**root module directly** — the single most "default" way to consume this
codebase, matching Fleet's own reference example almost verbatim. One
module call provisions the VPC, Aurora, Redis, ALB, and ECS together,
wiring subnets, connection info, and security groups automatically. Two
earlier drafts of this design used progressively more customized entry
points into the same module family (first `byo-db` for a hand-rolled plain
RDS instance, then `byo-vpc` with a separately hand-written VPC) — both
existed only to support configurations this design no longer uses (plain
RDS instead of Aurora; NAT-off with public-subnet Fargate). With Aurora and
NAT both back, nothing justifies the extra layer anymore, so this reverts
to the root module and drops ~90 lines of Terraform that were re-specifying
the module's own default CIDR ranges, subnet layout, and NAT settings
verbatim.

**Why the reversal from the original cost-cut version**: nearly every
per-hour-billed resource here (RDS, Redis, Fargate, NAT, ALB) was sized down
specifically to minimize an *always-on* monthly bill. But my actual
usage pattern is intermittent — running mostly evenings/weekends via full
`terraform destroy`/`apply` cycles (see Teardown tooling below), not
continuously. Under that pattern, the delta between the cheap and the
"real"/recommended sizing shrinks to a few dollars a month, so there's
little reason to carry the operational downsides of the cheapest tier
(RDS memory headroom risk, no defense-in-depth on the network egress path)
just to save single-digit dollars. High-availability features (replicas,
failover, redundant tasks) are a separate, deliberately-skipped axis — see
Non-goals above.

| Component | Decision |
|---|---|
| VPC | 3 AZs (module requirement for subnet groups; us-east-1a, 1f and 1c, chosen when Aurora was `db.t4g.medium`, orderable only in 1c and 1f; see the plan's Task 3); public, private, database, and elasticache subnets. **NAT Gateway restored** (single gateway, module default) — Fargate now runs in a private subnet with egress via NAT, not a public subnet. |
| Database | **Aurora MySQL** via the root module's built-in `rds_config`, engine pinned in `fleet.tf` (checked against Fleet's minimum MySQL version on each upgrade; the daily check opens a pull request for a newer minor version), `db.t3.medium` (`db.t4g.medium` until repeated capacity failures; see the plan's Task 3), single instance (`replicas = 1` — the total instance count in the root module, so one writer and no reader; see Non-goals), 7-day backup retention |
| Cache | ElastiCache Redis, `cache.t4g.small`, `cluster_size = 1` (no failover) |
| Compute | ECS Fargate, `cpu = 512`, `mem = 4096` (4GB required for vulnerability scanning, which stays **on**), `autoscaling.min_capacity = 1`, `max_capacity = 2`. Task now in a **private subnet**, NAT for egress, security group still only allows inbound from the ALB's security group. |
| Image | `fleetdm/fleet`, pinned to a release tag in `fleet.Dockerfile`; the daily release check (`fleet-checks.yml`) opens a pull request that upgrades to a newer release within a day of it (the `quay.io` mirror is the fallback if Docker Hub rate limits ever bite) |
| ALB | Public, HTTPS via ACM (DNS-validated), target group → Fargate task |
| WAF | A Web ACL written in `waf.tf`, not Fleet's `addons/waf-alb` (which cannot express "allow only one country"): default block, an `allow-us` geo rule, and ahead of it an `allow-ci-header` rule that admits requests carrying a secret `x-fleet-ci` header, so GitHub-hosted runners outside the US can reach Fleet (Fleet still requires an API token). Geo-based only, not an AWS Managed Rule Group; it does not provide signature-based protection against SQLi/XSS-style attacks |
| MDM | `addons/mdm` — one `fleet-scep` secret holding the Windows WSTEP pair (Apple MDM is configured through the Fleet UI, `enable_apple_mdm = false`). Two-phase: secret created empty, populated, then wired into the task (an empty secret referenced by the task would fail to start). **Excluded from teardown** — see Teardown tooling. |
| Monitoring | No standalone CloudWatch-alarm addon for the stack. A read-only health scan (`scripts/health-scan.sh`, which CI runs after every `up` and after an apply on merge that changed something, telling the review what it follows and when that finished, so the change's own effects aren't flagged; plan Tasks 21 and 30), what CI opens (a failed teardown, kept snapshots, a newer Fleet release, a health scan outside the baseline), and the nightly timer's two CloudWatch alarms, emailed through SNS (`nightly.tf`). Grafana alerting on the same metrics is planned, not built (see Dashboard; plan Task 17) |
| Email | `addons/ses` — outbound mail for invites and break-glass password reset |
| Secrets | AWS Secrets Manager: Aurora password (module-managed), the Windows WSTEP pair (module-managed secret, persisted across teardown), Fleet server private key (created **outside** the Fleet module specifically so it survives `module.fleet` being destroyed — see Teardown tooling). AWS-managed KMS keys (no CMKs) throughout. |
| License | `FLEET_LICENSE_KEY` supplied as an environment variable on the ECS task, from the gitignored `terraform.tfvars` (a GitHub secret in CI) |
| Terraform state | S3 backend with native locking (`use_lockfile = true`) — no DynamoDB table; `dynamodb_table` was deprecated in Terraform 1.11 in favor of S3's own conditional-write locking |

### Sizing compared with Fleet's defaults and guidance

Fleet's root module defaults suit a production deployment, and Fleet's own
[reference architectures](https://fleetdm.com/docs/deploy/reference-architectures)
start at "up to 5,000 hosts". This homelab has about ten hosts, so it uses the
same building blocks at a much smaller scale. Each difference is an input to
Fleet's module (`fleet.tf`), not a change to the module itself.

| Component | Fleet module default | Fleet's smallest published tier (≤ 5,000 hosts) | This homelab (~10 hosts) |
|---|---|---|---|
| Region | us-east-2 (its `vpc.azs` default) | — | us-east-1; any region works |
| Availability zones | 3 | — | 3 |
| NAT Gateway | one, shared | — | one, shared (default kept) |
| Fleet server (Fargate) | 512 CPU / 4 GB; autoscaling 1–5 tasks at 80% CPU or memory | 6 tasks, 1024 CPU / 4 GB | 512 CPU / 4 GB; autoscaling 1–2 tasks |
| Aurora MySQL | `db.t4g.large`, 2 instances (writer and reader, automatic failover) | `db.t4g.medium`, 2 instances | `db.t3.medium` (same 2 vCPU / 4 GB as `db.t4g.medium`), 1 instance |
| Redis | `cache.m5.large`, 3 nodes | `cache.t4g.small`, 3 nodes | `cache.t4g.small`, 1 node |
| MySQL connections per task | — | `FLEET_MYSQL_MAX_OPEN_CONNS=10` | 10 |

**Why this doesn't hurt the experience at this scale:** one Fleet task and
one database instance of the size Fleet recommends for up to 5,000 hosts are
far more than ten hosts need (the health scan in plan Task 21 saw Aurora
average 13% CPU and the Fleet task 3%). The 4 GB of task memory is kept on
purpose, for vulnerability processing. Autoscaling still exists: it can add a
second task under load.

**What it gives up is resilience, not speed:** no Aurora reader to fail over
to, a single Redis node, and a single Fleet task, so a zone failure or a task
replacement means a short outage, and nothing is multi-region (Fleet's module
does not do multi-region; it would be a second deployment). For a homelab the
recovery plan is to rebuild from the snapshot. These choices are most of the
reason the stack costs about $200 a month when left running instead of
several times that, and each one is a single input to turn back up (see
Non-goals).

### DNS / TLS

My domain's DNS is hosted on Cloudflare. A Route 53 hosted zone is
created just for the `fleet.<domain>` subdomain; Terraform (`cloudflare.tf`)
adds 4 NS records in Cloudflare to delegate only that subdomain to Route 53 —
the rest of the domain stays on Cloudflare, untouched. The Cloudflare part is
optional: with `cloudflare_zone_name` left empty, the same 4 NS records are added
by hand once at any other DNS provider, from the `fleet_name_servers` output
(the Route 53 zone survives teardowns, so they stay valid). ACM validates the
certificate against the Route 53 zone. Fleet is **not** proxied through
Cloudflare's CDN (NS records can't be proxied regardless, and proxying the
`fleet` subdomain itself would be a bad fit for Fleet's long-lived
connections — live queries, MDM check-ins, software installer downloads).

## GitOps

The `fleetdm/fleet-gitops` starter repo is deprecated — scaffolded instead
via `fleetctl new` into a new repo (`fleet-homelab-gitops`), pushed to
GitHub.

- `default.yml` (repo root) — org-wide settings, including
  `org_settings.sso_settings` for Okta, global enroll secret, and
  `controls.windows_mdm_enabled`.
- `fleets/workstations.yml` (scaffold's current layout; older docs say
  `teams/`) — a single fleet covering all my devices
  (Windows/macOS/Linux); one fleet is sufficient at this scale. The scaffold's second
  `personal-mobile-devices` fleet is deleted. Note `default.yml` containing
  `org_settings` makes the workflow delete any Fleet not defined in the repo.
- GitHub Actions workflow (from the `fleetctl new` scaffold; the release
  review diffs Fleet's template on each upgrade): push to `main` → apply; pull request → dry-run
  only, with `pull_request`, so only this repo's own branches get the Fleet secrets (forks and
  Dependabot skip it); a manual run → drift correction (no schedule). `fleetctl`
  is the server's exact release, downloaded from GitHub and checksum-verified. Fleet's
  `/fleet-gitops` Claude skill is in the repo, limited to dry runs.
  Every run first checks Fleet's `/healthz`; when the stack is torn down it
  skips with a warning instead of failing. Each `up` starts a run, so changes
  merged while the stack was down are applied after the rebuild (see Remote
  execution).
- **GitOps mode is on** (`org_settings.gitops.gitops_mode_enabled`): the
  UI is read-only for what the repo manages, since anything made there would be
  deleted by the next run. `repository_url` comes from the workflow, so a fork
  points to itself. No UI exceptions beyond Fleet's default:
- Enroll secrets are not in Git: Fleet's GitOps excepts them by default
  (`gitops.exceptions.secrets: true`) and they are managed in Fleet.
- Repo secrets: `FLEET_URL`, `FLEET_API_TOKEN` (the GitOps-role API user),
  `FLEET_OKTA_METADATA_URL`, `FLEET_END_USER_OKTA_METADATA_URL`,
  `FLEET_IDP_IMAGE_URL`, and `FLEET_CI_HEADER` (the WAF's `x-fleet-ci`
  value). The Okta values and the logo URL are forwarded through
  the workflow's `env:` block, which only forwards `FLEET_URL` and
  `FLEET_API_TOKEN` by default.

## Logging

Two separate log streams, not one:

- **Server logs** (Fleet's own operational stdout/stderr) — already handled
  by the module's default `awslogs` CloudWatch driver on the ECS task.
- **Osquery result/status logs** (device telemetry — the actual data enrolled
  hosts send back) — **planned, not built** (plan Task 12): routed via
  `addons/logging-destination-firehose` to dedicated S3 buckets
  (osquery-results, osquery-status, audit), not left on ephemeral container
  storage. Chosen over the simpler `stdout`-into-the-same-CloudWatch-group
  option because I want durable, queryable, longer-retention storage
  (Athena-queryable later) rather than the cheapest path. Until then they go
  where the module's defaults send them.

## Budget alerts

One `aws_budgets_budget` (COST type, monthly), notifying
the configured budget-alert email address (a gitignored variable, since this repo is public) at every $10 of actual spend from $10 to $100 (ten alerts) against a
$100/mo target: well above the expected ~$15/mo, so in practice the alerts
catch a stack left running (about $6.45 a day), as a backstop to the nightly
teardown. Budget data refreshes only a
few times a day, so this is a within-a-day alarm, not a real-time one. Budgets
without actions are free.

## Cost

The stack is built to be torn down when not in use, so there are three
numbers: what it costs while it runs, what is left while it is down, and the
monthly average that results.

**While running** (`us-east-1` prices, matching what this stack is billed;
hourly items × 730 hours):

| Item | Rate | Per day | Per month |
|---|---|---|---|
| Aurora MySQL `db.t3.medium`, one instance | $0.082/h | $1.97 | $59.86 |
| Aurora I/O and storage (light use) | ~$0.009/h | ~$0.21 | ~$6.40 |
| NAT Gateway | $0.045/h | $1.08 | $32.85 |
| NAT Gateway data processed (light use) | $0.045/GB | ~$0.12 | ~$3.50 |
| Fargate, 0.5 vCPU and 4 GB | $0.0380/h | $0.91 | $27.75 |
| ElastiCache `cache.t4g.small`, one node | $0.032/h | $0.77 | $23.36 |
| Application Load Balancer | $0.0225/h | $0.54 | $16.43 |
| Public IPv4 addresses (NAT Gateway plus three for the load balancer) | 4 × $0.005/h | $0.48 | $14.60 |
| WAF (one Web ACL, two rules) | $7/month | $0.23 | $7.00 |
| Data transfer, CloudWatch logs (light use) | — | ~$0.08 | ~$2.40 |
| Secrets Manager (three secrets while up) | $0.40/secret/month | $0.04 | $1.20 |
| Route 53 hosted zone | $0.50/month | $0.02 | $0.50 |
| **Total** | **~$0.27/h** | **~$6.45** | **~$196** |

Fixed by the resources: everything priced per hour. Estimated from light
homelab use: Aurora I/O, NAT data, data transfer and logs, which grow with
enrolled hosts and traffic. Also while up: SES (cents), and, once built
(plan Task 12), Firehose for osquery logs (under $1/mo at 10 hosts; $0.029/GB
with each record rounded up to 5 KB).
The public IPv4 charge, which AWS added in 2024, is easy to miss: it costs more
than the WAF.

**While torn down:** about **$1.40/mo (about $0.05/day)**. What stays: the
Route 53 zone ($0.50), two secrets (the Fleet server key and the MDM secret,
$0.40 each), the two newest Aurora teardown snapshots (storage for a small
database, cents), and the S3 buckets (state, software installers, IdP logo;
cents). Free: the ACM certificate, the SES identity and the budget. Okta's
Integrator Free Plan and GitHub Actions on public repos cost nothing.
A pre-upgrade snapshot (`fleet-homelab-pre-upgrade-*`, `docs/upgrading-fleet.md`)
costs the same as a teardown snapshot (cents a month) until it's deleted by hand:
`down.sh` doesn't prune it.

**Always on, whether the stack is up or not:**

| Item | ~$/month |
|---|---|
| What the teardown leaves (above) | $1.40 |
| End-user SSO (a second Okta app); Apple push certificate | $0 |
| Nightly timer: EventBridge Scheduler, Lambda, two SSM parameters, SNS email, two alarms (one call a night stays in the free tiers) | ~$0 |
| **Total** | **~$1.40 (about $0.05/day)** |

**Claude API:** the release review and the health scan after `up` or a change going live (see Remote
execution) bill the Claude API separately, in a workspace capped at $10 a month;
expected well under $1 a month, since one runs once per Fleet release and the
other once per `up` (about 10,000 tokens, a few cents).

**Average:** at roughly one weekend a month of use (~7% uptime, about 50
hours):
- 50 × $0.27 + ~$1.40 ≈ **$15/mo**.

The hourly cost while up stays about $0.27; left running for a whole month,
everything comes to about $207.

Each extra hour up adds about $0.27; each full day left running adds about
$6.45. A stack left running is capped at about a day: the nightly
check (see Remote execution) tears it down if it's still up, so forgetting
costs at most about $6.45, not $207.

This is essentially the original, pre-cost-cut sizing — see the "Why the
reversal" note above. It only makes sense given the intermittent usage
pattern; **do not run this continuously** without revisiting sizing.

### Teardown tooling (`up` and `down`)

My actual usage pattern is intermittent — evenings/weekends only —
so **`up`/`down` (full teardown) is the only mode**. There is no
idle/resume pause: Redis, the ALB, WAF and the NAT Gateway have no
"stopped" state, so pausing only Fargate and Aurora compute saves little,
and only `up`/`down` removes their cost. `up` is always started deliberately,
from my laptop (`scripts/up.sh`) or from the infra repo's GitHub Actions
workflow (see Remote execution), which runs the same scripts; so is `down`,
except that a nightly check tears down a stack left up overnight (an
EventBridge Scheduler schedule and a Lambda function start it, `nightly.tf`).

**How long it takes** (measured on CI runs): `up` about **22 minutes**, `down`
about **18–20 minutes**. Aurora dominates both: restoring the cluster and
creating its instance on the way up, the snapshot and the deletion on the way
down; the NAT Gateway and the migrations task add a few minutes.

**`down`** (`scripts/down.sh`, asks for `destroy` to confirm; in CI the
`confirm` input):
1. Takes an Aurora **cluster** snapshot, `fleet-homelab-teardown-<time>`, and
   waits until it is available.
2. Runs a targeted `terraform destroy` of the expensive part: `module.fleet`
   (VPC with the NAT Gateway, Aurora, Redis, ALB, ECS), the migrations runner,
   the WAF Web ACL and the DNS alias record.
3. Deletes the Container Insights log group, which AWS re-creates as the
   cluster shuts down (left behind, it breaks the next `up`).
4. Deletes older teardown snapshots, keeping the newest two.
5. Checks that no ECS cluster, Aurora, Redis, load balancer, NAT Gateway,
   tagged VPC or WAF Web ACL is left, and fails if one is.

**`up`** (`scripts/up.sh`):
1. Finds the newest teardown snapshot through the AWS API (so it works the
   same on a fresh CI runner) and restores Aurora from it; `--fresh` starts
   with an empty database instead.
2. Plans and applies, retrying once on a known IAM propagation race
   (`scripts/tf-apply.sh`).
3. Waits for the ECS service to settle and checks `/healthz` and `/` (200 on
   `/` means the data came back; a redirect to `/setup` means an empty
   database).
4. Starts a run of the GitOps repo's workflow, so Fleet's configuration from
   `main` is applied straight after the rebuild.
5. Starts the health scan (`fleet-checks.yml`; from a terminal `up.sh` does it,
   in CI the apply job does).

**What survives a teardown**, and why:
  - **The database**, through the snapshot: hosts, policies, query results,
    users (including the break-glass admin and its MFA setting) and Apple MDM
    state.
  - The Fleet server's private-key secret (used to encrypt sensitive data at
    rest in the DB) is created and owned outside `module.fleet`, specifically
    so destroying that module doesn't destroy the key — a rebuilt server
    with a *different* key couldn't decrypt data restored from the Aurora
    snapshot.
  - `module.mdm` (the `fleet-scep` secret holding the Windows WSTEP pair) is
    deliberately **not** in `down`'s destroy targets — losing it would lose
    access to BitLocker keys escrowed under that certificate.
  - The software-installers bucket lives outside `module.fleet` (the module's
    own bucket is `force_destroy = true` and would be wiped on teardown);
    the task role is granted access via `extra_iam_policies`.
  - The Route 53 zone and ACM certificate (so the nameserver delegation and
    the certificate stay valid), the SES identity (avoids re-verification),
    the Terraform state bucket, the IdP logo bucket and the budget.
  - Redis needs none of this — it's cache/live-query pub-sub, not durable
    app state, so losing it on teardown is fine.
  - The VPC (including NAT Gateway) is destroyed and recreated each cycle
    too — it's part of the same root module call as everything else, so
    `-target=module.fleet` handles it with no separate targeting. Nothing
    durable lives inside it.

## Remote execution (GitHub Actions, OIDC, GitHub-hosted runners)

`up`/`down` are triggered via a `workflow_dispatch` GitHub Actions
workflow in the infra repo (pull requests run `plan`; see below), runnable from GitHub's UI, its mobile app, or
`gh workflow run` from anywhere — not tied to my laptop. The infra
repo is **public** (a portfolio piece), so the workflow runs on
**GitHub-hosted runners** (pinned to `ubuntu-24.04`), which are free and unlimited
for public repos. A self-hosted runner (the original design: an LXC
container on my Proxmox server) was dropped because GitHub
explicitly warns against self-hosted runners on public repos — a fork pull
request can modify the workflow and execute code on the runner, which would
be a machine on the home network. A hosted job is a throwaway VM with no
route to the LAN, and everything Terraform touches (AWS, Cloudflare, Fleet)
is a public API, so nothing is lost. GitHub's OIDC identity token is minted
server-side either way, so the "no long-lived AWS keys" property is
unchanged.

**Public-repo security model.** Only the owner has write access, so only
the owner can merge, approve, dispatch workflows or push branches. Anyone
can open a PR from a fork, but fork PRs get no Actions secrets and a
read-only token, and outside-collaborator workflow runs require approval.
Secret scanning with push protection is on, Actions permissions are
read-only by default, third-party actions are pinned to commit SHAs, and
`main` is protected by a ruleset with no bypass, not even for the owner:
every change, docs included, goes through a pull request whose
`terraform-lint` and `terraform-plan` checks pass (the GitOps repo likewise
requires its `fleet-gitops` and `gitops-lint` checks). Dependabot keeps actions, providers, modules and
the Terraform version current (the last through `.github/terraform/Dockerfile`, a
one-line `FROM hashicorp/terraform:<version>` the workflows read, since a version
passed to `setup-terraform` isn't something Dependabot can update), and its pull
requests get a plan too. Nothing personal or secret is committed:
the commit author is the GitHub noreply address, and the budget-alert email,
license key and Cloudflare token live only in gitignored `terraform.tfvars`
and GitHub secrets. The AWS trust policy is the second lock: the apply role
only trusts runs on `main` in this repo's immutable ID, which only a merge, a
manual run or the nightly timer's GitHub App (which the workflow forces to the
nightly check) can start.

**The trust policy uses GitHub's newer immutable subject-claim format**
(`repo:OWNER@OWNER-ID/REPO@REPO-ID:...`), not the older name-based one —
checked during execution: any repository created after
July 15, 2026 gets this format automatically (verified against GitHub's
own changelog), and this repo is created fresh. The numeric owner/repo IDs
don't exist until the repo is actually pushed to GitHub, which is why the
infra repo gets pushed to GitHub as this task's *first* step rather than
its last — an ordering an earlier draft of this design got backwards.

**Merging applies, while the stack is up.** Every `.tf` change is reviewed
before it takes effect: opening a PR runs `terraform plan` and posts the output
as a comment (mirroring the dry run the GitOps repo has for Fleet config), so
merging to `main` is an informed decision. The plan first waits for a running
`up`/`down` to finish, so it never shows a half-built or half-torn-down stack. On merge, the `apply-on-merge` job
plans `main` again and applies it if the stack is up (the state holds
`module.fleet`). While the stack is down, applying `main` would build the whole
stack, so it applies only the changed resources that survive a teardown (everything
but `scripts/stack-targets`, the list `down.sh` destroys: the nightly timer and its
alarms, the budget, DNS, secrets, buckets), through a targeted plan, and applies
nothing if that plan would still touch the stack; the next `up` applies the rest. It waits for a
running `up`/`down` to finish (before signing in to AWS), and every plan and
apply waits up to 15 minutes on Terraform's state lock rather than failing, so they never overlap; if the stack went down meanwhile
(its plan would create the ECS cluster or the database), it applies nothing. **A data-loss guard** sits in that check: if the plan would destroy
or replace a resource that holds data or identity (the Aurora cluster, a
Secrets Manager secret, an S3 bucket, the Route 53 zone, the ACM certificate,
the SES identity or the Fleet server key), the comment opens with a caution
listing them and the check fails. Accepting it on purpose takes the
`allow-destroy` label on the pull request. The apply on merge runs the guard
again on its own plan and stops unless the merged pull request had the label.
The guard covers these plans only: `down` still destroys the
cluster after its snapshot, by design, and `prevent_destroy` (the server key,
the installers bucket) still has to be removed in code first. Two IAM roles serve this, not one: an **apply role**
(assumable only by a run on `main`) for `up`/`down` and the apply on merge,
and a **read-only plan role** (assumable only from the `pull_request` context)
for the PR checks — a PR workflow runs the file from the PR's own branch, so it
gets no write access. A third, **read-only scan role** (also only from `main`)
allows just the calls the health scan and the daily Aurora version check make (Logs Insights queries only on
Fleet's log group), so the job that sends the scan to Claude never holds the
apply role. The apply role is scoped by AWS service (EC2/VPC, RDS,
ElastiCache, ECS + Application Auto Scaling, ELB, WAFv2, CloudWatch/Logs, SES,
Route 53, ACM, Firehose, Budgets, and, for the nightly timer, Lambda,
EventBridge Scheduler and SNS on `fleet-homelab-*` only), with Secrets Manager limited to `fleet*`
secrets, S3 limited to this project's buckets (`fleet-homelab-*` and the ECS
module's `fleet-software-installers-*`), KMS use limited by `kms:ViaService`,
and IAM *write* limited to the roles the stack creates, **by exact name**
(`local.ci_managed_roles` in `oidc.tf`: Fleet's `fleet-role` and
`fleet-execution-role`, and the nightly timer's function and scheduler roles), and to
managed policies named `fleet*` or `terraform-*` (the AWS provider's generated name
for the MDM and SES addons' policies). `iam:PassRole` passes each of those roles only
to its own service: Fleet's to ECS tasks, the timer's to Lambda and Scheduler. A new
role in the stack must be added to that list. Explicit `Deny`s close the escalation paths a service-level
allow list leaves open: changing any of the CI roles or their policies (so changes to
`oidc.tf` are applied locally by an admin, never by CI), `sts:AssumeRole`
(same-account role trust needs no identity-policy allow), attaching a
fully-broad managed policy, and `ec2:RunInstances` (the stack is Fargate-only).
No IAM-user or OIDC-provider write actions are granted at all. An independent
review found the first draft — broad IAM write on `*` with only
`AttachRolePolicy` denied — let a compromised token rewrite its own policy or
any role's trust policy and become admin; the above closes that.

This is *scoped*, not formally least-privilege: within each service, actions
are still broad (`rds:*`, `ecs:*`), and one residual remains. A compromised
apply token can't create a new role, but it can still widen Fleet's own task or
execution role (CI has to manage their policies to deploy Fleet) and run code as
it in an ECS task it defines. Closing that needs a permissions boundary required
on every role CI creates, and Fleet's module creates its execution role with no
`permissions_boundary` input (asking Fleet for one is on the list, plan Task 42 Step 4). It can also read the `fleet*` secrets and the
state. The mitigation that fits is the trust policy — only a run on `main` of
this single-owner repo (a merge, a manual dispatch, or the nightly timer's app,
forced to the nightly check) can assume the role — with an optional
stronger gate (a GitHub Environment with a required reviewer) not built here.
It would need revisiting in any shared or production account.

**AI assistants and review.** Both repos have an `AGENTS.md` with the rules any
AI assistant or reviewer must follow, and a review checklist against named
standards (AWS Well-Architected and CIS for the infra; CIS, NIST mSCP, DISA STIG
and Microsoft baselines for the endpoint configuration in the GitOps repo). An
optional workflow asks Claude to review each pull request using the owner's
Claude subscription. It skips without that token, is never a required check, can
only read the repo and comment, and can be swapped for another reviewer or
removed (see `docs/github-setup.md`).

**Claude's review of a new Fleet release.** The daily release check runs in its
own workflow (`fleet-checks.yml`, job `fleet-release`, noon Chicago time), apart from the
teardown, so a teardown neither delays nor skips it. When it opens or updates its upgrade pull request, the same job sends Claude the
release notes for every version in between, the diff of Fleet's `fleetctl new`
GitOps template between the tags, and both repos' configuration files, in one
request with no tools. Claude sorts what it finds into Breaking, Must change,
Deprecated (still works), New and relevant, and Check before merging (what the files
can't show), with a ✅ / ⚠️ / ❌ verdict (⚠️ only when the repos need an edit), and
the job puts it in the pull request's body, once per upgrade (a marker in the body records
which versions were reviewed). The review has a line for each release in between and
each of its "Changes that may require action" items, and a pull request that supersedes
older ones carries their reviews, folded, since a fresh review of a longer range can
leave out what they found. The pull request is opened by a GitHub App (Contents and
Pull requests write, this repo only), so its checks run; the app's token is made after
the review, in the last step only. To complete the upgrade, the owner merges that pull request: with the stack up, the apply
on merge snapshots Aurora (`fleet-homelab-pre-upgrade-*`) before applying a change to
`fleet.Dockerfile`. It runs on the Claude API, signing in through
workload identity federation: the job's GitHub identity token, issued only to
runs on `main` by the Console's federation rule, is exchanged for a token that
lasts 10 minutes, in a workspace with a $10 monthly spend limit. The job has no
AWS role and no Terraform secrets, posts only Claude's text (with `@mentions`
broken), and a failed review only warns. Expected cost: about 10,000–50,000
input tokens a review, $0.05–0.50 at Opus prices, a few reviews a month.

**Aurora upgrades.** A second daily job, `aurora-release`, compares `engine_version` in
`fleet.tf` with the minor versions AWS offers as an upgrade from it, for the same instance
class, and opens one pull request for the newest through the same GitHub App
(`aurora-release-<version>`, no Claude review). Major versions are left to a planned change.
It reads AWS's version lists with the scan role, in its own job, so the job that handles
Fleet's release notes still has no AWS role. The apply on merge snapshots Aurora before a
plan that changes its engine version, as it does for Fleet.

**Health scan after `up`.** A successful `up`, and an apply on merge that changed
something (once ECS has rolled it out), start the scan in `fleet-checks.yml`
(`action=scan`, which can also be run by hand), whose `health-scan` job runs `scripts/health-scan.sh` with the
scan role and sends its report with the baseline
(`.claude/skills/health-scan/baseline.md`) to Claude, through the same
federation and the same helper (`scripts/claude-message.sh`), in one request
with no tools. Both go to the run's summary; a verdict other than ✅ opens an
issue, which a clean scan closes. The report is public, so the scan masks
hostnames, the account ID, ARNs, email and IP addresses, UUIDs and
token-shaped strings; Claude's text has mentions, links, URLs and HTML broken,
and only its first line counts as the verdict. It's a separate
run, and every step only warns on failure, so the scan never fails an `up`.

**Starting the GitOps run after `up`.** A workflow's own token is limited to
its repo, so the infra workflow cannot start the GitOps repo's workflow with
it. A private **GitHub App** fills that gap: created on the owner's account,
with one permission (Actions: read and write) and installed on the GitOps repo
only. Before `up`, the job uses the app's client ID and private key (two
secrets) to get an installation token limited to that repo and Actions write,
revoked when the job ends. Chosen over a fine-grained personal access token,
which expires and is tied to a user; the app's key does not expire and can do
nothing beyond starting workflows in one repo. The step is best effort: if it
fails, the rebuild still succeeds with a warning, and the next push, `up` or
manual GitOps run catches up.

## Dashboard (Grafana) — optional, planned

**Planned, not built (plan Task 17).** **Self-hosted Grafana OSS on my Proxmox
host**, not in AWS (chosen 2026-10-17; it replaced an Amazon Managed Grafana
design that cost about $9/month whether used or not). A `grafana/` folder would
hold what's needed to run it anywhere Docker runs: a Compose file with the
image pinned, provisioned data sources and alert rules, and the dashboards as
code. It is **optional**: the main stack, `up`/`down` and CI never reference it.

- **Always on, at home.** It runs in a small LXC container on the LAN, with
  no inbound access from the internet. While the stack is down, CloudWatch
  history (15 months) stays visible and the Fleet panels show no data.
- **No stored AWS credentials.** It reads CloudWatch with temporary
  credentials from **IAM Roles Anywhere**: the host holds an X.509
  certificate from a small private CA, which `aws_signing_helper` (a
  `credential_process`) trades for a session on one read-only role. The
  trust anchor, profile and role are the only AWS parts, free, and applied
  locally. A read-only access key kept only on the host is the fallback if
  Roles Anywhere proves not worth it.
- **Sign-in:** Grafana's local admin, on the LAN. Okta sign-in through OIDC
  is optional later (SAML is Grafana Enterprise only).
- **Data sources:** CloudWatch (ALB, ECS, Aurora and Redis metrics) and
  Fleet's REST API through the Infinity plugin, using a read-only,
  API-only Fleet user's token, kept in the host's `.env`, never in the repo.
- **Alerting:** Grafana's own contact points (a push service such as ntfy
  or Pushover, or SMTP through my own mail provider), so alerts need no AWS
  credentials. Rules treat no data as OK, because a torn-down stack is the
  normal state.

**Up/down status board first**: the dashboard's main job is showing at a
glance whether each part of the Fleet stack is up — a Fleet `/healthz`
probe, ALB healthy/unhealthy targets, Fargate running task count, and Aurora
and Redis activity (no data = down). Because the stack is torn down most of
the time by design, a red board usually means "torn down on purpose".

## Repositories

- **`fleet-homelab-infra`** (this repo) — Terraform config referencing the
  `fleet-terraform` root module and addons, the separate `okta/` root for the
  Okta side (applied locally), the
  `up`/`down` operational scripts, the nightly timer's function (`lambda/`), and three GitHub Actions workflows: `claude-review.yml`
  (the optional pull request review), `fleet-checks.yml`
  (the daily Fleet release check, which opens an upgrade pull request with Claude's review, and the health scan) and
  `terraform.yml` ( `lint` and `plan` on pull requests, `apply-on-merge` on
  merges, `apply` for on-demand up/down and a nightly check (started at 3am
  Chicago time by an AWS timer, `nightly.tf`: EventBridge Scheduler, a Lambda
  function and a GitHub App that can only start the check, with alarms emailed
  when it fails or isn't called; it acts until 7:59am Chicago time, and only
  reports, in an issue, if it starts later: by hand, or a late timer run) that tears the stack down if it was left up and keeps an
  issue listing kept snapshots older than 14 days; a failed `down` of either kind opens an issue
  that the next successful one closes, and a nightly check that fails before its teardown opens
  one that a later check finding the stack down closes, through `scripts/notify-issue.sh`) with
  a shared setup action, that
  drives them remotely.
- **`fleet-homelab-gitops`** — `fleetctl new` scaffold, pushed to its own
  GitHub repo, driving Fleet server config via GitHub Actions.
