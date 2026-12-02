# Custom Checkov policies

Checkov's built-in GCP checks don't cover the Cloud Run v2 settings this
template relies on. The YAML policies in this folder fill that gap. Both
`.checkov.yaml` and `.checkov.nonprod.yaml` load them through
`external-checks-dir`, so they run with every scan started from the
repository root.

| ID | Policy | Enforced in |
|---|---|---|
| `CKV2_GCPCR_1` | Cloud Run v2 ingress is internal load balancer only | prod |
| `CKV2_GCPCR_2` | Cloud Run v2 runs as a service account managed in this configuration (never the default compute account) | all |
| `CKV2_GCPCR_3` | Cloud Run v2 and IAP IAM members are not `allUsers` / `allAuthenticatedUsers` | all |
| `CKV2_GCPCR_4` | Cloud Run v2 and IAP IAM bindings include neither `allUsers` nor `allAuthenticatedUsers` | all |
| `CKV2_GCPCR_5` | SSL policies use a `MODERN` or `RESTRICTED` profile with minimum TLS version 1.3 | all |
| `CKV2_GCPCR_6` | HTTPS target proxies reference an SSL policy | all |
| `CKV2_GCPCR_7` | Cloud Logging buckets retain logs for at least 90 days | prod |

The "prod" policies are prod-only baselines, skipped in
`.checkov.nonprod.yaml` with a stated reason.

`CKV2_GCPCR_3` and `CKV2_GCPCR_4` judge literal principals only. A member
built from an interpolated reference (for example
`serviceAccount:${google_service_account.x.email}`) is not evaluated, and it
can never be a public principal.

## Testing a policy

`tests/fail` holds one non-compliant resource per policy, and `tests/pass` its
compliant counterpart. Every policy must fail on the first and pass on the
second:

```bash
IDS=$(ls checkov/CKV2_GCPCR_*.yaml | sed -E 's|.*/(CKV2_GCPCR_[0-9]+)_.*|\1|' | paste -sd, -)
checkov -d checkov/tests/fail --framework terraform --external-checks-dir checkov --check "$IDS"
checkov -d checkov/tests/pass --framework terraform --external-checks-dir checkov --check "$IDS"
```

When you add a policy, add its failing and passing cases to both fixtures.

## CI

The platform's provisioning workflows don't load this folder yet: the scan
runs one level above the repository checkout, so the relative path doesn't
resolve and Checkov skips it without an error. Until the workflows pass the
folder explicitly, the custom policies are enforced only by local scans.
