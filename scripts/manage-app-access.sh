#!/usr/bin/env bash
# manage-app-access.sh
# Grant, revoke and list sign-in access to an environment's app: the members
# holding roles/iap.httpsResourceAccessor on the IAP policy of its Cloud Run
# service <app_name>-<env>.
#
# Usage:
#   GCP_PROJECT=<project> GCP_REGION=<region> scripts/manage-app-access.sh <app_name> <env> add    <member>
#   GCP_PROJECT=<project> GCP_REGION=<region> scripts/manage-app-access.sh <app_name> <env> remove <member>
#   GCP_PROJECT=<project> GCP_REGION=<region> scripts/manage-app-access.sh <app_name> <env> list
#
# <member> is an IAM member (user:alice@example.com, group:team@example.com);
# a bare email is taken as user:. `add` and `remove` are idempotent: a member
# that already holds the role, or does not hold it, is reported, not an error.
# The template's test identity (serviceAccount:e2e-<app>-<env>@…) is listed but
# never removed. Members in the environment's auth_members are granted by
# Terraform; when terraform/environments/<env>/terraform.tfvars is next to this
# script, they are marked, and removing one warns that the next apply grants it
# again.
#
# GCP_PROJECT and GCP_REGION are required and never taken from the ambient
# gcloud configuration: in the wrong place the service silently does not exist.
# Changing the policy needs iap.webServiceVersions.setIamPolicy on the service
# (roles/iap.admin); listing needs getIamPolicy and run.services.get.
#
# Exit codes:
#   0  done (including nothing to change)
#   1  the operation failed: service not found or without IAP, or a call refused
#   2  invalid invocation, or gcloud / jq missing. Nothing was changed.
#
# Requires: gcloud (signed in), jq; bash 3.2 compatible.

set -uo pipefail

VALID_ENVIRONMENTS="dev staging prod"
ROLE="roles/iap.httpsResourceAccessor"
EMAIL_RE='^[^@:[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'

usage() {
  echo "Usage: GCP_PROJECT=<project> GCP_REGION=<region> $0 <app_name> <env> add|remove <member>" >&2
  echo "       GCP_PROJECT=<project> GCP_REGION=<region> $0 <app_name> <env> list" >&2
  echo "  <member>: user:alice@example.com, group:team@example.com, or a bare email (taken as user:)" >&2
  exit 2
}

die() { echo "✗ $1" >&2; exit 1; }

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# gcloud_error <stderr text> — explain a refused call, then fail.
gcloud_error() {
  if grep -qE 'PERMISSION_DENIED|does not have permission|403' <<<"$1"; then
    echo "✗ Google Cloud refused the call: changing who may sign in needs iap.webServiceVersions.setIamPolicy on the service (roles/iap.admin); listing needs getIamPolicy and run.services.get." >&2
  fi
  die "$(tr '\n' ' ' <<<"$1")"
}

[[ $# -ge 3 ]] || usage
APP_NAME="$1"; ENVIRONMENT="$2"; ACTION="$3"; MEMBER="${4:-}"
[[ " ${VALID_ENVIRONMENTS} " == *" ${ENVIRONMENT} "* ]] || { echo "env must be one of: ${VALID_ENVIRONMENTS}" >&2; usage; }
case "$ACTION" in
  add|remove) [[ -n "$MEMBER" && $# -eq 4 ]] || usage ;;
  list)       [[ $# -eq 3 ]] || usage ;;
  *)          usage ;;
esac
[[ -n "${GCP_PROJECT:-}" ]] || { echo "GCP_PROJECT is required: the project the stack was applied to" >&2; usage; }
[[ -n "${GCP_REGION:-}" ]]  || { echo "GCP_REGION is required: the region the stack was applied to" >&2; usage; }
command -v gcloud >/dev/null || { echo "gcloud is required" >&2; exit 2; }
command -v jq     >/dev/null || { echo "jq is required" >&2; exit 2; }

if [[ -n "$MEMBER" ]]; then
  if [[ "$MEMBER" != *:* ]]; then
    grep -qE "$EMAIL_RE" <<<"$MEMBER" || { echo "Not an IAM member or email: '${MEMBER}'" >&2; usage; }
    MEMBER="user:${MEMBER}"
  fi
  # Email-based member types compare case-insensitively.
  case "${MEMBER%%:*}" in
    user|group|serviceAccount) MEMBER="${MEMBER%%:*}:$(lower "${MEMBER#*:}")" ;;
  esac
fi

APP_LC=$(lower "$APP_NAME")
SERVICE=$(lower "${APP_NAME}-${ENVIRONMENT}")
APP_SHORT=$(printf '%s' "${APP_LC:0:12}" | sed 's/-$//')
TEST_MEMBER="serviceAccount:e2e-${APP_SHORT}-${ENVIRONMENT}@${GCP_PROJECT}.iam.gserviceaccount.com"
TFVARS="$(cd "$(dirname "$0")/.." && pwd)/terraform/environments/${ENVIRONMENT}/terraform.tfvars"

ERR_FILE=$(mktemp)
trap 'rm -f "$ERR_FILE"' EXIT

gc() { gcloud "$@" --project="$GCP_PROJECT" --quiet </dev/null 2>"$ERR_FILE"; }
iap() { gc iap web "$@" --resource-type=cloud-run --service="$SERVICE" --region="$GCP_REGION"; }

ACCOUNT=$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null | head -1)
[[ -n "$ACCOUNT" ]] || die "No active gcloud account: run gcloud auth login"
echo "Project ${GCP_PROJECT} (${GCP_REGION}), account ${ACCOUNT}"

# ── Service ──────────────────────────────────────────────────────────────────
if ! SVC_JSON=$(gc run services describe "$SERVICE" --region="$GCP_REGION" --format=json); then
  grep -qE 'NOT_FOUND|could not be found|Cannot find service' "$ERR_FILE" \
    && die "No Cloud Run service ${SERVICE} in ${GCP_PROJECT} (${GCP_REGION})"
  gcloud_error "$(cat "$ERR_FILE")"
fi
[[ "$(jq -r '.metadata.annotations["run.googleapis.com/iap-enabled"] // "false"' <<<"$SVC_JSON")" == "true" ]] \
  || die "IAP is not enabled on ${SERVICE}; there is no sign-in access to manage"

# accessors — the members holding ROLE unconditionally, one per line.
accessors() {
  local policy
  policy=$(iap get-iam-policy --format=json) || gcloud_error "$(cat "$ERR_FILE")"
  jq -r --arg r "$ROLE" '[.bindings[]? | select(.role == $r and .condition == null) | .members[]] | unique | .[]' <<<"$policy"
}

# auth_members — the environment's auth_members from terraform.tfvars, if present.
auth_members() {
  [[ -f "$TFVARS" ]] || return 0
  awk '/^[[:space:]]*auth_members[[:space:]]*=/ { on = 1 } on { print } on && /\]/ { exit }' "$TFVARS" \
    | grep -oE '"[^"]+"' | tr -d '"'
}

holds() { grep -qixF -- "$MEMBER" <<<"$1"; }

case "$ACTION" in
  list)
    CURRENT=$(accessors) || exit 1
    MANAGED=$(auth_members)
    echo "Members with ${ROLE} on ${SERVICE}:"
    if [[ -z "$CURRENT" ]]; then
      echo "  (none)"
    else
      while IFS= read -r M; do
        NOTE=""
        if [[ "$M" == "$TEST_MEMBER" ]]; then NOTE="(test identity, managed by Terraform)"
        elif [[ -n "$MANAGED" ]] && grep -qixF -- "$M" <<<"$MANAGED"; then NOTE="(auth_members, managed by Terraform)"
        fi
        printf '  %s\t%s\n' "$M" "$NOTE"
      done <<<"$CURRENT" | column -t -s $'\t'
    fi
    [[ -f "$TFVARS" ]] || echo "(no terraform/environments/${ENVIRONMENT}/terraform.tfvars beside this script: auth_members grants are not marked)"
    ;;
  add)
    CURRENT=$(accessors) || exit 1
    if holds "$CURRENT"; then
      echo "✓ ${MEMBER} already has access to ${SERVICE}"
      exit 0
    fi
    iap add-iam-policy-binding --member="$MEMBER" --role="$ROLE" --condition=None --format=none \
      || gcloud_error "$(cat "$ERR_FILE")"
    echo "✓ ${MEMBER} granted access to ${SERVICE}; IAP applies it within a few minutes"
    ;;
  remove)
    [[ "$MEMBER" == "$TEST_MEMBER" ]] \
      && die "${MEMBER} is the template's test identity, managed by Terraform and needed by scripts/verify.sh; it is not removed here"
    CURRENT=$(accessors) || exit 1
    if ! holds "$CURRENT"; then
      echo "✓ ${MEMBER} has no access to ${SERVICE}; nothing to remove"
      exit 0
    fi
    iap remove-iam-policy-binding --member="$MEMBER" --role="$ROLE" --condition=None --format=none \
      || gcloud_error "$(cat "$ERR_FILE")"
    echo "✓ ${MEMBER} removed from ${SERVICE}; IAP refuses it within a few minutes"
    if grep -qixF -- "$MEMBER" <<<"$(auth_members)"; then
      echo "⚠ ${MEMBER} is listed in auth_members (${TFVARS#"$(pwd)/"}): the next apply grants it again unless it is removed there" >&2
    fi
    ;;
esac
