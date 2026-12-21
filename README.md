# template-terraform-gcp-cloudrun

A **GitHub template repository** — the infrastructure-as-code archetype for provisioning secure, observable GCP infrastructure for containerised web applications.

When used with the **workshop-platform-eng** provisioning workflow:

1. The platform creates a new repository from this template, named `{app-name}-infra`.
2. The platform runs `tofu plan` and `tofu apply` against this infrastructure code.
3. The provisioned infrastructure (Cloud Run service, VPC, Serverless VPC Access, Identity-Aware Proxy, load balancer, autoscaling, etc.) is deployed across `dev`, `staging`, `prod` environments.

---

## Infrastructure Architecture

| Component | Description | Environment-Specific |
|-----------|-------------|----------------------|
| **Project & labels** | One shared project; every resource carries the `application`, `environment`, `managed-by` and `platform` labels and a `<app>-<env>` name prefix | Yes (one prefix and label set per env) |
| **VPC network** | Custom-mode VPC with app, services and connector subnets, Private Google Access on all of them | Yes (unique CIDR ranges per env) |
| **Firewall rules** | Logged deny-all ingress and egress, with allow rules only for the VPC subnets, Google APIs and approved destinations | All environments |
| **Cloud Router + Cloud NAT** | Outbound path to approved external destinations | All environments |
| **Cloud DNS** | Split-horizon: app FQDN record for the load balancer; VPC-private zones for internal names and `googleapis.com` | Yes (public zone record in dev, VPC-private zone in staging/prod) |
| **VPC Flow Logs** | Network traffic diagnostics on every subnet, routed by a sink to a flow-log bucket of their own and excluded from `_Default` | Yes (retention: 30/60/90 days per env) |
| **Serverless VPC Access connector** | Carries all Cloud Run egress into the VPC, where the firewall applies | All environments |
| **Load balancer** | Regional Application Load Balancer with Certificate Manager certificate and HTTP→HTTPS redirect, when `main_domain` is set | Yes (external in dev, internal in staging/prod) |
| **Cloud Run service** | Container runtime with dedicated service account, health probes, ingress restriction and all egress through the connector | Yes (CPU/memory, instance range and ingress per env) |
| **Authentication** | Identity-Aware Proxy on the service; access by assignment, plus a non-interactive end-to-end test identity | All environments |
| **Artifact Registry** | Remote repository proxying the upstream container registry, with optional upstream credentials from Secret Manager | All environments |
| **Cloud Logging bucket** | Application logs routed by a sink to a bucket of their own | Yes (retention: 30/60/90 days per env) |
| **Alert policies** | CPU high, memory high, running instance count low | All environments |
| **Cloud Trace** | Distributed tracing, sampled client-side through OpenTelemetry variables | Yes (sampling: 100 % / 10 % / 1 % per env) |
| **App Hub application** | One application per environment registering the Cloud Run service and, with `main_domain`, the load balancer forwarding rules, so they are viewed and monitored as one unit | Yes (environment and criticality attributes per env) |

---

## Resource Groups

GCP has no resource-group container below the project. All three environments
live in the same project, and what groups one environment's resources is their
**name prefix and labels**, plus an **App Hub application** per environment:

| Group | Contains | Created by |
|---|---|---|
| `<app_name>-<env>` | All resources for one environment — VPC, subnets, firewall rules, router and NAT, DNS zones, connector, Cloud Run service, service accounts, Artifact Registry repository, load balancer, application and flow-log buckets and sinks, `_Default` exclusion for the flow logs, alert policies, App Hub application | Terraform, in this repo (per environment) |
| App Hub application `<app_name>-<env>` | The environment's Cloud Run service and, with `main_domain`, its load balancer forwarding rules, registered as App Hub services | Terraform, in this repo (per environment) |
| Terraform state bucket | The Terraform state for every environment | Bootstrap script in **workshop-platform-eng** |

Labels are metadata, **not a container**: they have no lifecycle over the
resources that carry them.

- Environment resources match `application` + `environment` + `platform`
  labels and the `<app_name>-<env>` name prefix
- Resource types without labels (service accounts, firewall rules, IAM
  bindings) are identified by the name prefix alone

The App Hub application is a **view, not a container** either: it records the
environment's application-facing components with `environment` and
`criticality` attributes and optional owners, and the console aggregates their
health, metrics and logs under it. Deleting the application only unregisters
them. Its console page is the `apphub_console_url` output.

Practical implications:

- **Deletion**: removing resources is `tofu destroy`'s job, in dependency
  order. There is no container whose deletion takes an environment with it —
  deleting the project would take *every* environment and anything else in
  it.
- **Cost visibility**: labels flow into the Cloud Billing export; filter on
  `application` + `environment` for per-environment spend.
- **Access control**: IAM is granted on the project or on individual
  resources, not on a label. Environment-level access for a team is a
  per-resource grant or an IAM condition on the resource name prefix.

To see what the application owns across environments, query the labels with
Cloud Asset Inventory:

```bash
gcloud asset search-all-resources --scope=projects/$GCP_PROJECT \
  --query="labels.application=$APP_NAME" \
  --format="table(assetType, name.basename(), labels.environment)"
```

The state bucket stays outside the environments: one bucket serves every
environment (one state prefix each), it must exist before Terraform can run —
it *is* the backend, so nothing in this repo can own it — and it must survive a
`tofu destroy` of any environment. See
[Step 1](#step-1--bootstrap-terraform-state-one-time-per-appaccount).

---

## Module Structure

``` text
terraform/
├── environments/
│   ├── dev/           # Development: 1 vCPU/512Mi, 1 fixed instance, ingress all, external LB, 30-day logs
│   ├── staging/       # Staging: 1 vCPU/1Gi, 1–3 instances, internal ingress and LB, 60-day logs
│   └── prod/          # Production: 2 vCPU/2Gi, 3–10 instances, internal ingress and LB, 90-day logs
│
└── modules/
    ├── monitoring/    # Cloud Logging buckets and sinks (application, VPC flow logs), alert policies, trace sampling variables
    ├── networking/    # VPC, subnets, firewall, Cloud Router/NAT, Cloud DNS zones, VPC Access connector
    └── cloudrun/      # Cloud Run service, service accounts, IAP, Artifact Registry remote repository, load balancer, certificate, DNS record, App Hub application

scripts/
├── manage-app-access.sh  # Grant, revoke and list the people who may sign in, per environment
└── verify.sh             # Post-apply control-plane verification (see below)

checkov/               # Custom Checkov policies (CKV2_GCPCR_*), see checkov/README.md
```

Each environment's `terraform.tfvars.example` lists the inputs with example
values. Copy it to `terraform.tfvars` (ignored by Git) for local runs.

State-backend bootstrap is not here — it lives in **workshop-platform-eng** as a
cross-cutting platform concern. See
[Step 1](#step-1--bootstrap-terraform-state-one-time-per-appaccount).

---

## Verification

This template owns its own post-apply verification at the canonical path
`scripts/verify.sh`. After `tofu apply`, the **workshop-platform-eng**
orchestrator checks out the generated `{app-name}-infra` repository and runs
this script, then surfaces the pass/fail counts. Because the assertions live
next to the Terraform that defines the expectations, the orchestrator stays
template-agnostic: any infra template that exposes `scripts/verify.sh` plugs
in without changing the platform.

### Interface

| Variable | Required | Purpose |
|----------|----------|---------|
| `APP_NAME` | Yes | Application name |
| `ENVIRONMENT` | Yes | One of `dev`, `staging`, `prod` |
| `GCP_PROJECT` | Yes | Project the stack was applied to (never taken from the `gcloud` configuration) |
| `GCP_REGION` | Yes | Region the stack was applied to (never taken from the `gcloud` configuration) |
| `MAIN_DOMAIN` | No | Root domain with a public Cloud DNS zone in the project. Adds load balancer, certificate and DNS checks |

### Outputs

| Variable | Required | Purpose |
|----------|----------|---------|
| `GITHUB_STEP_SUMMARY` | -- | Path appended with a Markdown summary (set automatically by GitHub Actions) |
| `VERIFY_SUMMARY_FILE` | -- | Machine-readable `key=value` summary path. Defaults to `/tmp/verify-summary.txt`. |

### Exit codes

| Code | Meaning |
|------|---------|
| `0` | Every check passed |
| `1` | Checks ran; at least one failed |
| `2` | Invalid invocation — a required variable is missing or `ENVIRONMENT` is not recognised. No checks ran. |

**Every exit path writes the summary file** (and the markdown summary when
`GITHUB_STEP_SUMMARY` is set), exit `2` included. A caller can always parse
`VERIFY_SUMMARY_FILE` and never has to distinguish "checks failed" from "the script
never started". Invalid invocations report *all* problems at once rather than
aborting on the first, so a caller missing two variables learns about both in one
run.

### What it checks

Grouped assertions: project (readable — if not, the remaining groups are
skipped and the run fails), Cloud Run service (service and latest revision
ready, mandatory labels — readiness, like certificate provisioning below, gets
a bounded wait of up to ten minutes after a fresh apply), capacity and egress (min/max instances, CPU and
memory limits, the VPC connector, all-traffic egress), authentication (IAP
enabled, the IAP service agent as the only invoker, no public principals on
the service or IAP, the test identity holding IAP access and enabled, the other
accessors listed), service accounts (runtime identity on the service, its exact
project roles, no project roles for the test identity), exposure (ingress
setting; with `MAIN_DOMAIN`, the forwarding rules' scheme, the SSL policy, the
certificate, and split-horizon DNS: the public A record asserted in dev; in
staging and prod the private A record asserted and any public record other than
the certificate's DNS authorization asserted **absent**), end to end, logging
(one active application log bucket and one active flow-log bucket, each with
the per-environment retention, 30/60/90 days; the sinks routing the service's
logs and the environment's subnet flow logs to them; and the `_Default` sink's
exclusion for those flow logs), alert policies
(CPU, memory, instance count — existence and enablement, since a fresh
deployment has no metric history), and networking (custom-mode VPC, flow logs
and Private Google Access on every subnet, the proxy-only subnet, Cloud NAT and
its logging, the connector, the private and Google APIs zones, both logged
deny-all firewall rules, and no allow rule open to `0.0.0.0/0`).

All but the end-to-end group are control-plane assertions. The **end to end**
group is the one that sends real traffic, against the `run.app` URL and, with
`MAIN_DOMAIN`, against `https://<app>.<env>.<domain>`: an anonymous `GET` on
the health path and on `/` must get a `302` to Google sign-in, and the same
requests with a JWT signed by the test identity must answer `200`. Because
`curl` validates the certificate chain by default, this doubles as a check that
the certificate is serving correctly — a TLS failure surfaces as `000`, not a
status code.

That probe runs for **dev only**, whose ingress accepts all traffic for exactly
this purpose. Staging and prod accept only internal and load-balancer traffic,
behind an internal load balancer, so a request from a runner outside the VPC
would fail on a perfectly healthy deployment; those environments are verified
through the control plane alone and the group reports a pass explaining the
skip.

Groups that don't apply to an environment always report a passing check saying
so — a skipped group never disappears silently from the output.

### Running locally

An active `gcloud auth login` session is required:

```bash
APP_NAME=<app> ENVIRONMENT=<env> GCP_PROJECT=<project> GCP_REGION=<region> \
MAIN_DOMAIN=<domain> bash scripts/verify.sh
```

---

## Environment-Specific Baselines

Every row below genuinely differs by environment. Settings that are identical
everywhere — authentication, TLS policy, egress firewall, flow logs, labels,
encryption — are documented once under
[Security & Compliance](#security--compliance) rather than repeated per column.

| | `dev` | `staging` | `prod` |
|---|---|---|---|
| **Compute** | 1 vCPU / 512 MiB | 1 vCPU / 1 GiB | 2 vCPU / 2 GiB |
| **Instances** | 1 fixed — no scale to zero, no scale-out | Autoscale 1–3 | Autoscale 3–10 (min 3 to spread across zones) |
| **Availability** | Single instance, no zonal redundancy | Instances spread across the region's zones | At least three instances across the region's zones |
| **Exposure** | Internet-facing — ingress all and an external load balancer, for CI smoke tests from GitHub-hosted runners (no fixed IP, not in the VPC); IAP still applies | Internal — ingress from the VPC and an internal load balancer only | Internal — ingress from the VPC and an internal load balancer only |
| **VPC CIDR** | `10.10.0.0/16` | `10.20.0.0/16` | `10.30.0.0/16` |
| **Log retention** (application and flow logs, set independently) | 30 days | 60 days | 90 days |
| **Trace sampling** | 100 % — full capture while developing | 10 % | 1 % — low overhead at production volume |
| **Deployment** (`traffic_split_enabled`) | All traffic to the latest revision | New revision deployed without traffic, then shifted gradually by the pipeline | New revision deployed without traffic, then shifted gradually by the pipeline |
| **App DNS record** (with `main_domain`) | Public zone — resolvable from anywhere | VPC-private zone — resolves only inside the VPC | VPC-private zone — resolves only inside the VPC |
| **Post-apply probe** | HTTPS on the `run.app` URL (and the FQDN): `302` to sign-in anonymously, `200` as the test identity | Control plane only | Control plane only |
| **App Hub attributes** | Environment `DEVELOPMENT`, criticality `LOW` | Environment `STAGING`, criticality `MEDIUM` | Environment `PRODUCTION`, criticality `HIGH` |
| **Checkov baseline** | `.checkov.nonprod.yaml` (relaxed) | `.checkov.nonprod.yaml` (relaxed) | `.checkov.yaml` (strict) |

---

## Security & Compliance

### Network Isolation

- **Egress**: all Cloud Run outbound traffic goes through the VPC connector into a logged deny-all firewall; only the VPC subnets, Google APIs (HTTPS, Private Google Access) and approved `egress_allowed_cidrs` (HTTPS, Cloud NAT) are open
- **Inbound**: ingress internal and load balancer only in staging/prod; dev ingress is open for CI access, behind IAP like every environment
- **Flow Logs**: VPC traffic logged on every subnet (5-minute aggregation, 50 % sampling) for compliance audit trails, kept in a per-environment flow-log bucket with its own retention (`flow_log_retention_days`) and excluded from the `_Default` bucket so it is stored once
- **DNS**: split-horizon — internal environments (staging, prod) publish their FQDN only in a VPC-private zone, so internal addresses never appear in public DNS. Only the certificate's DNS authorization record is public in every environment. `verify.sh` asserts the public record's absence for those environments

### Identity & Access

- **Authentication**: Identity-Aware Proxy on the Cloud Run service, in every environment, covering both the `run.app` URL and the load balancer. Only principals granted IAP access get through. A non-interactive test identity exists for end-to-end tests. See [Authentication](#authentication).
- **Secrets**: Secret Manager, read by the runtime service account only for the secrets the service references. See [Secret Manager Integration](#secret-manager-integration).
- **Runtime identity**: a dedicated service account per environment, `run-<app>-<env>`, with `roles/logging.logWriter`, `roles/monitoring.metricWriter` and (with tracing) `roles/cloudtrace.agent` on the project — never the default compute service account
- **Image pull**: by the Cloud Run service agent, granted `roles/artifactregistry.reader` on the environment's remote repository only; upstream registry credentials are read by the Artifact Registry service agent, never by the application (see [Container Registry](#container-registry))
- **TLS**: 1.3 only on the custom-domain path, in every environment: a regional SSL policy with the `RESTRICTED` profile and minimum TLS version 1.3. The `cloudrun` module defaults `min_tls_version` to `TLS_1_3` and its validation accepts no other value, so no caller can weaken the floor; production passes the value explicitly as documentation of intent, dev and staging inherit the default. `scripts/verify.sh` re-asserts the policy's profile and minimum version against the deployed environment. HTTP on port 80 only redirects to HTTPS. The `run.app` URL's TLS is managed by Google and not configurable

### Compliance

- **Checkov**: Infrastructure security policy enforcement with environment-specific baselines (prod strict, dev/staging relaxed), plus custom policies in [`checkov/`](checkov/README.md)
- **Logging**: application logs and VPC flow logs → a per-environment Cloud Logging bucket each; load balancer, firewall, NAT and audit logs → Cloud Logging
- **Cloud Trace**: End-to-end distributed tracing with environment-appropriate sampling rates
- **Encryption**: TLS in transit (client to load balancer or `run.app`, load balancer to Cloud Run); Google-managed keys at rest — customer-managed keys are out of scope, so the Artifact Registry CMEK check is skipped

---

## Customization

### Container Contract

The template is built around the archetype's container contract: **port 8080, health endpoint `/health`**. `health_check_path` defaults to `/health` and is what the Cloud Run startup and liveness probes poll. `container_port` defaults to `8080`; Cloud Run sends traffic to that port and injects it into the container as `PORT`, and the probes and the internal firewall rule use the same value.

Do not set `PORT` in `app_settings` or `secret_env_vars` — `container_port` is the single source of truth and the template enforces this with a plan-time error if `PORT` appears in either.

### App Settings

App-specific environment variables are passed via `app_settings` map in each
environment's `.tfvars`; they become plain environment variables on the
container. Do not put secrets here — use
[Secret Manager Integration](#secret-manager-integration) instead.

The template always injects the archetype's environment-variable contract:
`PORT` (the container port), `APP_NAME`, `APP_ENV` (the environment name),
and `IMAGE_TAG` (parsed from the image reference). Applications should read
these rather than invent their own names; a key redefined in `app_settings`
overrides the injected value. It also injects the trace sampling contract,
`OTEL_TRACES_SAMPLER` and `OTEL_TRACES_SAMPLER_ARG`, with the environment's
sampling rate; Cloud Run itself adds `K_SERVICE`, `K_REVISION` and
`K_CONFIGURATION`. Example:

```hcl
app_settings = {
  NODE_ENV = "development"
  API_BASE = "https://api.example.com"
}
```

Terraform owns these settings only at creation: it seeds the initial set and
then ignores drift on them. From the first deployment onwards the pipeline
owns them — it restamps the identity variables on each deploy and adds new
settings as the application evolves, and a re-apply never strips them. The
flip side: changing these inputs in Terraform affects only newly created
stacks; on a running app, settings are applied through the deployment
pipeline.

### Secret Manager Integration

Secret Manager has no per-application container: the layout is a **naming
prefix per environment**, `<app_name>-<environment>-`. The application team
creates secrets under that prefix, before the apply; the template never creates
application secrets, it only wires access:

- Secrets listed in `secret_env_vars` are **injected at instance start** as
  environment variables (never as plaintext settings), from the given version
  or `latest`.
- The **runtime service account** is granted
  `roles/secretmanager.secretAccessor` on exactly those secrets; a secret the
  service doesn't reference stays unreadable to it.

```hcl
secret_env_vars = {
  DB_PASSWORD = { secret_id = "myapp-dev-db-password" }
  API_TOKEN   = { secret_id = "myapp-dev-api-token", version = "3" }
}
```

A short name refers to the environment's project; a full
`projects/<project>/secrets/<name>` reference reads a secret from another
project. Rotating a secret is a new version, picked up by new instances when
pinned to `latest`.

Outside the prefix, and deliberately so: the registry credentials secret (see
[Container Registry](#container-registry)), owned by the platform and readable
only by the Artifact Registry service agent. The test identity has no secret at
all — its tokens are signed by IAM (see [Authentication](#authentication)).

### Container Registry

The pull happens at runtime, by the Cloud Run service agent through the
environment's Artifact Registry remote repository — never by the identity
running Terraform. The repository, `remote-<app>-<env>`, proxies
`container_registry_url` and caches what it serves. The auth path is selected
by what you provide:

| Registry | Configure | Pull authenticates as |
|---|---|---|
| Public (public GHCR, Docker Hub, any public registry) | `container_registry_url` + `container_image` | Anonymous upstream — no credentials involved |
| Private GHCR / Docker Hub / any registry with username + token | `container_registry_url` + `container_image` + `registry_username` + `registry_credentials_secret_id` | The username and the token in Secret Manager, read by the Artifact Registry service agent |

```hcl
container_registry_url = "ghcr.io"
container_image        = "<owner>/<image>:<tag>"
```

`container_image` is the repository path and tag **without the registry
host**; the template composes the image as
`<region>-docker.pkg.dev/<project>/remote-<app>-<env>/<container_image>`
(the `image_repository` output plus `container_image`). Passing
`ghcr.io/<owner>/<image>:<tag>` here would ask the upstream for a path that
doesn't exist. `docker.io` is recognised and proxied as Docker Hub.

For a private registry, store the token once in Secret Manager and pass the
secret's name; the value never enters Terraform state — only the name does:

```bash
printf '%s' "<registry-token>" | gcloud secrets create registry-pull \
  --project=<project> --replication-policy=automatic --data-file=-
```

```hcl
registry_username              = "<registry-login>"
registry_credentials_secret_id = "registry-pull"
```

The template grants the Artifact Registry service agent access to that secret
and nothing else. For GHCR the token needs only the `read:packages` scope and
its owner must be able to read the package. Rotating the credential is a new
secret version; the repository always reads `latest`.

The remote repository caches pulled images, so instances scaling out are served
from the cache rather than the upstream, which also keeps Docker Hub's
anonymous rate limits out of the way.

After first creation, CI/CD owns which image runs (the template ignores drift
on the service's image, environment variables, revision and traffic), so
`container_image` affects only newly created stacks; on a running app, images
are rolled out through the deployment pipeline, which deploys
`<image_repository>/<image>:<tag>`.

### Hostnames and TLS

Every environment serves on the Google-assigned `*.run.app` URL of its Cloud
Run service (the `service_url` output), with a certificate Google manages. In
dev that URL is reachable from the internet; in staging and prod only from
inside the VPC. Nothing else is needed for HTTPS.

Set `main_domain` to a root domain whose **public Cloud DNS zone exists in the
same project** to also serve the application on a custom domain. The template
then:

1. Derives the FQDN as `<app_name>.<environment>.<main_domain>` (e.g. `myapp.dev.example.com`)
2. Looks up the matching public zone by name, and fails the plan if there is none
3. Creates a Certificate Manager DNS authorization, publishes its CNAME in the public zone, and issues a Google-managed certificate for the FQDN
4. Creates a regional Application Load Balancer in front of the service — serverless NEG, HTTPS proxy with the certificate and the SSL policy, a port-80 forwarding rule that only redirects to HTTPS, and a proxy-only subnet
5. Publishes the FQDN as an A record for the load balancer — **split-horizon by
   environment**: dev's record goes in the public zone (its load balancer is
   external), while staging and prod publish it in a VPC-private zone named
   after the FQDN, so their names resolve only inside the VPC and internal
   addresses never appear in public DNS. Only the DNS authorization CNAME stays
   public in every environment — Certificate Manager validates from the public
   internet, and the FQDN's existence is public anyway through Certificate
   Transparency logs; the private zone hides the addresses, not the name.

```hcl
main_domain = "example.com"
```

With `main_domain` the `app_url` output becomes `https://<fqdn>`; without it,
`app_url` is the `run.app` URL. Use `main_domain = ""` for the `run.app` URL
only. The certificate becomes `ACTIVE` some minutes after the apply, once the
DNS authorization is validated; `scripts/verify.sh` waits for it.

### Authentication

Every environment enforces Google sign-in through **Identity-Aware Proxy**,
enabled directly on the Cloud Run service. Because IAP sits on the service and
not on a load balancer, it covers every path in: the `run.app` URL and the
custom domain alike. The service's only invoker is the IAP service agent, so
nothing reaches the container without passing IAP. Unauthenticated browsers
are redirected to Google sign-in; requests that pass carry the user's identity
in IAP's signed headers, so the application needs no authentication code of
its own and the [container contract](#container-contract) is unchanged. The
health path is behind IAP as well; the Cloud Run probes check it from inside
the platform and are unaffected.

Access is by assignment: only principals holding
`roles/iap.httpsResourceAccessor` on the service get in. `auth_members` lists
them in IAM member format (`user:alice@example.com`,
`group:team@example.com`); a group is the practical choice, since onboarding is
then a group membership change rather than an apply. The grants are additive,
so access given outside Terraform is kept by later applies.
`scripts/manage-app-access.sh` grants, revokes and lists access to one
environment; a bare email is taken as `user:`:

```bash
export GCP_PROJECT=<project> GCP_REGION=<region>
scripts/manage-app-access.sh <app_name> <env> add    user:<email>
scripts/manage-app-access.sh <app_name> <env> remove user:<email>
scripts/manage-app-access.sh <app_name> <env> list
```

`add` and `remove` are idempotent and take effect within a few minutes. `list`
marks the test identity, which `remove` refuses, and the `auth_members` grants
when the environment's `terraform.tfvars` is present; removing one of those
warns that the next apply grants it again. Changing access needs
`roles/iap.admin` on the service. The script exits `0` when done (including
nothing to change), `1` when the service is missing or a call is refused, and
`2` on invalid invocation.

IAP uses a Google-managed OAuth client, so there is no OAuth client or consent
screen to create. That client admits only identities from the project's own
organization.

For non-interactive callers the template creates one test identity per
environment, the service account `e2e-<app>-<env>`, holding IAP access and no
project roles. It has no key and no stored secret: a caller signs a short-lived
JWT **as** that service account through IAM, with the URL it calls as the
audience (`<app_url>/*`, the `auth_token_audience` output), and sends it as a
bearer token. A token is valid only for the URL it names, so the `run.app` URL
and the custom domain each need their own. The `auth_token_command` output
prints a ready-made command for `app_url`:

```bash
TOKEN=$(eval "$(tofu -chdir=terraform/environments/dev output -raw auth_token_command)")
curl -H "Authorization: Bearer $TOKEN" "$(tofu -chdir=terraform/environments/dev output -raw app_url)/"
```

Signing needs `roles/iam.serviceAccountTokenCreator` on the test identity;
`auth_test_identity_impersonators` grants it, typically to the CI/CD service
account and to the people who run `scripts/verify.sh` locally. This is the
token flow `scripts/verify.sh` runs against dev after every apply.

Inputs: `auth_members`, `auth_test_identity_impersonators`. Outputs:
`auth_mode`, `auth_test_identity_email`, `auth_token_audience`,
`auth_token_command`.

---

## Local End-to-End Test

This section mirrors the steps the **workshop-platform-eng** provisioning
workflow executes in CI. Run them locally to validate changes before pushing.

### Prerequisites

The following tools must be installed and on `$PATH`:

| Tool | Purpose |
|------|---------|
| [`gcloud`](https://cloud.google.com/sdk/docs/install) | Google Cloud CLI — resource queries, auth and token signing |
| [`tofu`](https://opentofu.org/docs/intro/install/) | OpenTofu — plan, apply, destroy |
| [`checkov`](https://www.checkov.io/2.Basics/Installing%20Checkov.html) | Infrastructure policy enforcement |
| [`jq`](https://jqlang.github.io/jq/) | JSON processing in `scripts/verify.sh` |
| [`curl`](https://curl.se/) | End-to-end probe in `scripts/verify.sh` |

**GCP access**: credentials must be active before running any `gcloud` or
`tofu` command (`tofu` reads the application-default credentials). Login
and/or verify your session before proceeding:

```bash
export GCP_PROJECT=<project-id>

gcloud auth login
gcloud auth application-default login
gcloud config set project $GCP_PROJECT
```

**Project prerequisites**, set up once per project outside this template:

- **Billing**: a billing account linked to the project
- **APIs**: `run`, `compute`, `vpcaccess`, `dns`, `artifactregistry`,
  `secretmanager`, `iap`, `certificatemanager`, `logging`, `monitoring`,
  `cloudtrace`, `iam`, `iamcredentials`, `cloudresourcemanager` and `apphub`
  (`.googleapis.com`), enabled with `gcloud services enable`
- **App Hub boundary**: the project attached to itself as an App Hub service
  project, so it is the management boundary for its own applications
  (single-project setup). Run once by a principal with App Hub Admin
  (`roles/apphub.admin`) on the project:

  ```bash
  gcloud apphub service-projects add $GCP_PROJECT --project=$GCP_PROJECT
  ```

  Project Editor does not include the attach permission. A freshly granted
  App Hub Admin role can take a minute or two to propagate, during which the
  command fails with `PERMISSION_DENIED`; retry it. Without the attachment the
  application is still created, but registering services fails. Environment
  teardown leaves the attachment in place.
- **Service agents**: the IAP and Artifact Registry service agents, which the
  template grants roles to, created with `gcloud beta services identity create
  --service=<api>` (idempotent)
- **Public DNS zone** (only with `main_domain`): a public Cloud DNS zone for the
  root domain in the same project, delegated from the domain's registrar
- **OAuth client**: none — IAP uses a Google-managed client, and the test
  identity authenticates with an IAM-signed JWT
- **Permissions**: the identity running Terraform creates networks, DNS zones,
  service accounts, project IAM bindings, services, the load balancer and App
  Hub applications — project owner, or an equivalent set of admin roles
  including App Hub Editor (`roles/apphub.editor`)

### Step 1 — Bootstrap Terraform state (one-time per app/account)

> **State bootstrapping is a cross-cutting concern owned by the orchestrator, not by individual
> infrastructure templates.** The bootstrap script lives in the **workshop-platform-eng**
> repository and must be run from there. Each template is deliberately free of bootstrap logic —
> the orchestrator is the single place to update when storage naming conventions, retention
> policies, or cloud targets change.

Export shared variables first — these are reused in every subsequent command:

```bash
export GCP_REGION=europe-west1
export APP_NAME=myapp
export ENVIRONMENT=dev
export MAIN_DOMAIN=example.com
```

From the **workshop-platform-eng** repository:

```bash
cd /path/to/workshop-platform-eng
./scripts/bootstrap-tfstate-gcp.sh \
  --gcp-project-id $GCP_PROJECT \
  --gcp-region $GCP_REGION \
  --app-name $APP_NAME

export TFSTATE_BUCKET=tf-state-${APP_NAME}-${GCP_PROJECT}
```

Creates a dedicated Cloud Storage bucket for remote state (idempotent), with
object versioning, uniform bucket-level access and public access prevention.
`TFSTATE_BUCKET` is the same value the script prints as `TFSTATE_BUCKET`; the
formula holds for lowercase app names of up to 20 characters without underscores
(otherwise use the printed value).

### Step 2 — Security scan (Checkov)

Run Checkov before `tofu plan` to catch policy violations before any state is touched.
Each environment is scanned with its own baseline: dev and staging use the
relaxed config, prod the strict one. Checkov resolves the shared modules with
the values each environment passes in, so module code is assessed three times —
once per environment, under its real configuration.

Do **not** scan `terraform/modules` on its own: with no caller, Checkov judges
the module *defaults*, which are deliberately non-prod-shaped, and the strict
baseline fails checks that every actual deployment satisfies.

From the repository root (the configs load `checkov/` by a relative path):

```bash
# dev
checkov -d terraform/environments/dev --config-file .checkov.nonprod.yaml

# staging
checkov -d terraform/environments/staging --config-file .checkov.nonprod.yaml

# prod
checkov -d terraform/environments/prod --config-file .checkov.yaml
```

All three scans must pass (zero failures) before proceeding. Every skip in
both config files carries a stated reason.

### Step 3 — Init

Each environment keeps its state under its own prefix in the shared bucket
(`<environment>/default.tfstate`):

```bash
tofu -chdir=terraform/environments/$ENVIRONMENT init \
  -backend-config="bucket=$TFSTATE_BUCKET" \
  -backend-config="prefix=$ENVIRONMENT"
```

### Step 4 — Plan

```bash
tofu -chdir=terraform/environments/$ENVIRONMENT plan \
  -var="gcp_project_id=$GCP_PROJECT" \
  -var="gcp_region=$GCP_REGION" \
  -var="app_name=$APP_NAME" \
  -var="main_domain=$MAIN_DOMAIN" \
  -var="container_registry_url=ghcr.io" \
  -var="container_image=deors/template-helloworld-express:latest" \
  -var='auth_members=["user:<your-email>"]' \
  -var='auth_test_identity_impersonators=["user:<your-email>"]' \
  -out=tfplan
```

This plan deploys the archetype's public reference image, which follows the
container contract (port 8080, health endpoint `/health`), so the template can
be applied and verified end to end before a real application image exists.
Swap `container_registry_url` and `container_image` for your own app's values
when moving past validation. Instead of the `-var` flags, the inputs can come
from a `terraform.tfvars` copied from the environment's
`terraform.tfvars.example`.

`main_domain` has no default: pass `-var="main_domain="` to serve the `run.app`
URL only. Granting yourself IAP access lets you open the application in a
browser; being an impersonator lets `scripts/verify.sh` run the dev end-to-end
probe as the test identity.

Review the plan output before applying — confirm the project and region are the
ones you intended, and that the resource count matches expectations for the
environment.

### Step 5 — Apply

```bash
tofu -chdir=terraform/environments/$ENVIRONMENT apply tfplan
```

### Step 6 — Verify

```bash
./scripts/verify.sh
```

Exits `0` if all assertions pass. A summary is written to
`/tmp/verify-summary.txt`.

`MAIN_DOMAIN` is optional. When set, the script adds the load balancer,
certificate and DNS checks. The end-to-end HTTPS probe runs only for `dev`;
`staging` and `prod` are verified through the control plane alone as they are
not exposed to the Internet.

### Step 7 — Destroy (teardown)

```bash
tofu -chdir=terraform/environments/$ENVIRONMENT destroy \
  -var="gcp_project_id=$GCP_PROJECT" \
  -var="gcp_region=$GCP_REGION" \
  -var="app_name=$APP_NAME" \
  -var="main_domain=$MAIN_DOMAIN" \
  -var="container_registry_url=ghcr.io" \
  -var="container_image=deors/template-helloworld-express:latest"
```

---

## License

[MIT](LICENSE) — see the license file for details.
