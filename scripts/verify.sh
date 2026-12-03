#!/usr/bin/env bash
# verify.sh
# Canonical post-apply verification for this infrastructure template.
#
# Asserts that the deployed Cloud Run stack matches the per-environment
# expectations encoded by this template's terraform/environments/<env>. The
# platform orchestrator checks out the provisioned infrastructure repo and runs
# this script at its canonical path (scripts/verify.sh) after `tofu apply`.
#
# Required env:
#   APP_NAME     application name, used as the resource name prefix
#   ENVIRONMENT  one of: dev, staging, prod
#   GCP_PROJECT  project the stack was applied to
#   GCP_REGION   region the stack was applied to
#   Project and region are never taken from the ambient gcloud configuration:
#   a lookup in the wrong place reports a healthy stack as missing.
#
# Optional env:
#   MAIN_DOMAIN            root domain with a public Cloud DNS zone in the
#                          project. When set, adds load balancer, certificate
#                          and DNS checks.
#   GITHUB_STEP_SUMMARY    appended with a markdown summary when set
#   VERIFY_SUMMARY_FILE    machine-readable summary path (default /tmp/verify-summary.txt)
#
# The caller needs read access to the project's resources and IAM policies.
# The dev end-to-end probe signs a JWT as the test identity
# (e2e-<app>-<env>), which needs roles/iam.serviceAccountTokenCreator on it
# (the template's auth_test_identity_impersonators); without it that check
# fails rather than being skipped.
#
# Exit codes:
#   0  every check passed
#   1  checks ran, at least one failed
#   2  invalid invocation — a required variable is missing or ENVIRONMENT is not
#      one of dev/staging/prod. No checks ran.
#
# Every exit path writes the summary file and, when GITHUB_STEP_SUMMARY is set,
# the markdown summary.
#
# Assertions read control-plane state point-in-time, except values that
# converge in the minutes after the first apply (service and revision
# readiness, certificate provisioning): those get a bounded wait first, and an
# expired wait still fails the run.
#
# Requires gcloud, jq and curl; bash 3.2 compatible.

set -uo pipefail   # no -e: collect all failures, then exit at the end

VALID_ENVIRONMENTS="dev staging prod"

PASSES=()
FAILURES=()

pass() { PASSES+=("$1"); echo "  ✓ $1"; }
fail() { FAILURES+=("$1"); echo "  ✗ $1"; }

assert_eq() {
  # $1 = label, $2 = actual, $3 = expected
  if [[ "$2" == "$3" ]]; then pass "$1 = $2"
  else fail "$1: expected '$3', got '$2'"; fi
}

assert_ge() {
  # Non-numeric actual values fail the check instead of aborting the script.
  if [[ "$2" =~ ^[0-9]+$ ]] && [[ "$2" -ge "$3" ]]; then pass "$1 = $2 (≥ $3)"
  else fail "$1: expected ≥ $3, got '$2'"; fi
}

assert_not_empty() {
  if [[ -n "$2" && "$2" != "null" && "$2" != "missing" ]]; then pass "$1 = $2"
  else fail "$1: expected non-empty value, got '$2'"; fi
}

# ── Summary emission ──────────────────────────────────────────────────────────
# Array expansions are guarded by a length test: bash 3.2 treats "${empty[@]}"
# as unbound under `set -u`.
emit_summary() {
  local app="${APP_NAME:-(unset)}"
  local env="${ENVIRONMENT:-(unset)}"

  {
    echo "## Verify · \`$app\` / \`$env\`"
    echo ""
    echo "**Passed:** ${#PASSES[@]} · **Failed:** ${#FAILURES[@]}"
    echo ""
    if [[ ${#FAILURES[@]} -gt 0 ]]; then
      echo "### Failures"
      printf -- '- %s\n' "${FAILURES[@]}"
      echo ""
    fi
    echo "<details><summary>All checks</summary>"
    echo ""
    [[ ${#PASSES[@]}   -gt 0 ]] && printf -- '- ✓ %s\n' "${PASSES[@]}"
    [[ ${#FAILURES[@]} -gt 0 ]] && printf -- '- ✗ %s\n' "${FAILURES[@]}"
    echo ""
    echo "</details>"
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

  {
    echo "environment=${env}"
    echo "passed=${#PASSES[@]}"
    echo "failed=${#FAILURES[@]}"
  } > "${VERIFY_SUMMARY_FILE:-/tmp/verify-summary.txt}"
}

finish() {
  emit_summary
  if [[ ${#FAILURES[@]} -gt 0 ]]; then
    echo
    echo "FAILED: ${#FAILURES[@]} of $((${#PASSES[@]} + ${#FAILURES[@]})) checks"
    exit 1
  fi
  echo
  echo "OK: all ${#PASSES[@]} checks passed."
  exit 0
}

# ── Input validation ──────────────────────────────────────────────────────────
require_env() {
  # $1 = variable name, $2 = what it is, for the error message
  if [[ -z "${!1:-}" ]]; then
    FAILURES+=("$1 is required — $2")
    echo "  ✗ $1 is required — $2" >&2
  fi
}

require_env APP_NAME    "application name, used as the resource name prefix"
require_env ENVIRONMENT "one of: ${VALID_ENVIRONMENTS// /, }"
require_env GCP_PROJECT "project the stack was applied to"
require_env GCP_REGION  "region the stack was applied to"

MAIN_DOMAIN="${MAIN_DOMAIN:-}"

if [[ -n "${ENVIRONMENT:-}" && " ${VALID_ENVIRONMENTS} " != *" ${ENVIRONMENT} "* ]]; then
  FAILURES+=("ENVIRONMENT must be one of: ${VALID_ENVIRONMENTS// /, } — got '${ENVIRONMENT}'")
  echo "  ✗ ENVIRONMENT must be one of: ${VALID_ENVIRONMENTS// /, } — got '${ENVIRONMENT}'" >&2
fi

if [[ ${#FAILURES[@]} -gt 0 ]]; then
  emit_summary
  echo >&2
  echo "INVALID INVOCATION: ${#FAILURES[@]} problem(s); no checks were run." >&2
  exit 2
fi

# ── Names (mirror the modules' derivations) ───────────────────────────────────
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

APP_LC=$(lower "$APP_NAME")
PREFIX=$(lower "${APP_NAME}-${ENVIRONMENT}")
APP_SHORT=$(printf '%s' "${APP_LC:0:12}" | sed 's/-$//')

SERVICE="$PREFIX"
RUNTIME_SA="run-${APP_SHORT}-${ENVIRONMENT}@${GCP_PROJECT}.iam.gserviceaccount.com"
TEST_SA="e2e-${APP_SHORT}-${ENVIRONMENT}@${GCP_PROJECT}.iam.gserviceaccount.com"
VPC="vpc-${PREFIX}"
CONNECTOR="vpcc-${APP_SHORT}-${ENVIRONMENT}"
ROUTER="cr-${PREFIX}"
NAT="nat-${PREFIX}"
PRIVATE_ZONE="zone-${PREFIX}"
APP_ZONE="zone-app-${PREFIX}"
LOG_SINK="sink-run-${PREFIX}"
FLOW_SINK="sink-vpcflow-${PREFIX}"
FLOW_EXCLUSION="excl-vpcflow-${PREFIX}"
FQDN=""
[[ -n "$MAIN_DOMAIN" ]] && FQDN="${APP_LC}.${ENVIRONMENT}.${MAIN_DOMAIN}"

# ── Per-environment expectations ──────────────────────────────────────────────
case "$ENVIRONMENT" in
  dev)
    EXPECTED_CPU=1; EXPECTED_MEMORY=512Mi; EXPECTED_MIN=1; EXPECTED_MAX=1
    EXPECTED_INGRESS=all; EXPECTED_LB_SCHEME=EXTERNAL_MANAGED
    EXPECTED_RETENTION=30; EXPECTED_FLOW_RETENTION=30; END_TO_END=true ;;
  staging)
    EXPECTED_CPU=1; EXPECTED_MEMORY=1Gi; EXPECTED_MIN=1; EXPECTED_MAX=3
    EXPECTED_INGRESS=internal-and-cloud-load-balancing; EXPECTED_LB_SCHEME=INTERNAL_MANAGED
    EXPECTED_RETENTION=60; EXPECTED_FLOW_RETENTION=60; END_TO_END=false ;;
  prod)
    EXPECTED_CPU=2; EXPECTED_MEMORY=2Gi; EXPECTED_MIN=3; EXPECTED_MAX=10
    EXPECTED_INGRESS=internal-and-cloud-load-balancing; EXPECTED_LB_SCHEME=INTERNAL_MANAGED
    EXPECTED_RETENTION=90; EXPECTED_FLOW_RETENTION=90; END_TO_END=false ;;
  *)
    # Unreachable while VALID_ENVIRONMENTS and this case stay in sync.
    FAILURES+=("ENVIRONMENT '$ENVIRONMENT' is accepted but has no expectation set")
    emit_summary
    echo "INVALID INVOCATION: no expectation set for '$ENVIRONMENT'." >&2
    exit 2 ;;
esac

EXPECTED_RUNTIME_ROLES="roles/cloudtrace.agent,roles/logging.logWriter,roles/monitoring.metricWriter"
WAIT_ATTEMPTS=40   # × 15 s = 10 minutes
WAIT_INTERVAL=15

# ── gcloud helpers ────────────────────────────────────────────────────────────
# Every call names the project explicitly; a failed read yields {} or [] so the
# assertions report the resource as missing.
gobj()  { gcloud "$@" --project="$GCP_PROJECT" --format=json --quiet </dev/null 2>/dev/null || echo '{}'; }
glist() { gcloud "$@" --project="$GCP_PROJECT" --format=json --quiet </dev/null 2>/dev/null || echo '[]'; }

condition() {
  # $1 = Knative-style resource JSON, $2 = condition type; prints its status
  jq -r --arg t "$2" '[.status.conditions[]? | select(.type==$t)][0].status // "missing"' <<<"$1"
}

http_probe() {
  # $1 = URL, $2 = optional bearer token; prints "<code> <redirect host>"
  local out
  if [[ -n "${2:-}" ]]; then
    out=$(curl -s --max-time 15 -o /dev/null -w '%{http_code} %{redirect_url}' \
      -H "Authorization: Bearer $2" "$1" 2>/dev/null) || out="000 "
  else
    out=$(curl -s --max-time 15 -o /dev/null -w '%{http_code} %{redirect_url}' "$1" 2>/dev/null) || out="000 "
  fi
  printf '%s %s' "${out%% *}" "$(printf '%s' "${out#* }" | awk -F/ '{print $3}')"
}

WORK_DIR=""
cleanup() { [[ -n "$WORK_DIR" ]] && rm -rf "$WORK_DIR"; }
trap cleanup EXIT

sign_test_jwt() {
  # $1 = audience; prints a 10-minute JWT signed by the test identity, or nothing
  [[ -z "$WORK_DIR" ]] && WORK_DIR=$(mktemp -d)
  local now
  now=$(date +%s)
  jq -n --arg sa "$TEST_SA" --arg aud "$1" --argjson iat "$now" --argjson exp "$((now + 600))" \
    '{iss: $sa, sub: $sa, aud: $aud, iat: $iat, exp: $exp}' > "$WORK_DIR/claims.json"
  rm -f "$WORK_DIR/token.jwt"
  gcloud iam service-accounts sign-jwt "$WORK_DIR/claims.json" "$WORK_DIR/token.jwt" \
    --iam-account="$TEST_SA" --project="$GCP_PROJECT" --quiet </dev/null >/dev/null 2>&1 || return 0
  cat "$WORK_DIR/token.jwt" 2>/dev/null
}

echo "Verifying $APP_NAME / $ENVIRONMENT (project $GCP_PROJECT, region $GCP_REGION)"
echo "  Service: $SERVICE  VPC: $VPC  Connector: $CONNECTOR${FQDN:+  FQDN: $FQDN}"

# ── Project ───────────────────────────────────────────────────────────────────
echo "::group::Project"
PROJECT_NUMBER=$(gobj projects describe "$GCP_PROJECT" | jq -r '.projectNumber // ""')
if [[ -z "$PROJECT_NUMBER" ]]; then
  fail "Project $GCP_PROJECT: not readable (not authenticated, wrong project or missing permission) — remaining checks skipped"
  echo "::endgroup::"
  finish
fi
pass "Project $GCP_PROJECT readable (number $PROJECT_NUMBER)"
IAP_AGENT="service-${PROJECT_NUMBER}@gcp-sa-iap.iam.gserviceaccount.com"
echo "::endgroup::"

# ── Cloud Run service ─────────────────────────────────────────────────────────
echo "::group::Cloud Run service"
describe_service() { gobj run services describe "$SERVICE" --region="$GCP_REGION"; }
SVC_JSON=$(describe_service)
if [[ -n "$(jq -r '.metadata.name // ""' <<<"$SVC_JSON")" ]]; then
  echo "  … waiting for service and latest revision to be Ready (max 10m)"
  for ((ATTEMPT = 1; ATTEMPT <= WAIT_ATTEMPTS; ATTEMPT++)); do
    CREATED=$(jq -r '.status.latestCreatedRevisionName // "missing"' <<<"$SVC_JSON")
    READY_REV=$(jq -r '.status.latestReadyRevisionName // "none"' <<<"$SVC_JSON")
    if [[ "$(condition "$SVC_JSON" Ready)" == "True" && "$CREATED" == "$READY_REV" ]]; then break; fi
    if [[ "$(condition "$SVC_JSON" Ready)" == "False" ]]; then break; fi   # terminal failure
    [[ "$ATTEMPT" -lt "$WAIT_ATTEMPTS" ]] && sleep "$WAIT_INTERVAL" && SVC_JSON=$(describe_service)
  done
fi

assert_eq "Service Ready" "$(condition "$SVC_JSON" Ready)" "True"
LATEST_REVISION=$(jq -r '.status.latestCreatedRevisionName // "missing"' <<<"$SVC_JSON")
assert_eq "Latest revision serves as latest ready" \
  "$(jq -r '.status.latestReadyRevisionName // "none"' <<<"$SVC_JSON")" "$LATEST_REVISION"
REV_JSON='{}'
[[ "$LATEST_REVISION" != "missing" ]] && REV_JSON=$(gobj run revisions describe "$LATEST_REVISION" --region="$GCP_REGION")
assert_eq "Revision $LATEST_REVISION Ready" "$(condition "$REV_JSON" Ready)" "True"

for LABEL in "application=${APP_LC}" "environment=${ENVIRONMENT}" "managed-by=opentofu" "platform=platform-engineering"; do
  assert_eq "Label ${LABEL%%=*}" "$(jq -r --arg k "${LABEL%%=*}" '.metadata.labels[$k] // "missing"' <<<"$SVC_JSON")" "${LABEL#*=}"
done

container_env() {
  # $1 = variable name; prints its plain value on the service template
  jq -r --arg n "$1" '[.spec.template.spec.containers[0].env[]? | select(.name==$n)][0].value // "missing"' <<<"$SVC_JSON"
}
assert_eq "Env APP_NAME" "$(container_env APP_NAME)" "$APP_NAME"
assert_eq "Env APP_ENV" "$(container_env APP_ENV)" "$ENVIRONMENT"
assert_not_empty "Env IMAGE_TAG" "$(container_env IMAGE_TAG)"

SVC_URL=$(jq -r '.status.url // ""' <<<"$SVC_JSON")
HEALTH_PATH=$(jq -r '.spec.template.spec.containers[0].startupProbe.httpGet.path // "/"' <<<"$SVC_JSON")
echo "::endgroup::"

# ── Capacity and egress ───────────────────────────────────────────────────────
echo "::group::Capacity and egress"
TEMPLATE_ANN='.spec.template.metadata.annotations'
assert_eq "Min instances" "$(jq -r "${TEMPLATE_ANN}[\"autoscaling.knative.dev/minScale\"] // \"0\"" <<<"$SVC_JSON")" "$EXPECTED_MIN"
assert_eq "Max instances" "$(jq -r "${TEMPLATE_ANN}[\"autoscaling.knative.dev/maxScale\"] // \"missing\"" <<<"$SVC_JSON")" "$EXPECTED_MAX"
CPU=$(jq -r '.spec.template.spec.containers[0].resources.limits.cpu // "missing"' <<<"$SVC_JSON")
[[ "$CPU" =~ ^([0-9]+)000m$ ]] && CPU="${BASH_REMATCH[1]}"
assert_eq "CPU limit" "$CPU" "$EXPECTED_CPU"
assert_eq "Memory limit" "$(jq -r '.spec.template.spec.containers[0].resources.limits.memory // "missing"' <<<"$SVC_JSON")" "$EXPECTED_MEMORY"
SVC_CONNECTOR=$(jq -r "${TEMPLATE_ANN}[\"run.googleapis.com/vpc-access-connector\"] // \"missing\"" <<<"$SVC_JSON")
assert_eq "VPC connector" "${SVC_CONNECTOR##*/}" "$CONNECTOR"
assert_eq "VPC egress" "$(jq -r "${TEMPLATE_ANN}[\"run.googleapis.com/vpc-access-egress\"] // \"missing\"" <<<"$SVC_JSON")" "all-traffic"
echo "::endgroup::"

# ── Authentication ────────────────────────────────────────────────────────────
echo "::group::Authentication"
assert_eq "IAP enabled" "$(jq -r '.metadata.annotations["run.googleapis.com/iap-enabled"] // "false"' <<<"$SVC_JSON")" "true"

RUN_POLICY=$(gobj run services get-iam-policy "$SERVICE" --region="$GCP_REGION")
assert_eq "Invokers (IAP service agent only)" \
  "$(jq -r '[.bindings[]? | select(.role=="roles/run.invoker") | .members[]] | unique | join(",")' <<<"$RUN_POLICY")" \
  "serviceAccount:${IAP_AGENT}"

IAP_POLICY=$(gobj iap web get-iam-policy --resource-type=cloud-run --service="$SERVICE" --region="$GCP_REGION")
PUBLIC_MEMBERS=$(jq -rs '[.[].bindings[]?.members[]? | select(.=="allUsers" or .=="allAuthenticatedUsers")] | unique | join(",")' \
  <<<"${RUN_POLICY}${IAP_POLICY}")
assert_eq "Public principals on service or IAP" "${PUBLIC_MEMBERS:-none}" "none"

ACCESSORS=$(jq -r '[.bindings[]? | select(.role=="roles/iap.httpsResourceAccessor") | .members[]] | unique | .[]' <<<"$IAP_POLICY")
if grep -qx "serviceAccount:${TEST_SA}" <<<"$ACCESSORS"; then pass "Test identity ${TEST_SA} holds IAP accessor"
else fail "Test identity ${TEST_SA}: missing roles/iap.httpsResourceAccessor"; fi
OTHER_ACCESSORS=$(grep -vx "serviceAccount:${TEST_SA}" <<<"$ACCESSORS" | paste -sd, - | sed 's/,/, /g')
pass "Other IAP accessors (auth_members): ${OTHER_ACCESSORS:-none}"

TEST_SA_JSON=$(gobj iam service-accounts describe "$TEST_SA")
assert_eq "Test identity enabled" \
  "$(jq -r 'if .email == null then "missing" elif .disabled == true then "disabled" else "enabled" end' <<<"$TEST_SA_JSON")" "enabled"
echo "::endgroup::"

# ── Service accounts ──────────────────────────────────────────────────────────
echo "::group::Service accounts"
assert_eq "Service runtime identity" "$(jq -r '.spec.template.spec.serviceAccountName // "missing"' <<<"$SVC_JSON")" "$RUNTIME_SA"
PROJECT_POLICY=$(gobj projects get-iam-policy "$GCP_PROJECT")
project_roles() {
  # $1 = member; prints its project-level roles, comma-separated
  jq -r --arg m "$1" '[.bindings[]? | select(any(.members[]?; .==$m)) | .role] | unique | join(",")' <<<"$PROJECT_POLICY"
}
if [[ -z "$(jq -r '.bindings // empty' <<<"$PROJECT_POLICY")" ]]; then
  fail "Project IAM policy: not readable"
else
  RUNTIME_ROLES=$(project_roles "serviceAccount:${RUNTIME_SA}")
  assert_eq "Runtime identity project roles" "${RUNTIME_ROLES:-none}" "$EXPECTED_RUNTIME_ROLES"
  TEST_ROLES=$(project_roles "serviceAccount:${TEST_SA}")
  assert_eq "Test identity project roles" "${TEST_ROLES:-none}" "none"
fi
echo "::endgroup::"

# ── Exposure ──────────────────────────────────────────────────────────────────
echo "::group::Exposure"
assert_eq "Ingress" "$(jq -r '.metadata.annotations["run.googleapis.com/ingress"] // "missing"' <<<"$SVC_JSON")" "$EXPECTED_INGRESS"
LB_IP=""
if [[ -z "$MAIN_DOMAIN" ]]; then
  pass "No custom domain (MAIN_DOMAIN unset) — load balancer, certificate and DNS checks skipped"
else
  for RULE in "fr-https-${PREFIX}" "fr-http-${PREFIX}"; do
    FR_JSON=$(gobj compute forwarding-rules describe "$RULE" --region="$GCP_REGION")
    assert_eq "Forwarding rule $RULE scheme" "$(jq -r '.loadBalancingScheme // "missing"' <<<"$FR_JSON")" "$EXPECTED_LB_SCHEME"
    [[ "$RULE" == fr-https-* ]] && LB_IP=$(jq -r '.IPAddress // ""' <<<"$FR_JSON")
  done
  assert_not_empty "Load balancer IP" "${LB_IP:-missing}"

  SSL_JSON=$(gobj compute ssl-policies describe "ssl-${PREFIX}" --region="$GCP_REGION")
  assert_eq "SSL policy profile" "$(jq -r '.profile // "missing"' <<<"$SSL_JSON")" "RESTRICTED"
  assert_eq "SSL policy minimum TLS" "$(jq -r '.minTlsVersion // "missing"' <<<"$SSL_JSON")" "TLS_1_3"

  describe_cert() { gobj certificate-manager certificates describe "cert-${PREFIX}" --location="$GCP_REGION"; }
  CERT_JSON=$(describe_cert)
  if [[ -n "$(jq -r '.name // ""' <<<"$CERT_JSON")" ]]; then
    echo "  … waiting for certificate ACTIVE (max 10m)"
    for ((ATTEMPT = 1; ATTEMPT <= WAIT_ATTEMPTS; ATTEMPT++)); do
      CERT_STATE=$(jq -r '.managed.state // "missing"' <<<"$CERT_JSON")
      [[ "$CERT_STATE" == "ACTIVE" || "$CERT_STATE" == "FAILED" ]] && break
      [[ "$ATTEMPT" -lt "$WAIT_ATTEMPTS" ]] && sleep "$WAIT_INTERVAL" && CERT_JSON=$(describe_cert)
    done
  fi
  assert_eq "Certificate state" "$(jq -r '.managed.state // "missing"' <<<"$CERT_JSON")" "ACTIVE"
  assert_eq "Certificate domain" "$(jq -r '.managed.domains[0] // "missing"' <<<"$CERT_JSON")" "$FQDN"

  PUBLIC_ZONE=$(glist dns managed-zones list \
    | jq -r --arg d "${MAIN_DOMAIN}." '[.[] | select(.dnsName==$d and .visibility=="public")][0].name // ""')
  if [[ -z "$PUBLIC_ZONE" ]]; then
    fail "Public zone for ${MAIN_DOMAIN}: not found"
  else
    PUBLIC_RECORDS=$(glist dns record-sets list --zone="$PUBLIC_ZONE" \
      | jq --arg f "${FQDN}." '[.[] | select(.name==$f or (.name | endswith("." + $f)))]')
    assert_ge "DNS authorization CNAME in public zone" \
      "$(jq '[.[] | select(.type=="CNAME" and (.name | startswith("_acme-challenge")))] | length' <<<"$PUBLIC_RECORDS")" 1
    if [[ "$EXPECTED_LB_SCHEME" == "EXTERNAL_MANAGED" ]]; then
      assert_eq "Public A record ${FQDN}" \
        "$(jq -r --arg f "${FQDN}." '[.[] | select(.name==$f and .type=="A")][0].rrdatas[0] // "missing"' <<<"$PUBLIC_RECORDS")" "${LB_IP:-missing}"
      EXTRA=$(jq -r --arg f "${FQDN}." '[.[] | select(.name==$f and .type=="A" | not) | select(.type=="CNAME" and (.name | startswith("_acme-challenge")) | not) | "\(.type) \(.name)"] | join(", ")' <<<"$PUBLIC_RECORDS")
    else
      EXTRA=$(jq -r '[.[] | select(.type=="CNAME" and (.name | startswith("_acme-challenge")) | not) | "\(.type) \(.name)"] | join(", ")' <<<"$PUBLIC_RECORDS")
      APP_RECORD=$(glist dns record-sets list --zone="$APP_ZONE" \
        | jq -r --arg f "${FQDN}." '[.[] | select(.name==$f and .type=="A")][0].rrdatas[0] // "missing"')
      assert_eq "Private A record ${FQDN} (zone ${APP_ZONE})" "$APP_RECORD" "${LB_IP:-missing}"
    fi
    assert_eq "Other public records for ${FQDN}" "${EXTRA:-none}" "none"
  fi
fi
echo "::endgroup::"

# ── End to end (dev only) ─────────────────────────────────────────────────────
echo "::group::End to end"
if [[ "$END_TO_END" != true ]]; then
  pass "End-to-end probe not run ($ENVIRONMENT is reachable only from inside the VPC)"
else
  # A token is valid only for the URL its audience names, so each URL gets its own.
  URLS="$SVC_URL"
  [[ -n "$FQDN" ]] && URLS="${URLS}"$'\n'"https://${FQDN}"
  PROBE_PATHS="/"
  [[ "$HEALTH_PATH" != "/" ]] && PROBE_PATHS="${HEALTH_PATH}"$'\n'"/"
  while IFS= read -r URL; do
    if [[ -z "$URL" ]]; then fail "Service URL: not found"; continue; fi
    TOKEN=$(sign_test_jwt "${URL}/*")
    [[ -z "$TOKEN" ]] && fail "Test identity JWT for ${URL}/*: not signed (caller lacks roles/iam.serviceAccountTokenCreator on ${TEST_SA}?)"
    while IFS= read -r PROBE_PATH; do
      RESULT=$(http_probe "${URL}${PROBE_PATH}")
      assert_eq "Anonymous GET ${URL}${PROBE_PATH} redirected to sign-in" "$RESULT" "302 accounts.google.com"
      if [[ -n "$TOKEN" ]]; then
        RESULT=$(http_probe "${URL}${PROBE_PATH}" "$TOKEN")
        assert_eq "GET ${URL}${PROBE_PATH} as test identity" "${RESULT%% *}" "200"
      fi
    done <<<"$PROBE_PATHS"
  done <<<"$URLS"
fi
echo "::endgroup::"

# ── Logging ───────────────────────────────────────────────────────────────────
echo "::group::Logging"
BUCKETS=$(glist logging buckets list --location=global \
  | jq --arg p "run-${PREFIX}-" '[.[] | select((.name | split("/") | last | startswith($p)) and .lifecycleState=="ACTIVE")]')
BUCKET_COUNT=$(jq 'length' <<<"$BUCKETS")
assert_eq "Active log buckets run-${PREFIX}-*" "$BUCKET_COUNT" "1"
BUCKET_NAME=$(jq -r '.[0].name // "missing"' <<<"$BUCKETS")
assert_eq "Log bucket retention days" "$(jq -r '.[0].retentionDays // "missing"' <<<"$BUCKETS")" "$EXPECTED_RETENTION"

SINK_JSON=$(gobj logging sinks describe "$LOG_SINK")
assert_eq "Log sink $LOG_SINK destination" "$(jq -r '.destination // "missing"' <<<"$SINK_JSON")" "logging.googleapis.com/${BUCKET_NAME}"
if jq -e --arg s "resource.labels.service_name=\"${SERVICE}\"" '(.filter // "") | contains($s)' <<<"$SINK_JSON" >/dev/null 2>&1; then
  pass "Log sink filter selects service ${SERVICE}"
else
  fail "Log sink filter: does not select service ${SERVICE}"
fi

FLOW_BUCKETS=$(glist logging buckets list --location=global \
  | jq --arg p "vpcflow-${PREFIX}-" '[.[] | select((.name | split("/") | last | startswith($p)) and .lifecycleState=="ACTIVE")]')
assert_eq "Active flow-log buckets vpcflow-${PREFIX}-*" "$(jq 'length' <<<"$FLOW_BUCKETS")" "1"
FLOW_BUCKET_NAME=$(jq -r '.[0].name // "missing"' <<<"$FLOW_BUCKETS")
assert_eq "Flow-log bucket retention days" "$(jq -r '.[0].retentionDays // "missing"' <<<"$FLOW_BUCKETS")" "$EXPECTED_FLOW_RETENTION"

FLOW_SINK_JSON=$(gobj logging sinks describe "$FLOW_SINK")
assert_eq "Log sink $FLOW_SINK destination" "$(jq -r '.destination // "missing"' <<<"$FLOW_SINK_JSON")" "logging.googleapis.com/${FLOW_BUCKET_NAME}"
FLOW_FILTER=$(jq -r '.filter // ""' <<<"$FLOW_SINK_JSON")
for SUBNET in "snet-app-${PREFIX}" "snet-services-${PREFIX}" "snet-vpcc-${PREFIX}"; do
  if [[ "$FLOW_FILTER" == *"vpc_flows"* && "$FLOW_FILTER" == *"\"${SUBNET}\""* ]]; then
    pass "Flow-log sink filter selects subnet ${SUBNET}"
  else
    fail "Flow-log sink filter: does not select subnet ${SUBNET}"
  fi
done

# Flow logs are stored once: the _Default sink carries an exclusion for them.
DEFAULT_SINK_JSON=$(gobj logging sinks describe _Default)
assert_eq "_Default sink exclusion $FLOW_EXCLUSION" \
  "$(jq -r --arg n "$FLOW_EXCLUSION" '[(.exclusions // [])[] | select(.name==$n and ((.filter // "") | contains("vpc_flows")) and ((.disabled // false) | not))] | if length == 1 then "active" else "missing" end' <<<"$DEFAULT_SINK_JSON")" "active"
echo "::endgroup::"

# ── Alert policies ────────────────────────────────────────────────────────────
# Existence and enablement only: a fresh deployment has no metric history.
echo "::group::Alert policies"
POLICIES=$(glist monitoring policies list)
for POLICY in "${PREFIX}-run-cpu-high" "${PREFIX}-run-memory-high" "${PREFIX}-run-instance-count-low"; do
  assert_eq "Alert policy $POLICY" \
    "$(jq -r --arg n "$POLICY" '[.[] | select(.displayName==$n)] | if length == 0 then "missing" elif all(.enabled != false) then "enabled" else "disabled" end' <<<"$POLICIES")" \
    "enabled"
done
echo "::endgroup::"

# ── Networking ────────────────────────────────────────────────────────────────
echo "::group::Networking"
VPC_JSON=$(gobj compute networks describe "$VPC")
assert_eq "VPC $VPC custom subnets" "$(jq -r 'if .name == null then "missing" else (.autoCreateSubnetworks | tostring) end' <<<"$VPC_JSON")" "false"

for SUBNET in "snet-app-${PREFIX}" "snet-services-${PREFIX}" "snet-vpcc-${PREFIX}"; do
  SUBNET_JSON=$(gobj compute networks subnets describe "$SUBNET" --region="$GCP_REGION")
  assert_eq "Subnet $SUBNET flow logs" \
    "$(jq -r 'if .name == null then "missing" else ((.logConfig.enable // false) | tostring) end' <<<"$SUBNET_JSON")" "true"
  assert_eq "Subnet $SUBNET private Google access" "$(jq -r '(.privateIpGoogleAccess // false) | tostring' <<<"$SUBNET_JSON")" "true"
done
if [[ -n "$MAIN_DOMAIN" ]]; then
  PROXY_JSON=$(gobj compute networks subnets describe "snet-proxy-${PREFIX}" --region="$GCP_REGION")
  assert_eq "Proxy-only subnet purpose" "$(jq -r '.purpose // "missing"' <<<"$PROXY_JSON")" "REGIONAL_MANAGED_PROXY"
fi

NAT_JSON=$(gobj compute routers nats describe "$NAT" --router="$ROUTER" --region="$GCP_REGION")
assert_eq "Cloud NAT $NAT subnetworks" "$(jq -r '(.subnetworks // []) | length' <<<"$NAT_JSON")" "3"
assert_eq "Cloud NAT logging" "$(jq -r '(.logConfig.enable // false) | tostring' <<<"$NAT_JSON")" "true"

CONNECTOR_JSON=$(gobj compute networks vpc-access connectors describe "$CONNECTOR" --region="$GCP_REGION")
assert_eq "Connector $CONNECTOR state" "$(jq -r '.state // "missing"' <<<"$CONNECTOR_JSON")" "READY"
assert_eq "Connector subnet" "$(jq -r '.subnet.name // "missing"' <<<"$CONNECTOR_JSON")" "snet-vpcc-${PREFIX}"

ZONE_JSON=$(gobj dns managed-zones describe "$PRIVATE_ZONE")
assert_eq "Private zone $PRIVATE_ZONE visibility" "$(jq -r '.visibility // "missing"' <<<"$ZONE_JSON")" "private"

GAPIS_ZONE_JSON=$(gobj dns managed-zones describe "zone-gapis-${PREFIX}")
assert_eq "Google APIs zone" "$(jq -r 'if .name == null then "missing" else "\(.dnsName) \(.visibility)" end' <<<"$GAPIS_ZONE_JSON")" "googleapis.com. private"

# Each deny-all rule: direction, priority, range, protocol and logging in one value.
for DIR in ingress egress; do
  FW_JSON=$(gobj compute firewall-rules describe "fw-deny-all-${DIR}-${PREFIX}")
  assert_eq "Firewall deny-all $DIR" \
    "$(jq -r 'if .name == null then "missing" else "\(.direction) \(.priority) \(((.sourceRanges // []) + (.destinationRanges // [])) | join(",")) \([.denied[]?.IPProtocol] | join(",")) log=\(.logConfig.enable // false)" end' <<<"$FW_JSON")" \
    "$(tr '[:lower:]' '[:upper:]' <<<"$DIR") 65000 0.0.0.0/0 all log=true"
done

FW_OPEN=$(glist compute firewall-rules list --filter="network~/${VPC}\$ AND disabled=false")
assert_eq "Firewall allow rules open to 0.0.0.0/0" \
  "$(jq -r '[.[] | select(.allowed != null) | select(((.sourceRanges // []) + (.destinationRanges // [])) | index("0.0.0.0/0")) | .name] | if length == 0 then "none" else join(",") end' <<<"$FW_OPEN")" "none"
echo "::endgroup::"

finish
