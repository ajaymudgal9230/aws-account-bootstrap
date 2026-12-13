#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

log()  { echo "[$(date +'%H:%M:%S')] $*"; }
fail() { echo "ERROR: $*" >&2; exit 1; }

for cmd in aws terraform; do
  command -v "$cmd" >/dev/null || fail "Missing required command: $cmd"
done

ACTION="${ACTION:-${1:-plan}}"
AWS_REGION="${AWS_REGION:-eu-west-2}"
ENVIRONMENT="${ENVIRONMENT:-dev}"

[[ "$ACTION" =~ ^(plan|apply|destroy)$ ]] || fail "ACTION must be plan | apply | destroy"
[[ "$ENVIRONMENT" =~ ^(dev|test|preprod|prod)$ ]] || fail "Invalid ENVIRONMENT: $ENVIRONMENT"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET_NAME="tfstate-${ENVIRONMENT}-${ACCOUNT_ID}-${AWS_REGION}"
LOCK_TABLE="tflock-${ENVIRONMENT}-${ACCOUNT_ID}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
INFRA_DIR="${ROOT_DIR}/infrastructure"
STACKS_DIR="${INFRA_DIR}/stacks"
COMMON_VARS="${INFRA_DIR}/common.tfvars"
ENV_VARS="${INFRA_DIR}/environments/${ENVIRONMENT}/environment.tfvars"

[[ -f "$ENV_VARS" ]] || fail "Missing $ENV_VARS"

bucket_exists() {
  aws s3api head-bucket --bucket "$1" >/dev/null 2>&1
}

cleanup_stack() {
  local stack_dir="$1"
  rm -f "$stack_dir"/{common-variables.tf,locals.tf,providers.tf,versions.tf}
  cd "$ROOT_DIR"
}

run_stack() {
  local stack="$1"
  local stack_dir="${STACKS_DIR}/${stack}"
  local stack_vars="${INFRA_DIR}/${stack}.tfvars"
  local temp_vars=0

  export TF_VAR_stack_name="$stack"
  log "Running stack: ${stack} (env=${ENVIRONMENT}, account=${ACCOUNT_ID}, action=${ACTION})"

  cd "$stack_dir"
  trap 'cleanup_stack "$stack_dir"' EXIT INT TERM

  rm -rf .terraform .terraform.lock.hcl
  cp "${INFRA_DIR}/common/"{locals.tf,providers.tf,common-variables.tf} "$stack_dir/"

  if [[ ! -f "$stack_vars" ]]; then
    touch "$stack_vars"
    temp_vars=1
  fi

  if bucket_exists "$BUCKET_NAME"; then
    log "Remote state bucket exists -> initializing S3 backend"
    cp "${INFRA_DIR}/remote/versions.tf" "$stack_dir/"
    terraform init -input=false \
      -backend-config="bucket=${BUCKET_NAME}" \
      -backend-config="dynamodb_table=${LOCK_TABLE}" \
      -backend-config="key=${stack}/terraform.tfstate" \
      -backend-config="region=${AWS_REGION}" \
      -backend-config="encrypt=true"
  else
    log "Remote state bucket missing -> initializing local bootstrap mode"
    cp "${INFRA_DIR}/local/versions.tf" "$stack_dir/"
    terraform init -input=false
  fi

  TF_ARGS=(-var-file="$COMMON_VARS" -var-file="$stack_vars" -var-file="$ENV_VARS")

  case "$ACTION" in
    plan)    terraform plan "${TF_ARGS[@]}" ;;
    apply)   terraform apply -auto-approve "${TF_ARGS[@]}" ;;
    destroy) terraform destroy -auto-approve "${TF_ARGS[@]}" ;;
  esac

  [[ "$temp_vars" == 1 ]] && rm -f "$stack_vars"
  cleanup_stack "$stack_dir"
  trap - EXIT INT TERM
}

migrate_state() {
  local stack="$1"
  local stack_dir="${STACKS_DIR}/${stack}"

  log "Migrating local state -> s3://${BUCKET_NAME}/${stack}/terraform.tfstate"
  cd "$stack_dir"
  trap 'cleanup_stack "$stack_dir"' EXIT INT TERM

  cp "${INFRA_DIR}/common/"{locals.tf,providers.tf,common-variables.tf} "$stack_dir/"
  cp "${INFRA_DIR}/remote/versions.tf" "$stack_dir/"

  terraform init -migrate-state -force-copy -input=false \
    -backend-config="bucket=${BUCKET_NAME}" \
    -backend-config="dynamodb_table=${LOCK_TABLE}" \
    -backend-config="key=${stack}/terraform.tfstate" \
    -backend-config="region=${AWS_REGION}" \
    -backend-config="encrypt=true"

  aws s3api head-object --bucket "$BUCKET_NAME" --key "${stack}/terraform.tfstate" >/dev/null
  rm -f terraform.tfstate terraform.tfstate.backup
  log "Verified remote state object in S3 and removed local state files"

  cleanup_stack "$stack_dir"
  trap - EXIT INT TERM
}

case "$ACTION" in
  plan)
    run_stack "backend"
    if bucket_exists "$BUCKET_NAME"; then
      run_stack "github-runner"
    else
      log "Skipping github-runner plan until backend bucket exists (run apply first)"
    fi
    ;;
  apply)
    WAS_LOCAL=0
    bucket_exists "$BUCKET_NAME" || WAS_LOCAL=1
    run_stack "backend"
    [[ "$WAS_LOCAL" == 1 ]] && migrate_state "backend"
    run_stack "github-runner"
    log "Bootstrap complete!"
    ;;
  destroy)
    read -r -p "Destroy bootstrap resources in ${ACCOUNT_ID} (${ENVIRONMENT})? [y/N] " confirm
    [[ "$confirm" =~ ^[yY]$ ]] || { echo "Aborted."; exit 0; }
    run_stack "github-runner"
    log "Migrating backend state back to local before destroying bucket..."
    cd "${STACKS_DIR}/backend"
    cp "${INFRA_DIR}/common/"{locals.tf,providers.tf,common-variables.tf} .
    cp "${INFRA_DIR}/local/versions.tf" .
    terraform init -migrate-state -force-copy -input=false
    cleanup_stack "${STACKS_DIR}/backend"
    run_stack "backend"
    ;;
esac
