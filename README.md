# template-terraform-gcp-cloudrun

A **GitHub template repository** — the infrastructure-as-code archetype for provisioning secure, observable GCP infrastructure for containerised web applications.

When used with the **workshop-platform-eng** provisioning workflow:

1. The platform creates a new repository from this template, named `{app-name}-infra`.
2. The platform runs `terraform plan` and `terraform apply` against this infrastructure code.
3. The provisioned infrastructure (Cloud Run services, VPC, Private Endpoint, Load Balancer, autoscale, etc.) is deployed across `dev`, `staging`, `prod` environments.

---

## Infrastructure Architecture

| Component | Description | Environment-Specific |
|-----------|-------------|----------------------|

**TBC**

---

## Module Structure

``` text
terraform/
├── environments/
│   ├── dev/           # Development environment (**TBC**)
│   ├── staging/       # Staging environment (**TBC**)
│   └── prod/          # Production environment (**TBC**)
│
└── modules/
    ├── monitoring/    # **TBC**
    ├── networking/    # **TBC**
    └── cloudrun/      # **TBC**

scripts/
└── verify.sh          # Post-apply control-plane verification (see below)
```

---

## Verification

This template owns its own post-apply verification at the canonical path
`scripts/verify.sh`. After `tofu apply`, the **workshop-platform-eng**
orchestrator checks out the generated `{app-name}-infra` repository and runs
this script, then surfaces the pass/fail counts. Because the assertions live
next to the Terraform that defines the expectations (Cloud Run readiness,
capacity and egress, IAP, exposure, logging, alerting, networking), the
orchestrator stays template-agnostic:
any infra template that exposes `scripts/verify.sh` plugs in without changing
the platform.

The script reads `APP_NAME`, `ENVIRONMENT`, `GCP_PROJECT`, `GCP_REGION` and,
optionally, `MAIN_DOMAIN`, queries GCP with `gcloud` and `jq`, and exits 0 when
every check passes, 1 when any fails and 2 on an invalid invocation. Pass/fail
counts are written to `/tmp/verify-summary.txt` on every exit. To run it
locally against a deployed environment (a `gcloud auth login` session must be
active; the dev end-to-end probe also needs permission to sign JWTs as the
test identity):

```bash
APP_NAME=<app> ENVIRONMENT=<env> GCP_PROJECT=<project> GCP_REGION=<region> \
MAIN_DOMAIN=<domain> bash scripts/verify.sh
```

---

## Environment-Specific Baselines

### Development (`dev/`)

- **Compute**: **TBC**
- **Instances**: **TBC**
- **Availability**: **TBC**
- **Networking**: **TBC**
- **Log Retention**: **TBC**
- **Checkov Baseline**: `.checkov.nonprod.yaml` (relaxed)

### Staging (`staging/`)

- **Compute**: **TBC**
- **Instances**: **TBC**
- **Availability**: **TBC**
- **Networking**: **TBC**
- **Log Retention**: **TBC**
- **Checkov Baseline**: `.checkov.nonprod.yaml` (relaxed)

### Production (`prod/`)

- **Compute**: **TBC**
- **Instances**: **TBC**
- **Availability**: **TBC**
- **Networking**: **TBC**
- **Log Retention**: **TBC**
- **Checkov Baseline**: `.checkov.yaml` (strict)

---

## Security & Compliance

### Network Isolation

- **Egress**: all Cloud Run outbound traffic goes through the Serverless VPC Access connector and is subject to the VPC firewall. Logged deny-all ingress and egress rules (priority 65000, `0.0.0.0/0`) close the network; higher-priority allow rules open only the app and services subnets, and Google APIs over HTTPS through Private Google Access (`googleapis.com` resolves to `private.googleapis.com` in a VPC-private zone). Internet egress is denied by default; list approved destination ranges in `egress_allowed_cidrs` (HTTPS, through Cloud NAT). `0.0.0.0/0` is rejected.
- **Inbound**: **TBC** Private Endpoint + optional IP restrictions on public endpoint (dev only)
- **Flow Logs**: **TBC** Network traffic diagnostics logged to dedicate storage for compliance audit trails

### Identity & Access

- **Managed Identity**: **TBC**
- **RBAC**: **TBC**
- **TLS**: Minimum 1.3 enforced on production; 1.2 or 1.3 in dev/staging

### Compliance

- **Checkov**: Infrastructure security policy enforcement with environment-specific baselines (prod strict, dev/staging relaxed). Each environment directory is scanned with its own config — `checkov -d terraform/environments/prod --config-file .checkov.yaml`, dev and staging with `.checkov.nonprod.yaml` — and must report zero failures. Never scan `terraform/modules` on its own: with no caller, Checkov judges the module defaults, which are deliberately non-prod-shaped. Every skip in both files carries a stated reason; prod-only baselines are listed only in the nonprod file. Custom policies in [`checkov/`](checkov/README.md) (`CKV2_GCPCR_*`) cover what the built-in checks miss: internal-only Cloud Run ingress (prod), a dedicated runtime service account, no public IAM principals, the load balancer SSL policy, and 90-day log retention (prod). Both configs load them when scanned from the repository root
- **Diagnostics**: Comprehensive logging to **TBC** (HTTP logs, console logs, audit logs, platform logs)
- **Encryption**: End-to-end TLS encryption (enabled **TBC**)
- **Encryption at rest**: Google-managed keys; customer-managed keys (Cloud KMS) are out of scope, so the Artifact Registry CMEK check is skipped in both Checkov configs

---

## Customization

### App Settings

App-specific environment variables are passed via `app_settings` map in each environment's `.tfvars`. Example:

```hcl
app_settings = {
  DATABASE_URL = "postgresql://..."
  API_KEY      = "..."
}
```

### Custom Domain

Production supports custom domain binding with managed certificate:

```hcl
custom_domain = "myapp.example.com"
managed_certificate = true
```

### Container Registry

Pull images from private container registry (GHCR, ACR, Docker Hub):

```hcl
container_registry_url = "**TBC**"
container_image        = "**TBC**"
```

### Secret Management Integration

Optional integration for storing & referencing secrets:

```hcl
**TBC**
```

---

## Terraform Workflow

### 1. Bootstrap Terraform State (one-time)

```bash
./scripts/bootstrap-tfstate.sh \
  --app-name myapp \
  **TBC** \
  **TBC**
```

Creates a dedicated GCS bucket for remote state (idempotent).

### 2. Plan

```bash
cd terraform/environments/dev
terraform init \
  -backend-config="**TBC**" \
  -backend-config="**TBC**" \
  -backend-config="**TBC**"
terraform plan -var-file="terraform.tfvars"
```

### 3. Apply

```bash
terraform apply tfplan
```

---

## License

[MIT](LICENSE) — see the license file for details.
